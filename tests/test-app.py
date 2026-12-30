"""Comprueba la salud de Flask, PostgreSQL y el uso de Redis en cada entorno."""
import argparse
import json
import os
import re
import shlex
import subprocess
from http.client import HTTPException
from urllib.error import HTTPError
from urllib.request import ProxyHandler, build_opener


URLS = {"dev": "http://app.dev.localhost:8081", "pro": "http://app.pro.localhost:8082"}
cliente = build_opener(ProxyHandler({}))  # Acceso local al Ingress, sin proxy.


def paso(titulo, explicacion):
    print(f"\n{'─' * 64}\n{titulo}\n{'─' * 64}\n{explicacion}")
    if os.getenv("AUTO") != "1":
        input("\nPulsa Enter para continuar o Ctrl+C para cancelar... ")


def consultar(url):
    print(f"\nGET {url}")
    try:
        with cliente.open(url, timeout=10) as respuesta:
            if respuesta.status != 200:
                raise SystemExit(f"ERROR: se esperaba HTTP 200 y llegó HTTP {respuesta.status}.")
            print("  HTTP 200")
            return respuesta.read().decode()
    except HTTPError as error:
        raise SystemExit(f"ERROR: HTTP {error.code} · {error.read(500).decode(errors='replace')}")
    except (OSError, HTTPException) as error:
        raise SystemExit(f"ERROR: no se pudo consultar {url} · {error}")


def comprobar_salud(entorno):
    paso("1/3 · Estado de la aplicación",
         "Flask ejecuta SELECT 1 en PostgreSQL. En PRO también envía PING a Redis.\n"
         "Comprobamos tanto el código HTTP como el estado de cada servicio.")
    salud = json.loads(consultar(URLS[entorno] + "/health"))
    print(json.dumps(salud, indent=2))
    cache = "connected" if entorno == "pro" else "not_applicable"
    esperados = {"web": "connected", "db": "connected", "cache": cache}
    if not isinstance(salud, dict) or salud.get("status") != "healthy":
        raise SystemExit("ERROR: /health no indica que la aplicación esté sana.")
    servicios = salud.get("services")
    for nombre, estado in esperados.items():
        if not isinstance(servicios, dict) or servicios.get(nombre) != estado:
            raise SystemExit(f"ERROR: se esperaba que {nombre} indicase {estado}.")


def contar_jugadores(entorno):
    paso("2/3 · Consulta directa a PostgreSQL",
         "Entramos en db-0 y contamos las filas de jugadores sin cambiar datos.\n"
         "Después compararemos el resultado con las fichas que muestra Flask.")
    # El contenedor lee sus propias credenciales. No imprimimos la contraseña.
    orden = ["kubectl", "--context", f"k3d-{entorno}", "-n", entorno, "exec", "db-0", "--",
             "sh", "-c", 'psql -XAt -U "$POSTGRES_USER" -d "$POSTGRES_DB" '
             '-c "SELECT COUNT(*) FROM jugadores;"']
    print(f"\n$ {shlex.join(orden)}")
    resultado = subprocess.check_output(orden, text=True, timeout=30).strip()
    if not resultado.isdigit() or int(resultado) == 0:
        raise SystemExit("ERROR: PostgreSQL no devolvió un listado con jugadores.")
    print(f"\n  Jugadores en PostgreSQL · {resultado}")
    return int(resultado)


def consultar_listado(entorno, total):
    pagina = consultar(URLS[entorno] + "/jugadores")
    pod = re.search(r"Instancia web:\s*<strong>([^<]+)</strong>", pagina)
    origen = re.search(r"Origen del listado en esta carga:\s*<strong>([^<]+)</strong>", pagina)
    fichas = pagina.count('class="player-card"')
    if not pod or not origen:
        raise SystemExit("ERROR: la página no identifica el pod o el origen del listado.")
    print(f"  Pod · {pod[1]}\n  Origen · {origen[1]}\n  Jugadores · {fichas}")
    if fichas != total:
        raise SystemExit(f"ERROR: Flask muestra {fichas} fichas y PostgreSQL tiene {total} filas.")
    if origen[1] not in ("PostgreSQL", "Redis"):
        raise SystemExit("ERROR: origen del listado desconocido.")
    return origen[1]


def probar(entorno):
    print(f"\nPruebas de la aplicación · {entorno.upper()}")
    comprobar_salud(entorno)
    total = contar_jugadores(entorno)
    if entorno == "dev":
        paso("3/3 · DEV sin caché", "Las dos peticiones deben obtener los jugadores de PostgreSQL.")
        for _ in range(2):
            if consultar_listado(entorno, total) != "PostgreSQL":
                raise SystemExit("ERROR: DEV debe funcionar sin Redis.")
    else:
        paso("3/3 · Uso de Redis en PRO",
             "La primera petición puede encontrar la caché vacía o ya llena.\n"
             "Repetimos la consulta para comprobar que Redis sirve el listado.")
        primero = consultar_listado(entorno, total)
        segundo = consultar_listado(entorno, total)
        if primero == "Redis" and segundo == "PostgreSQL":
            print("\nLa copia pudo caducar entre peticiones. Comprobamos la copia nueva.")
            segundo = consultar_listado(entorno, total)
        if segundo != "Redis":
            raise SystemExit("ERROR: Redis responde al PING, pero Flask no reutilizó la caché.")
    print(f"\nOK · {entorno.upper()} · Salud, conexión a PostgreSQL y origen del listado verificados.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("entorno", choices=URLS)
    try:
        probar(parser.parse_args().entorno)
    except (KeyboardInterrupt, EOFError):
        raise SystemExit("\nPrueba interrumpida.")
    except json.JSONDecodeError:
        raise SystemExit("ERROR: /health no devolvió un JSON válido.")
    except (OSError, subprocess.SubprocessError) as error:
        raise SystemExit(f"ERROR: no se pudo consultar PostgreSQL con kubectl · {error}")
