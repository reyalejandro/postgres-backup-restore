#!/usr/bin/env bash
# Demostración de punta a punta con un solo comando (es lo mismo que corre el CI):
#   0. borra contenedores y volúmenes de una corrida anterior, para poder repetirla
#   1. genera un par de claves age (la privada queda sólo en ./claves)
#   2. levanta la base de origen con datos, una base vacía y el almacenamiento S3, y prepara el bucket
#   3. respalda, restaura en la base vacía y compara las dos (y comprueba que la comparación detecta una fila y una
#      secuencia cambiadas)
#   4. altera el respaldo a propósito y comprueba que la restauración lo rechaza
set -euo pipefail
cd "$(dirname "$0")/.."
# Git Bash en Windows convierte argumentos como /claves/... en C:/Program Files/Git/claves/... al pasarlos a docker.exe
export MSYS_NO_PATHCONV=1
mkdir -p claves
PG_CLAVE=$(openssl rand -hex 16)
export PG_CLAVE S3_ACCESS_KEY=emulador S3_SECRET_KEY=emulador AGE_PUBLICA=placeholder

# Siempre desde cero: sin esto, una segunda corrida reusa el volumen de la base (contraseña vieja, tablas ya
# restauradas en destino) y falla. En el CI no hace nada porque el runner es nuevo.
docker compose down -v --remove-orphans >/dev/null 2>&1 || true

docker compose build -q respaldo
[ -s claves/respaldo.agekey ] || docker compose run --rm --no-deps -T --entrypoint age-keygen respaldo 2>/dev/null > claves/respaldo.agekey
AGE_PUBLICA=$(grep -o 'age1[0-9a-z]*' claves/respaldo.agekey)
export AGE_PUBLICA
echo "Public key: ${AGE_PUBLICA}"

docker compose --progress quiet up -d --wait origen destino s3
docker compose --progress quiet up -d respaldo
ejecutar() { docker compose exec -T respaldo "$@"; }

echo "== 0. Bucket setup (once, with an admin credential; Moto does not enforce IAM)"
ejecutar env AWS_ACCESS_KEY_ID=admin-emulador AWS_SECRET_ACCESS_KEY=admin-emulador preparar-bucket.sh
# Leer lo que quedó aplicado, no confiar en que los put no fallaron en silencio
# shellcheck disable=SC2016 # las variables se expanden adentro del contenedor, no acá
ejecutar env AWS_ACCESS_KEY_ID=admin-emulador AWS_SECRET_ACCESS_KEY=admin-emulador bash -c '
  s3() { aws --endpoint-url "$S3_ENDPOINT" s3api "$@" --bucket "$S3_BUCKET" --output text; }
  v=$(s3 get-bucket-versioning --query Status)
  r=$(s3 get-bucket-lifecycle-configuration --query "Rules[].[ID,Status,Expiration.Days,NoncurrentVersionExpiration.NoncurrentDays,Expiration.ExpiredObjectDeleteMarker]" | tr -s "[:space:]" " ")
  echo "Applied: versioning ${v}; lifecycle: ${r}"
  if [ "$v" != Enabled ] || [ "$r" != "retencion-30-dias Enabled 30 30 None limpiar-delete-markers Enabled None None True " ]; then
    echo "The bucket does NOT have the expected versioning and lifecycle rules" >&2; exit 1
  fi'
echo "== 1. Encrypted backup"
ejecutar respaldar.sh origen
echo "== 2. Restore into an empty database"
ejecutar restaurar.sh destino /claves/respaldo.agekey
echo "== 3. Compare source and restored database"
ejecutar comparar.sh origen destino
echo "== 3b. The comparison must catch a changed row and an advanced sequence in the restored DB"
debe_fallar() {
  if ejecutar comparar.sh origen destino >/dev/null 2>&1; then
    echo "The comparison did NOT notice the difference ($1)" >&2
    exit 1
  fi
  echo "Difference detected ($1), as expected."
}
ejecutar psql -h destino -qc "UPDATE productos SET stock = stock + 1 WHERE id = 1"
debe_fallar "changed row"
ejecutar psql -h destino -qc "UPDATE productos SET stock = stock - 1 WHERE id = 1"
ejecutar comparar.sh origen destino >/dev/null # vuelta atrás: tiene que dar idéntica de nuevo
ejecutar psql -h destino -qtAc "SELECT nextval('pedidos_id_seq')" >/dev/null
debe_fallar "advanced sequence"

echo "== 4. A tampered backup must be refused"
# shellcheck disable=SC2016 # las variables se expanden adentro del contenedor, no acá
ejecutar bash -c '
  s3() { aws --endpoint-url "$S3_ENDPOINT" "$@"; }
  k=$(s3 s3api list-objects-v2 --bucket "$S3_BUCKET" --query "sort_by(Contents,&LastModified)[-1].Key" --output text)
  suma=$(s3 s3api head-object --bucket "$S3_BUCKET" --key "$k" --query Metadata.sha256 --output text)
  s3 s3 cp "s3://$S3_BUCKET/$k" /tmp/alterado --only-show-errors
  printf "x" >> /tmp/alterado
  s3 s3 cp /tmp/alterado "s3://$S3_BUCKET/$k" --metadata "sha256=$suma" --only-show-errors'
set +e
ejecutar restaurar.sh destino /claves/respaldo.agekey
codigo=$?
set -e
if [ "$codigo" = 2 ]; then
  echo "Refused as expected (exit code 2)."
else
  echo "The tampered backup was NOT refused (exit code ${codigo})" >&2
  exit 1
fi

echo "Demo complete: encrypted backup, identical restore, and corrupted backups refused."
