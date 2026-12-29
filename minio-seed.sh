#!/usr/bin/env bash
set -euo pipefail

entorno=${1:?Indica el entorno dev o pro}
contexto="k3d-$entorno"
kube=(kubectl --context "$contexto" -n "$entorno")
images_dir=app/static/images

# Leemos los valores que Helm ha aplicado en este entorno.
minio=$(helm get values seleccion --kube-context "$contexto" -n "$entorno" --all -o json | jq -e '.minio')
bucket=$(jq -er '.bucket' <<< "$minio")
pod="$(jq -er '.statefulset.name' <<< "$minio")-0"

# Como triggers_replace en la P2, comparamos el contenedor, el bucket, el script
# y los nombres y contenidos de las imágenes. El orden de los archivos debe ser estable.
estado=$("${kube[@]}" get pod "$pod" -o json)
contenedor=$(jq -er '.status.containerStatuses[0].containerID' <<< "$estado")
anterior=$(jq -r '.metadata.annotations["minio-seed-hash"] // ""' <<< "$estado")
huella=$({
  printf '%s\n' "$contenedor" "$bucket"
  sha256sum "$0"
  cd "$images_dir"
  find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
} | sha256sum | cut -d' ' -f1)

if [[ "$huella" == "$anterior" ]]; then
  echo "MinIO ($entorno) sin cambios. Se omite la carga de imágenes."
  exit 0
fi

# Como en la P2, tar conserva las rutas relativas y mc usa las credenciales del contenedor.
echo "Subiendo las imágenes al bucket $bucket de MinIO ($entorno)..."
tar -C "$images_dir" -cf - . | "${kube[@]}" exec -i "$pod" -- bash -euc '
  bucket=$1
  work=$(mktemp -d)
  trap '\''rm -rf -- "$work"'\'' EXIT
  mkdir "$work/images"
  tar -xf - -C "$work/images"

  export MC_CONFIG_DIR="$work/mc"
  mc alias set seed "http://127.0.0.1:${MINIO_API_PORT_NUMBER}" \
    "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" >/dev/null
  mc mb --ignore-existing "seed/$bucket"
  mc cp --recursive "$work/images/" "seed/$bucket/"
  mc anonymous set download "seed/$bucket"
' bash "$bucket"

# Si la carga falla, no guardamos la huella y el próximo despliegue lo reintentará.
"${kube[@]}" annotate pod "$pod" "minio-seed-hash=$huella" --overwrite
