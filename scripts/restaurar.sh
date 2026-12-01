#!/usr/bin/env bash
# Restauración verificada: baja el último respaldo, comprueba el SHA-256 guardado al subirlo, lo descifra con la
# clave PRIVADA (que no vive en el servidor de producción) y lo restaura en una base vacía.
# Uso: restaurar.sh <host de destino> <archivo de clave privada age>
set -euo pipefail
host=${1:?Uso: restaurar.sh <host> <clave>}; clave=${2:?Uso: restaurar.sh <host> <clave>}
: "${S3_ENDPOINT:?}" "${S3_BUCKET:?}"
s3() { aws --endpoint-url "$S3_ENDPOINT" "$@"; }

ultimo=$(s3 s3api list-objects-v2 --bucket "$S3_BUCKET" --query 'sort_by(Contents,&LastModified)[-1].Key' --output text)
[ "$ultimo" != None ] || { echo "No hay respaldos en s3://${S3_BUCKET}" >&2; exit 1; }
archivo="/tmp/${ultimo}"
trap 'rm -f "$archivo"' EXIT
s3 s3 cp "s3://${S3_BUCKET}/${ultimo}" "$archivo" --only-show-errors

esperada=$(s3 s3api head-object --bucket "$S3_BUCKET" --key "$ultimo" --query 'Metadata.sha256' --output text)
real=$(sha256sum "$archivo" | cut -d' ' -f1)
if [ "$esperada" != "$real" ]; then
  echo "SHA-256 distinto: el respaldo ${ultimo} fue alterado o se corrompió. No se restaura." >&2
  exit 2
fi
echo "Integridad OK (${real})"

age -d -i "$clave" "$archivo" | pg_restore -h "$host" --dbname="$PGDATABASE" --no-owner --exit-on-error
echo "Restaurado ${ultimo} en ${host}"
