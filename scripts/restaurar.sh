#!/usr/bin/env bash
# Restauración verificada: baja el último respaldo, comprueba el SHA-256 guardado al subirlo, lo descifra con la
# clave PRIVADA (que no vive en el servidor de producción) y lo restaura en una base vacía.
# El SHA-256 detecta archivos corruptos o reemplazados sin actualizar la metadata; NO autentica: quien puede escribir
# en el bucket puede subir otro respaldo con su propio hash (ver «Qué mejoraría» en el README).
# Uso: restaurar.sh <host de destino> <archivo de clave privada age>
set -euo pipefail
host=${1:?Uso: restaurar.sh <host> <clave>}; clave=${2:?Uso: restaurar.sh <host> <clave>}
: "${S3_ENDPOINT:?}" "${S3_BUCKET:?}"
s3() { aws --endpoint-url "$S3_ENDPOINT" "$@"; }

ultimo=$(s3 s3api list-objects-v2 --bucket "$S3_BUCKET" --query 'sort_by(Contents,&LastModified)[-1].Key' --output text)
[ "$ultimo" != None ] || { echo "No backups in s3://${S3_BUCKET}" >&2; exit 1; }
archivo="/tmp/$(basename "$ultimo")" # la key viene del bucket: basename evita que una key con ../ escriba fuera de /tmp
trap 'rm -f "$archivo"' EXIT
s3 s3 cp "s3://${S3_BUCKET}/${ultimo}" "$archivo" --only-show-errors

esperada=$(s3 s3api head-object --bucket "$S3_BUCKET" --key "$ultimo" --query 'Metadata.sha256' --output text)
real=$(sha256sum "$archivo" | cut -d' ' -f1)
if [ "$esperada" != "$real" ]; then
  echo "SHA-256 mismatch: backup ${ultimo} is corrupted or was altered. Not restoring." >&2
  exit 2
fi
echo "Integrity OK (${real})"

# --single-transaction: si algo falla a mitad de camino, la base queda como estaba y no restaurada a medias
age -d -i "$clave" "$archivo" | pg_restore -h "$host" --dbname="$PGDATABASE" --no-owner --single-transaction --exit-on-error
echo "Restored ${ultimo} into ${host}"
