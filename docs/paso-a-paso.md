# Cómo se arma este proyecto de 0 a 100

Guía para reconstruir el repo desde una carpeta vacía, en el orden en que conviene crear cada archivo. Cada paso dice qué archivo se crea, por qué, qué comando se corre y qué salida esperar. El código de referencia es el de este repo: si algo de acá no coincide con los archivos, mandan los archivos.

Al final hay una sección con el orden real en que se hizo (según `git log`) y los errores que aparecieron en el camino.

## 1. Requisitos

| Qué instalar | Para qué |
|---|---|
| Git | Versionar el proyecto y subirlo a GitHub |
| Docker con Compose v2 (en Windows, Docker Desktop) | Correr las dos bases PostgreSQL, el S3 de mentira (Moto) y la herramienta de respaldo sin instalar nada de eso en la PC |
| Bash (en Windows, Git Bash) | Correr `scripts/demo.sh` |
| `openssl` (viene con Git Bash y con casi cualquier Linux) | Generar una contraseña aleatoria de PostgreSQL en cada corrida |
| ShellCheck (opcional en la PC; el runner de GitHub ya lo trae) | Revisar los scripts antes de que los corra el CI |
| Una cuenta de GitHub | Para el CI (GitHub Actions) y la página (GitHub Pages). No hace falta cuenta en ninguna nube |

`pg_dump`, `pg_restore`, `psql`, `age` y la AWS CLI **no** se instalan en la PC: van dentro de la imagen de Docker del paso 4.

Comprobar que está todo:

```bash
docker compose version   # Docker Compose version v2.x
openssl version
git --version
```

## 2. Repo vacío, `.gitignore` y `.gitattributes`

```bash
mkdir postgres-backup-restore && cd postgres-backup-restore && git init
```

- **`.gitignore`** con `claves/` y `.env`. Va primero porque la demo va a generar una clave privada de age en `./claves/`: si el ignore no existe antes, es fácil subirla por error.
- **`.gitattributes`** con `eol=lf` para `*.sh`, `*.yml`, `*.sql` y `Dockerfile`. En Windows Git convierte los finales de línea a CRLF, y un script con CRLF falla dentro de un contenedor Linux. Así los scripts quedan con LF aunque se editen en Windows.

## 3. Datos de ejemplo: `datos/semilla.sql`

Tres tablas de una tienda (`productos`, `pedidos`, `pedido_items`) con claves primarias, foráneas y `CHECK`, cargadas con `generate_series`: 500 productos, 2000 pedidos y 2000 ítems. Es lo justo para que la comparación del final tenga algo que comparar (filas, contenido y dos secuencias `serial`).

No se corre a mano: el contenedor oficial de PostgreSQL ejecuta todo lo que haya en `/docker-entrypoint-initdb.d/` la primera vez que arranca con un volumen vacío, y el paso 5 monta este archivo ahí.

## 4. La imagen de la herramienta: `Dockerfile`

Parte de `postgres:18.7-bookworm` fijada por digest (`@sha256:…`), por dos motivos: trae `pg_dump` y `pg_restore` de la **misma versión** que las bases (un `pg_dump` más viejo que el servidor se niega a respaldar), y el digest garantiza que siempre se baja la misma imagen aunque alguien mueva el tag.

Encima instala con `apt-get` sólo `age` (cifrado), `awscli` (S3) y `ca-certificates` (TLS contra un S3 real), borra la caché de apt, copia `scripts/` a `/usr/local/bin/` y cambia a `USER postgres` para no correr como root.

Se prueba más adelante con `docker compose build`, cuando ya existe el Compose.

## 5. El entorno: `docker-compose.yml`

Cuatro servicios:

| Servicio | Imagen | Para qué |
|---|---|---|
| `origen` | PostgreSQL 18 (mismo digest) | Base con datos: monta `datos/semilla.sql` en `docker-entrypoint-initdb.d` en solo lectura |
| `destino` | PostgreSQL 18 | Base vacía donde se restaura |
| `s3` | `motoserver/moto:5.2.6` fijada por digest | Emula la API de S3 en `http://s3:5000`, sin cuenta ni costo |
| `respaldo` | `build: .` (el `Dockerfile`) | Corre los scripts. `entrypoint: sleep infinity` para que quede vivo y la demo le mande comandos con `docker compose exec` |

Detalles que importan:

- Las dos bases tienen `healthcheck` con `pg_isready`, y `respaldo` tiene `depends_on` con `condition: service_healthy`: así `up --wait` no devuelve el control hasta que las bases aceptan conexiones.
- Los valores sensibles vienen de variables con `${VAR:?mensaje}` (`PG_CLAVE`, `S3_ACCESS_KEY`, `S3_SECRET_KEY`, `AGE_PUBLICA`): si falta una, Compose corta con un mensaje claro en vez de levantar una base sin contraseña.
- `./claves` se monta en `/claves` en solo lectura. En la demo el mismo contenedor respalda y restaura, por eso ve la clave privada; en producción el servidor que respalda no la tendría.

Verificación (las variables de relleno sólo sirven para que Compose pueda leer el archivo):

```bash
PG_CLAVE=x S3_ACCESS_KEY=x S3_SECRET_KEY=x AGE_PUBLICA=x docker compose config --quiet && echo OK
```

## 6. Los scripts, en el orden en que se usan

Todos empiezan con `set -euo pipefail` (cortar ante el primer error, variable sin definir o falla en medio de un `|`) y validan sus argumentos con `${1:?}` y sus variables con `: "${VAR:?}"`. Los mensajes que imprimen están en inglés porque su salida se publica en la página.

### 6.1 `scripts/preparar-bucket.sh`

Se corre **una sola vez y con una credencial de administración**. Crea el bucket si no existe (`head-bucket || create-bucket`), activa el versionado y carga dos reglas de ciclo de vida:

- `retencion-30-dias`: los respaldos expiran a los 30 días, y como el bucket está versionado eso sólo deja un *delete marker*; `NoncurrentVersionExpiration` borra la versión vieja 30 días después.
- `limpiar-delete-markers`: `ExpiredObjectDeleteMarker` limpia los marcadores que quedan solos.

Por qué va aparte de `respaldar.sh`: así la credencial del servidor de la base sólo necesita `s3:PutObject` y, si lo comprometen, no puede acortar la retención.

Salida esperada: `Bucket ready: s3://respaldos-tienda (versioning on, 30-day retention + 30 days for old versions)`.

### 6.2 `scripts/respaldar.sh <host>`

1. Arma el nombre `tienda-<fecha UTC>.dump.age` con `date -u`.
2. `pg_dump --format=custom --no-owner | age -r "$AGE_PUBLICA"`: el dump sale cifrado con la clave **pública** y nunca queda en claro en el disco. Gracias a `pipefail`, si `pg_dump` falla, falla el respaldo.
3. Calcula el SHA-256 con `sha256sum` y el tamaño con `stat -c %s`; si pesa 1 KiB o menos, corta (un dump vacío cifrado igual ocupa algo).
4. `aws s3 cp … --metadata sha256=<suma>`: sube el archivo con su hash como metadata del objeto.
5. `trap 'rm -f …' EXIT` borra el temporal pase lo que pase.

Salida esperada: `Backup uploaded: s3://respaldos-tienda/tienda-<fecha>.dump.age (<bytes> bytes, sha256 <hash>)`. En el CI ronda los 36 000 bytes.

### 6.3 `scripts/restaurar.sh <host> <clave privada>`

1. Busca el objeto más nuevo con JMESPath: `--query 'sort_by(Contents,&LastModified)[-1].Key'`. Si el bucket está vacío la AWS CLI devuelve `None` y el script corta.
2. Lo baja a `/tmp/$(basename key)`: el `basename` evita que una key con `../` escriba fuera de `/tmp`.
3. Lee el hash guardado (`head-object --query Metadata.sha256`), recalcula el del archivo y, si no coinciden, termina con **código 2** sin tocar la base.
4. `age -d -i <clave> | pg_restore --single-transaction --exit-on-error`: si algo falla a mitad de camino, la base queda como estaba y no restaurada a medias.

Salida esperada: `Integrity OK (<hash>)` y `Restored tienda-<fecha>.dump.age into destino`.

### 6.4 `scripts/comparar.sh <origen> <destino>`

Arma una «huella» de cada base y las compara como texto:

- columnas y tipos de todas las tablas del esquema `public`, desde `information_schema.columns`;
- por cada tabla (sacada de `information_schema.tables`, así una tabla de más o de menos también es diferencia): cantidad de filas y `md5` del contenido ordenado;
- el valor de cada secuencia, desde `pg_sequences`.

Si coinciden imprime las filas y `Restore identical to source (columns, rows, content and sequences).`; si no, muestra el `diff` y sale con 1. Con la semilla, la salida tiene esta forma (los `md5` cambian en cada corrida porque la semilla usa `random()`):

```
pedido_items: 2000 rows, md5 <hash>
pedidos: 2000 rows, md5 <hash>
productos: 500 rows, md5 <hash>
sequences: pedidos_id_seq=2000 productos_id_seq=500
Restore identical to source (columns, rows, content and sequences).
```

### 6.5 `scripts/demo.sh`: todo junto con un comando

Es lo que corre el CI. En orden:

1. `cd` a la raíz del repo, `export MSYS_NO_PATHCONV=1` (ver «Errores» más abajo), `mkdir -p claves`.
2. Contraseña de PostgreSQL nueva con `openssl rand -hex 16`; credenciales de relleno para Moto; `AGE_PUBLICA=placeholder` para que Compose pueda leer el archivo antes de tener la clave.
3. `docker compose down -v --remove-orphans`: empieza siempre de cero, para que se pueda repetir.
4. `docker compose build -q respaldo` y, si no existe `claves/respaldo.agekey`, lo genera con `age-keygen` dentro del contenedor. Saca la clave pública con `grep -o 'age1[0-9a-z]*'` y la imprime (`Public key: age1…`). La clave se reutiliza en las corridas siguientes.
5. `docker compose up -d --wait origen destino s3` y después `up -d respaldo`.
6. Corre dentro del contenedor, con `docker compose exec -T`: `preparar-bucket.sh` (con otra credencial, `admin-emulador`), `respaldar.sh origen`, `restaurar.sh destino /claves/respaldo.agekey` y `comparar.sh origen destino`.
7. **Prueba negativa de la comparación:** avanza `pedidos_id_seq` en el destino con `nextval` y exige que `comparar.sh` ahora falle (`Difference detected, as expected.`).
8. **Prueba de alteración:** baja el último respaldo, le agrega un byte, lo vuelve a subir con el SHA-256 **viejo** en la metadata y corre `restaurar.sh`: tiene que salir con código 2 (`Refused as expected (exit code 2).`).

Correrlo:

```bash
bash scripts/demo.sh
```

Termina con:

```
Demo complete: encrypted backup, identical restore, and corrupted backups refused.
```

Se puede correr otra vez enseguida y tiene que volver a pasar. Para apagar y borrar todo:

```bash
PG_CLAVE=x S3_ACCESS_KEY=x S3_SECRET_KEY=x AGE_PUBLICA=x docker compose down -v
```

## 7. Cómo se prueba

No hay una suite aparte: la prueba **es** la demo, y es la misma en la PC y en el CI.

- `shellcheck scripts/*.sh`: sin salida si está todo bien.
- `bash scripts/demo.sh`: código de salida 0 y la última línea de arriba. Cubre el caso feliz (respaldo, restauración idéntica) y dos negativos (una diferencia en el destino tiene que detectarse y un respaldo alterado tiene que rechazarse).
- Correrla dos veces seguidas comprueba que no depende de limpiar a mano.

## 8. El CI: `.github/workflows/respaldo.yml`

Se dispara en push a `main`, en cada PR (en los dos casos salvo cambios sólo en `site/` o en archivos `.md`), todos los domingos a las 06:41 UTC con `schedule` y a mano (`workflow_dispatch`). Un job en `ubuntu-24.04`, que ya trae Docker, Compose y ShellCheck:

1. `actions/checkout` fijada por SHA de commit, con `persist-credentials: false`.
2. `shellcheck scripts/*.sh`.
3. `bash scripts/demo.sh`, con la salida guardada en `last-run.txt` con `tee` (la primera línea dice commit, disparador y número de corrida). Antes, `sed` cambia `tienda-<fecha>` por `tienda-<timestamp>`: el log se publica y no lleva fechas ni horas.
4. La demo otra vez, agregando su salida al mismo archivo.
5. `actions/upload-artifact` sube `last-run.txt` como artefacto `demo-log` (90 días).
6. Si algo falló, `docker compose logs`; siempre, `docker compose down -v`.

Un segundo job, `keepalive`, corre sólo en el `schedule` y vuelve a habilitar el workflow por API (`gh api -X PUT .../actions/workflows/respaldo.yml/enable`, con `actions: write`): GitHub pausa los cron tras 60 días sin actividad en el repo.

Permisos mínimos (`permissions: contents: read`) y, a nivel del job, variables de relleno (`PG_CLAVE: x`, etc.) para que los pasos de logs y apagado puedan leer el Compose.

Para agregarlo: crear el archivo, hacer push a `main` y mirar la corrida:

```bash
gh run watch <id> -R <usuario>/postgres-backup-restore --exit-status
```

## 9. La página: `site/index.html` y `.github/workflows/pages.yml`

- **`site/index.html`**: un solo archivo HTML con CSS y JavaScript adentro, sin frameworks ni CDNs, en inglés. Explica el flujo y muestra la salida de la última corrida: hace `fetch('last-run.txt')` y la pone con `textContent` (nunca `innerHTML`, así el log no puede inyectar HTML). El log ya llega sin fechas ni horas desde `respaldo.yml`.
- **`pages.yml`**: corre cuando termina bien `respaldo.yml` en `main` (`workflow_run`), cuando un push a `main` toca `site/` o el propio workflow, y a mano. El job `construir` sólo acepta corridas exitosas que no vengan de un PR, baja el artefacto `demo-log` con `gh run download` (si no vino de `workflow_run`, busca la última corrida exitosa de `main` con `gh run list`; si el artefacto ya expiró a los 90 días, baja con `curl` el `last-run.txt` ya publicado), comprueba que `site/last-run.txt` no esté vacío ni tenga fechas u horas (un `grep` que hace fallar el job) y sube `site/` con `actions/upload-pages-artifact`. El job `publicar` es el único con `pages: write` e `id-token: write` y despliega con `actions/deploy-pages`.

Para que funcione, en GitHub: **Settings → Pages → Source: GitHub Actions** (crea el entorno `github-pages`). Así la página no repite la demo: muestra la misma corrida que el badge.

Comprobación:

```bash
curl -s -o /dev/null -w '%{http_code}\n' https://<usuario>.github.io/postgres-backup-restore/   # 200
```

## 10. README

Al final, el `README.md` con el resumen en inglés, el diagrama Mermaid, el inicio rápido, cómo usarlo contra una base y un S3 reales (con la política IAM mínima de `s3:PutObject`), las tablas de herramientas y metodologías, «Qué salió mal» y «Qué mejoraría». Este documento está enlazado desde ahí.

## Cómo se hizo en realidad (según `git log`)

El orden de arriba es el recomendado para reconstruirlo. El historial real fue así:

1. **Primer commit:** `.gitattributes`, `.gitignore`, `Dockerfile`, `docker-compose.yml`, `datos/semilla.sql`, `respaldar.sh`, `restaurar.sh`, `comparar.sh`, `demo.sh` y `respaldo.yml`, todo junto. En esa versión `respaldar.sh` también creaba el bucket y configuraba la retención, y `comparar.sh` tenía las tres tablas escritas a mano.
2. **Arreglos de ShellCheck** y variables de relleno para los pasos de logs y apagado del CI.
3. **README** completo.
4. **Página:** `site/index.html` y `pages.yml`. La primera versión de `pages.yml` volvía a correr la demo entera para publicar su salida.
5. **Demo repetible en una PC:** `docker compose down -v` al empezar `demo.sh`.
6. **CI con dos corridas seguidas** de la demo, para comprobar que se puede repetir.
7. **Revisión grande:** nace `preparar-bucket.sh` (la configuración del bucket sale de `respaldar.sh`, que queda sólo con `s3:PutObject`), retención con `NoncurrentVersionExpiration` y `ExpiredObjectDeleteMarker`, `restaurar.sh` con `basename` y `--single-transaction`, `comparar.sh` genérico desde `information_schema` y con secuencias (y la demo exige que detecte una secuencia cambiada), `MSYS_NO_PATHCONV=1`, mensajes en inglés, imágenes fijadas por digest, y `respaldo.yml` que deja la salida como artefacto `demo-log`.
8. **La página deja de repetir la demo:** `pages.yml` pasa a `workflow_run` y publica el artefacto de la corrida de `respaldo.yml`; mejoras de accesibilidad y contraste en la página.
9. **La página deja de mostrar fechas y horas** de la corrida.
10. **Las fechas salen del log en el origen** (`respaldo.yml`) y `pages.yml` falla si aparece una; job `keepalive` para el cron y reuso del log publicado si el artefacto expiró.

## Errores que aparecieron en el camino

Tomados de «Qué salió mal y cómo lo resolví» del README:

- **ShellCheck cortó el primer push:** SC2155 (`export VAR=$(...)` oculta el código de salida del comando), SC2015 (`A && B || C` no es un if/else) y SC2016 (comillas simples en un `bash -c`). Se separó el `export` de la asignación, se usó un `if` explícito y se documentó con `# shellcheck disable=SC2016` que esas variables se expanden adentro del contenedor a propósito.
- **El paso de apagado del CI también falló** con `required variable PG_CLAVE is missing a value`: Compose exige las variables obligatorias hasta para `down`. Se agregaron valores de relleno sólo para los pasos de logs y apagado.
- **La demo no se podía repetir en una PC.** En el CI funcionaba porque el runner es nuevo, pero localmente la segunda corrida fallaba: la contraseña aleatoria cambia, Compose recrea las bases pero conserva su volumen anónimo (con la contraseña vieja) y el destino ya tenía las tablas, así que `pg_restore --exit-on-error` cortaba con «already exists». Arreglo: `docker compose down -v` al principio de `demo.sh`, y el CI corre la demo dos veces.
- **En Windows con Git Bash la demo moría al restaurar.** Git Bash convierte los argumentos que parecen rutas Unix al llamar a un programa de Windows: `/claves/respaldo.agekey` le llegaba a `docker.exe` como `C:/Program Files/Git/claves/respaldo.agekey`. Arreglo: `export MSYS_NO_PATHCONV=1` en `demo.sh` (en Linux y macOS no tiene efecto).
- **Probar el rechazo de un respaldo alterado no es trivial:** si se cambia el archivo y también la metadata, el SHA-256 coincide. La prueba conserva el hash original a propósito para simular un archivo corrompido o reemplazado. Esto detecta corrupción, no autentica a quien escribe en el bucket (ver «Qué mejoraría» en el README).
