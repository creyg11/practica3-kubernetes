"""Comprueba si Flask sigue respondiendo mientras el ReplicaSet repone un pod de DEV."""
import json
import os
import re
import shlex
import subprocess
import time
from collections import Counter
from http.client import HTTPException
from threading import Event, Thread
from urllib.request import ProxyHandler, build_opener


KUBECTL = ["kubectl", "--context", "k3d-dev", "-n", "dev"]
URL = "http://app.dev.localhost:8081/jugadores"
cliente = build_opener(ProxyHandler({}))  # Acceso local, sin proxy.


def bloque(titulo, explicacion):
    print(f"\n{'─' * 64}\n{titulo}\n{'─' * 64}\n{explicacion}")


def paso(titulo, explicacion):
    bloque(titulo, explicacion)
    if os.getenv("AUTO") != "1":
        input("\nPulsa Enter para continuar o Ctrl+C para cancelar... ")


def comando(*args):
    orden = KUBECTL + list(args)
    print(f"\n$ {shlex.join(orden)}\n")
    return orden


def replicas_listas():
    # Solo aceptamos las dos réplicas del mismo ReplicaSet de web, sin pods en retirada.
    orden = comando("get", "rs,pods", "-l", "app=web", "-o", "json")
    recursos = json.loads(subprocess.check_output(orden))["items"]
    pods = [r for r in recursos if r["kind"] == "Pod"]
    conjuntos = [r for r in recursos if r["kind"] == "ReplicaSet"
                 and r["spec"]["replicas"] == 2
                 and any(ref["kind"] == "Deployment" and ref["name"] == "web"
                         for ref in r["metadata"].get("ownerReferences", []))]
    if len(conjuntos) != 1 or len(pods) != 2:
        raise SystemExit("ERROR: se necesitan dos pods de un mismo ReplicaSet de web en DEV.")

    rs = conjuntos[0]["metadata"]
    print(f"ReplicaSet {rs['name']} · 2 réplicas deseadas")
    nombres = []
    for pod in pods:
        datos = pod["metadata"]
        listo = any(c["type"] == "Ready" and c["status"] == "True"
                    for c in pod["status"].get("conditions", []))
        pertenece = any(ref["uid"] == rs["uid"] for ref in datos.get("ownerReferences", []))
        if not listo or not pertenece or datos.get("deletionTimestamp"):
            raise SystemExit(f"ERROR: {datos['name']} no está listo o no pertenece a {rs['name']}.")
        reinicios = sum(c["restartCount"] for c in pod["status"]["containerStatuses"])
        print(f"  {datos['name']} · Ready · {pod['spec']['nodeName']} · Reinicios {reinicios}")
        nombres.append(datos["name"])
    return sorted(nombres)


def pedir_pagina():
    # La página muestra el hostname del pod que ha contestado en «Instancia web».
    try:
        with cliente.open(URL, timeout=4) as respuesta:
            html = respuesta.read().decode()
            instancia = re.search(r"Instancia web:\s*<strong>([^<]+)</strong>", html)
            if respuesta.status == 200 and instancia:
                return instancia[1]
            print("  ERROR: la página no identifica la réplica.")
    except (OSError, HTTPException) as error:
        print(f"  ERROR: {error}")
    return None


def comprobar_reparto(pods):
    print(f"\nGET {URL}\n")
    vistas = set()
    for _ in range(20):
        nombre = pedir_pagina()
        if nombre not in pods:
            raise SystemExit("ERROR: revisa el Ingress, el dominio y los pods de DEV.")
        print(f"  HTTP 200 → {nombre}")
        vistas.add(nombre)
        if len(vistas) == 2:
            return
    raise SystemExit("No se pudo confirmar el reparto entre ambas réplicas en 20 peticiones.")


def consultar_web(fin, respuestas):
    # Mostramos la primera respuesta de cada pod y agrupamos las siguientes.
    while not fin.is_set():
        nombre = pedir_pagina()
        if nombre and nombre not in respuestas:
            print(f"\n  HTTP 200 → {nombre} responde durante la sustitución.")
        respuestas.append(nombre)
        if len(respuestas) % 10 == 0:
            print(f"  En curso · Peticiones {len(respuestas)} · Fallos {respuestas.count(None)}")
        fin.wait(0.5)


def esperar_pod_nuevo(iniciales):
    # Si solo aparece el pod que conservamos, todavía falta su compañero.
    limite = time.monotonic() + 60
    while time.monotonic() < limite:
        orden = comando("get", "pods", "-l", "app=web", "-o", "wide", "--request-timeout=10s")
        tabla = subprocess.check_output(orden, text=True)
        print(tabla, end="")
        # La primera columna de la tabla es NAME.
        nombres = {fila.split()[0] for fila in tabla.splitlines()[1:] if fila.strip()}
        nuevos = nombres.difference(iniciales)
        if len(nuevos) > 1:
            raise SystemExit("ERROR: ha aparecido más de un pod nuevo.")
        if nuevos:
            return nuevos.pop()
        print("\nTodavía no aparece el reemplazo. Volvemos a consultar en un segundo.")
        time.sleep(1)
    raise SystemExit("ERROR: el ReplicaSet no creó el nuevo pod en 60 segundos.")


def probar():
    paso("1/4 · Estado inicial",
         "Consultamos el ReplicaSet y los pods con la etiqueta app=web.\n"
         "Leemos el JSON para comprobar que las dos réplicas están Ready.\n"
         "Los reinicios que veas aquí son anteriores a la prueba.")
    iniciales = replicas_listas()
    eliminar, conservar = iniciales

    paso("2/4 · Reparto de peticiones",
         "Pedimos la página de jugadores a través del Ingress de DEV.\n"
         "En cada respuesta leemos «Instancia web» hasta ver los dos pods.")
    comprobar_reparto(iniciales)

    paso("3/4 · Eliminar una réplica",
         f"Eliminaremos  {eliminar}\n"
         f"Conservaremos {conservar}\n\n"
         "Durante la sustitución seguiremos pidiendo la página de jugadores.\n"
         "Verás quién responde por primera vez, un balance cada 10 peticiones\n"
         "y cualquier error en cuanto ocurra.")
    # Tras la pausa, volvemos a comprobar que siguen siendo los mismos dos pods.
    print("\nAntes de borrar nada, confirmamos que siguen los mismos dos pods.")
    if replicas_listas() != iniciales:
        raise SystemExit("Han cambiado las réplicas. Cancelamos sin borrar ningún pod.")

    bloque("3.1 · Solicitar el borrado",
           "Con --wait=false seguimos viendo qué pasa mientras el pod se apaga.\n"
           "Aunque kubectl diga «deleted», aún puede aparecer como Terminating.")
    print(f"\nEn paralelo · GET {URL}")
    respuestas = []
    fin = Event()
    consultas = Thread(target=consultar_web, args=(fin, respuestas))
    consultas.start()
    try:
        subprocess.run(comando("delete", "pod", eliminar, "--wait=false"), check=True)
        bloque("3.2 · Buscar el reemplazo",
               "El ReplicaSet sigue necesitando dos réplicas y crea otro pod.\n"
               "Con -o wide vemos también el nodo que le asigna Kubernetes.\n"
               "Puedes ver tres nombres mientras el antiguo termina.")
        nuevo = esperar_pod_nuevo(iniciales)
        bloque("3.3 · Comprobar que el nuevo pod puede recibir tráfico",
               f"El nuevo pod es {nuevo}.\n"
               "kubectl wait espera hasta 90 s a que esté Ready. En Flask,\n"
               "la readinessProbe consulta /health y comprueba la conexión a PostgreSQL.")
        subprocess.run(comando("wait", "--for=condition=Ready", f"pod/{nuevo}", "--timeout=90s"), check=True)
        bloque("3.4 · Confirmar que el pod antiguo ha desaparecido",
               f"El nuevo ya está Ready. Ahora esperamos hasta 60 s a que desaparezca\n"
               f"{eliminar}. Mientras tanto, seguimos enviando peticiones.")
        subprocess.run(comando("wait", "--for=delete", f"pod/{eliminar}", "--timeout=60s"), check=True)
    finally:
        fin.set()
        consultas.join()

    fallos = respuestas.count(None)
    print(f"\nDurante la sustitución · Peticiones {len(respuestas)} · Fallos {fallos}")
    for nombre, cantidad in Counter(respuestas).items():
        if nombre:
            print(f"  {nombre} → HTTP 200 × {cantidad}")

    paso("4/4 · Recuperación",
         "Volvemos a listar los pods. Deben quedar el que conservamos y el nuevo.\n"
         "Compara sus nombres, nodos y reinicios con los del primer paso.")
    subprocess.run(comando("get", "pods", "-l", "app=web", "-o", "wide"), check=True)
    print("\nVerificamos en el JSON que ambas réplicas pertenecen al ReplicaSet de web.")
    finales = replicas_listas()
    if finales != sorted([conservar, nuevo]):
        raise SystemExit("ERROR: no se ha sustituido únicamente el pod elegido.")
    print(f"\n  Eliminado   {eliminar}\n  Conservado  {conservar}\n  Nuevo       {nuevo}")
    print("\nPor último, comprobamos que los dos pods responden a través del Ingress.")
    comprobar_reparto(finales)
    if fallos or conservar not in respuestas:
        raise SystemExit("No se pudo confirmar la continuidad de la web durante la prueba.")
    print(f"\nOK · Dos réplicas Ready · {len(respuestas)} peticiones durante la sustitución · 0 fallos")


if __name__ == "__main__":
    try:
        probar()
    except subprocess.CalledProcessError:
        raise SystemExit("ERROR: kubectl no pudo completar la operación.")
    except (KeyboardInterrupt, EOFError):
        raise SystemExit("\nPrueba interrumpida.")
