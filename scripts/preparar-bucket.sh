#!/usr/bin/env bash
# Configuración del bucket, una sola vez y con una credencial de ADMINISTRACIÓN (no la del servidor de la base):
# crea el bucket, activa el versionado y fija la retención. Así el servidor que respalda sólo necesita
# s3:PutObject y, si lo comprometen, no puede acortar la retención ni borrar respaldos.
# Uso: preparar-bucket.sh
set -euo pipefail
: "${S3_ENDPOINT:?}" "${S3_BUCKET:?}"
s3() { aws --endpoint-url "$S3_ENDPOINT" "$@"; }

s3 s3api head-bucket --bucket "$S3_BUCKET" 2>/dev/null || s3 s3api create-bucket --bucket "$S3_BUCKET" >/dev/null
s3 s3api put-bucket-versioning --bucket "$S3_BUCKET" --versioning-configuration Status=Enabled
# Con versionado, Expiration sólo pone un delete marker: la versión anterior se borra con NoncurrentVersionExpiration
# 30 días después (hasta entonces se puede recuperar) y la segunda regla limpia los delete markers que quedan solos.
s3 s3api put-bucket-lifecycle-configuration --bucket "$S3_BUCKET" --lifecycle-configuration '{"Rules":[
  {"ID":"retencion-30-dias","Status":"Enabled","Filter":{"Prefix":""},
   "Expiration":{"Days":30},"NoncurrentVersionExpiration":{"NoncurrentDays":30}},
  {"ID":"limpiar-delete-markers","Status":"Enabled","Filter":{"Prefix":""},
   "Expiration":{"ExpiredObjectDeleteMarker":true}}]}'
echo "Bucket ready: s3://${S3_BUCKET} (versioning on, 30-day retention + 30 days for old versions)"
