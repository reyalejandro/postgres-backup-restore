#!/usr/bin/env bash
# Respaldo cifrado: pg_dump (formato custom) → cifrado con age (clave pública) → subida a S3 con su SHA-256.
# El servidor sólo tiene la clave PÚBLICA: aunque lo comprometan, no puede leer los respaldos.
# Uso: respaldar.sh <host de la base>
set -euo pipefail
host=${1:?Uso: respaldar.sh <host>}
: "${S3_ENDPOINT:?}" "${S3_BUCKET:?}" "${AGE_PUBLICA:?}"
s3() { aws --endpoint-url "$S3_ENDPOINT" "$@"; }

nombre="tienda-$(date -u +%Y%m%dT%H%M%SZ).dump.age"
archivo="/tmp/${nombre}"
trap 'rm -f "$archivo"' EXIT

# Bucket con versionado y retención: los respaldos viejos se borran solos a los 30 días
s3 s3api head-bucket --bucket "$S3_BUCKET" 2>/dev/null || s3 s3api create-bucket --bucket "$S3_BUCKET" >/dev/null
s3 s3api put-bucket-versioning --bucket "$S3_BUCKET" --versioning-configuration Status=Enabled
s3 s3api put-bucket-lifecycle-configuration --bucket "$S3_BUCKET" --lifecycle-configuration \
  '{"Rules":[{"ID":"retencion-30-dias","Status":"Enabled","Filter":{"Prefix":""},"Expiration":{"Days":30}}]}'

# set -o pipefail: si pg_dump falla, falla todo el respaldo (no se sube un archivo vacío cifrado)
pg_dump -h "$host" --format=custom --no-owner | age -r "$AGE_PUBLICA" -o "$archivo"
suma=$(sha256sum "$archivo" | cut -d' ' -f1)
tam=$(stat -c %s "$archivo")
[ "$tam" -gt 1024 ] || { echo "El respaldo pesa ${tam} bytes: algo salió mal" >&2; exit 1; }

s3 s3 cp "$archivo" "s3://${S3_BUCKET}/${nombre}" --metadata "sha256=${suma}" --only-show-errors
echo "Respaldo subido: s3://${S3_BUCKET}/${nombre} (${tam} bytes, sha256 ${suma})"
