#!/usr/bin/env bash
# Demostración de punta a punta con un solo comando (es lo mismo que corre el CI):
#   0. borra contenedores y volúmenes de una corrida anterior, para poder repetirla
#   1. genera un par de claves age (la privada queda sólo en ./claves)
#   2. levanta la base de origen con datos, una base vacía y el almacenamiento S3
#   3. respalda, restaura en la base vacía y compara las dos tabla por tabla
#   4. altera el respaldo a propósito y comprueba que la restauración lo rechaza
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p claves
export PG_CLAVE="${PG_CLAVE:-$(openssl rand -hex 16)}" S3_ACCESS_KEY=emulador S3_SECRET_KEY=emulador
export AGE_PUBLICA=placeholder

# Siempre desde cero: sin esto, una segunda corrida reusa el volumen de la base (contraseña vieja, tablas ya
# restauradas en destino) y falla. En el CI no hace nada porque el runner es nuevo.
docker compose down -v --remove-orphans >/dev/null 2>&1 || true

docker compose build -q respaldo
[ -s claves/respaldo.agekey ] || docker compose run --rm --no-deps -T --entrypoint age-keygen respaldo 2>/dev/null > claves/respaldo.agekey
AGE_PUBLICA=$(grep -o 'age1[0-9a-z]*' claves/respaldo.agekey)
export AGE_PUBLICA
echo "Clave pública: ${AGE_PUBLICA}"

docker compose up -d --wait origen destino s3
docker compose up -d respaldo
ejecutar() { docker compose exec -T respaldo "$@"; }

echo "== 1. Respaldo cifrado"
ejecutar respaldar.sh origen
echo "== 2. Restauración en una base vacía"
ejecutar restaurar.sh destino /claves/respaldo.agekey
echo "== 3. Comparación origen / destino"
ejecutar comparar.sh origen destino

echo "== 4. Un respaldo alterado tiene que ser rechazado"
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
  echo "Rechazado como corresponde (código 2)."
else
  echo "El respaldo alterado NO fue rechazado (código ${codigo})" >&2
  exit 1
fi

echo "Demostración completa: respaldo cifrado, restauración idéntica y detección de alteraciones."
