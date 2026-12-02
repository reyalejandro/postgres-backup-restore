#!/usr/bin/env bash
# Respaldo cifrado: pg_dump (formato custom) → cifrado con age (clave pública) → subida a S3 con su SHA-256.
# El servidor sólo tiene la clave PÚBLICA y una credencial con s3:PutObject: aunque lo comprometan, no puede leer
# los respaldos ni cambiar la retención del bucket (eso lo configura preparar-bucket.sh con otra credencial).
# Uso: respaldar.sh <host de la base>
set -euo pipefail
host=${1:?Uso: respaldar.sh <host>}
: "${S3_ENDPOINT:?}" "${S3_BUCKET:?}" "${AGE_PUBLICA:?}"

nombre="tienda-$(date -u +%Y%m%dT%H%M%SZ).dump.age"
archivo="/tmp/${nombre}"
trap 'rm -f "$archivo"' EXIT

# set -o pipefail: si pg_dump falla, falla todo el respaldo (no se sube un archivo vacío cifrado)
pg_dump -h "$host" --format=custom --no-owner | age -r "$AGE_PUBLICA" -o "$archivo"
suma=$(sha256sum "$archivo" | cut -d' ' -f1)
tam=$(stat -c %s "$archivo")
[ "$tam" -gt 1024 ] || { echo "Backup is only ${tam} bytes: something went wrong" >&2; exit 1; }

aws --endpoint-url "$S3_ENDPOINT" s3 cp "$archivo" "s3://${S3_BUCKET}/${nombre}" --metadata "sha256=${suma}" --only-show-errors
echo "Backup uploaded: s3://${S3_BUCKET}/${nombre} (${tam} bytes, sha256 ${suma})"
