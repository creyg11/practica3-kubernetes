#!/bin/sh
set -eu

# La prueba solo toca DEV, independientemente del contexto activo.
k="kubectl --context k3d-dev -n dev"
pvc=postgres-data-db-0
jugadores="SELECT id, nombre, posicion FROM jugadores ORDER BY id DESC;"
temporal="id = -1 AND nombre = 'Prueba PVC DEV' AND posicion = 'Portero'"

paso() {
    printf '\n=== %s ===\n%s\n' "$1" "$2"
    if [ "${AUTO:-0}" != 1 ]; then
        printf 'Pulsa Enter para continuar o Ctrl+C para cancelar... '
        IFS= read -r respuesta || exit 1
    fi
}

# Mostramos los comandos incluso cuando guardamos su resultado en una variable.
dev() {
    printf '\n$ %s %s\n' "$k" "$*" >&2
    $k "$@"
}

sql() {
    # Las variables se leen dentro del contenedor. No mostramos la contraseña.
    cliente='psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -X -P pager=off -v ON_ERROR_STOP=1'
    if [ "${2:-}" = "valor" ]; then
        cliente="$cliente -At"
    fi
    printf "\n$ %s exec -i db-0 -- sh -c '%s' <<'SQL'\n%s\nSQL\n" "$k" "$cliente" "$1" >&2
    $k exec -i db-0 -- sh -c "$cliente" <<SQL
$1
SQL
}

limpiar() {
    echo "Retirando el jugador temporal de DEV..."
    sql "DELETE FROM jugadores WHERE $temporal RETURNING id, nombre;"
}

paso "1/7 · Pod y almacenamiento" "El UID identifica cada recurso aunque se vuelva a usar su nombre."
uid_inicial=$(dev get pod db-0 -o jsonpath='{.metadata.uid}')
echo "UID del pod: $uid_inicial"
pvc_inicial=$(dev get pvc "$pvc" -o jsonpath='{.metadata.uid}')
echo "UID del PVC: $pvc_inicial"

paso "2/7 · Datos iniciales" "Consultamos la base de datos y la plantilla de jugadores antes de modificarla."
sql "SELECT current_database() AS base_de_datos;
$jugadores"

paso "3/7 · Insertar un jugador de prueba" "El ID -1 evita avanzar la secuencia. Busca el nuevo jugador al final de la tabla."
sql "INSERT INTO jugadores (id, nombre, posicion) OVERRIDING SYSTEM VALUE
VALUES (-1, 'Prueba PVC DEV', 'Portero') RETURNING id, nombre, posicion;"

# Solo limpiamos si nuestro INSERT tuvo éxito. También se ejecuta al cancelar.
trap limpiar EXIT
trap 'exit 130' INT TERM HUP
sql "$jugadores"

paso "4/7 · Recrear db-0" "Se cerrarán las conexiones a PostgreSQL en DEV. Eliminamos solo el pod y conservamos el PVC."
dev delete pod db-0 --timeout=60s
echo "Esperamos a que el StatefulSet cree otro db-0 y Kubernetes lo marque como listo."
dev wait --for=create pod/db-0 --timeout=60s
dev wait --for=condition=Ready pod/db-0 --timeout=120s

# El pod puede aparecer como listo antes de que PostgreSQL acepte consultas.
echo "Comprobamos que PostgreSQL ya acepta consultas."
intentos=0
until sql "SELECT 1 AS conexion;"; do
    intentos=$((intentos + 1))
    if [ "$intentos" -ge 15 ]; then
        echo "ERROR: PostgreSQL no responde." >&2
        exit 1
    fi
    sleep 2
done

paso "5/7 · Comparar los identificadores" "El pod debe tener un UID nuevo y el PVC debe conservar el anterior."
uid_nuevo=$(dev get pod db-0 -o jsonpath='{.metadata.uid}')
printf 'Pod antes:   %s\nPod después: %s\n' "$uid_inicial" "$uid_nuevo"
pvc_nuevo=$(dev get pvc "$pvc" -o jsonpath='{.metadata.uid}')
printf 'PVC antes:   %s\nPVC después: %s\n' "$pvc_inicial" "$pvc_nuevo"
if [ "$uid_nuevo" = "$uid_inicial" ] || [ "$pvc_nuevo" != "$pvc_inicial" ]; then
    echo "ERROR: el pod no se recreó o cambió el PVC." >&2
    exit 1
fi

paso "6/7 · Comprobar la persistencia" "El SQL inicial no contiene a Prueba PVC DEV. Si aparece, el nuevo pod conservó los datos."
sql "$jugadores"
filas=$(sql "SELECT COUNT(*) FROM jugadores WHERE $temporal;" valor)
echo "Jugadores de prueba encontrados: $filas"
if [ "$filas" != 1 ]; then
    echo "ERROR: el jugador no se ha conservado." >&2
    exit 1
fi

paso "7/7 · Restaurar la tabla" "Borramos únicamente el jugador de prueba y consultamos el resultado final."
limpiar
trap - EXIT INT TERM HUP
sql "SELECT COUNT(*) AS jugadores_finales FROM jugadores;"
echo "OK: cambió el pod, se mantuvo el PVC y el jugador sobrevivió a la recreación."
