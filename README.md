# Respaldos de PostgreSQL cifrados, restaurados y comprobados en cada cambio

[![Respaldo y restauración](https://github.com/reyalejandro/postgres-backup-restore/actions/workflows/respaldo.yml/badge.svg)](https://github.com/reyalejandro/postgres-backup-restore/actions/workflows/respaldo.yml)
[![Página](https://github.com/reyalejandro/postgres-backup-restore/actions/workflows/pages.yml/badge.svg)](https://reyalejandro.github.io/postgres-backup-restore/)

> **English summary.** Encrypted PostgreSQL backups that are actually restored and checked. `pg_dump` (custom format) is piped into `age` with a **public** key, uploaded to S3-compatible storage with its SHA-256 as object metadata, then downloaded, integrity-checked, decrypted with the **private** key and restored into an empty database. Both databases are compared (columns, row count and content hash of every table, and every sequence), and a backup altered without updating its stored hash must be rejected with exit code 2 (this catches corruption or a swapped file; it is not authentication, see «Qué mejoraría»). One command (`bash scripts/demo.sh`) runs it all with Docker Compose: two PostgreSQL 18 containers and Moto as the S3 emulator, no cloud account needed. GitHub Actions runs it with ShellCheck on every push to main or PR that changes code, and weekly; the page shows the log of that very run: <https://reyalejandro.github.io/postgres-backup-restore/>.

## Qué resuelve

Un respaldo que nunca se restauró es una suposición. Lo habitual es tener un `pg_dump` programado que nadie prueba hasta el día que hace falta, y ahí aparece el archivo vacío, la clave perdida o la versión incompatible. Este repo resuelve tres cosas:

1. **Confidencialidad:** el respaldo sale cifrado del servidor. El servidor sólo tiene la clave pública de [age](https://github.com/FiloSottile/age): si lo comprometen, el atacante no puede leer los respaldos que ya están en S3.
2. **Integridad:** cada archivo se sube con su SHA-256. Antes de restaurar se recalcula y, si no coincide, el script se niega (código de salida 2). Detecta corrupción o un archivo reemplazado sin actualizar la metadata; no autentica a quien escribe en el bucket (ver «Qué mejoraría»).
3. **Recuperabilidad comprobada:** en cada push a `main` o PR que toque código (no sólo `site/` o archivos `.md`) y todos los domingos el CI restaura el último respaldo en una base vacía y compara el resultado con el origen (columnas, filas, contenido y secuencias). GitHub pausa los `schedule` de repos públicos después de 60 días sin actividad; el job `keepalive` vuelve a habilitar el workflow en cada corrida programada para que eso no pase. La primera línea del log publicado dice el commit y el disparador de la corrida.

Reproduce, con datos sintéticos, la práctica de respaldos cifrados con restauraciones de comprobación que llevo en la tienda online de Master Pet (negocio familiar, backend sobre PostgreSQL), **sin exponer su infraestructura**: no hay hosts, credenciales, nombres de servidores ni datos de clientes reales. Allí las herramientas son otras; acá el objetivo es mostrar el método completo en un entorno que cualquiera puede correr.

## Cómo funciona

```mermaid
flowchart LR
  subgraph Origen["Contenedor origen"]
    PG1[("PostgreSQL 18<br/>tienda: 500 productos,<br/>2000 pedidos")]
  end
  subgraph Herramienta["Contenedor respaldo"]
    D["pg_dump<br/>formato custom"] --> E["age -r<br/>clave PÚBLICA"]
    E --> H["sha256sum"]
    R["sha256 OK?"] --> X["age -d<br/>clave PRIVADA"] --> PR["pg_restore"]
  end
  subgraph S3["Moto (S3)"]
    B[("bucket versionado<br/>retención 30 + 30 días<br/>metadata sha256")]
  end
  subgraph Destino["Contenedor destino"]
    PG2[("PostgreSQL 18<br/>vacía")]
  end
  PG1 --> D
  H -- "aws s3 cp --metadata" --> B
  B -- "último objeto" --> R
  R -- "no: exit 2" --> NO["Rechazado"]
  PR --> PG2
  PG1 -. "comparar.sh<br/>filas + md5 por tabla" .- PG2
```

### Paso a paso (lo que hace `scripts/demo.sh`)

1. **Claves.** Genera un par de claves age con `age-keygen` dentro del contenedor. La privada queda sólo en `./claves/` (ignorada por Git); al contenedor de respaldo le llega la pública por variable de entorno.
2. **Entorno.** Borra lo que haya quedado de una corrida anterior (`docker compose down -v`) y `docker compose up --wait` levanta la base de origen (que carga [`datos/semilla.sql`](datos/semilla.sql) al iniciar), una base vacía y Moto como S3. La contraseña de PostgreSQL se genera al azar con `openssl rand` en cada corrida.
3. **Bucket** ([`preparar-bucket.sh`](scripts/preparar-bucket.sh)). Una sola vez y con una credencial de administración (en la demo, otra clave de acceso; Moto no aplica IAM): crea el bucket, activa el versionado y dos reglas de ciclo de vida. Los respaldos expiran a los 30 días; como el bucket está versionado eso sólo deja un *delete marker*, así que `NoncurrentVersionExpiration` borra la versión vieja 30 días después (hasta entonces se puede recuperar, también si alguien sobrescribe o borra un respaldo) y `ExpiredObjectDeleteMarker` limpia los marcadores que quedan solos. Si los respaldos se cortan más de 30 días, el último deja de verse en el listado y se pierde a los 60: por eso hace falta la alerta de «Qué mejoraría».
4. **Respaldo** ([`respaldar.sh`](scripts/respaldar.sh)). Corre `pg_dump --format=custom | age -r <pública>` con `pipefail` (si `pg_dump` falla, falla el respaldo), rechaza archivos de menos de 1 KiB y sube el resultado con `--metadata sha256=<suma>`. Sólo necesita `s3:PutObject`: si comprometen el servidor, no puede acortar la retención.
5. **Restauración** ([`restaurar.sh`](scripts/restaurar.sh)). Baja el objeto más nuevo a `/tmp` (usa sólo el nombre de archivo de la key), compara su SHA-256 con el guardado, descifra con la clave privada y lo pasa a `pg_restore --single-transaction --exit-on-error` sobre la base vacía: si falla a mitad de camino, no queda una base restaurada a medias.
6. **Comparación** ([`comparar.sh`](scripts/comparar.sh)). Toma las tablas de `information_schema` de cada base y compara columnas, cantidad de filas y un `md5` del contenido de cada tabla, más el valor de cada secuencia. Una tabla que falta, una columna distinta o una secuencia atrasada hacen fallar la comparación. Después la demo avanza una secuencia en el destino y exige que la comparación lo detecte.
7. **Prueba de alteración.** Baja el último respaldo, le agrega un byte, lo vuelve a subir conservando el SHA-256 viejo en la metadata y corre la restauración: tiene que terminar con código 2. Si restaura, la demo falla.

### El pipeline

| Workflow | Cuándo | Qué hace |
|---|---|---|
| [`respaldo.yml`](.github/workflows/respaldo.yml) | Push a `main` y PR (salvo cambios sólo en `site/` o en `.md`), todos los domingos 06:41 UTC y a mano | ShellCheck de los scripts → `bash scripts/demo.sh` → la misma demo otra vez, para comprobar que se puede repetir sin limpiar a mano → sube la salida de las dos como artefacto `demo-log`, sin fechas ni horas (el nombre del respaldo queda como `tienda-<timestamp>`) → logs de los contenedores si falló. En el cron, el job `keepalive` vuelve a habilitar el workflow → `docker compose down -v` siempre |
| [`pages.yml`](.github/workflows/pages.yml) | Cuando termina bien `respaldo.yml` en `main` (push, cron o a mano; nunca un PR), push a `main` que toque `site/` o el workflow (si el push también toca código, no publica: espera a que `respaldo.yml` termine con ese commit), y a mano | Baja el artefacto `demo-log` de esa corrida (o de la última exitosa en `main`) como `site/last-run.txt` (si el artefacto ya expiró, reusa el `last-run.txt` publicado), falla si el log tiene fechas u horas y publica la página: la evidencia es la misma corrida del badge |

## Inicio rápido

Requisitos: Docker con Compose v2, Bash y `openssl` (en Windows sirve Git Bash con Docker Desktop). No hace falta cuenta en ninguna nube.

```bash
git clone https://github.com/reyalejandro/postgres-backup-restore.git && cd postgres-backup-restore && bash scripts/demo.sh
```

Termina con `Demo complete: encrypted backup, identical restore, and corrupted backups refused.` (los mensajes de los scripts están en inglés porque su salida se publica en la página). Se puede volver a correr las veces que quieras: `demo.sh` arranca con `docker compose down -v`, así que cada corrida empieza con bases y S3 vacíos (la clave age de `./claves/` se reutiliza). Para apagar y borrar los contenedores y volúmenes al terminar:

```bash
PG_CLAVE=x S3_ACCESS_KEY=x S3_SECRET_KEY=x AGE_PUBLICA=x docker compose down -v
```

(Las variables son sólo para que Compose pueda leer el archivo: las exige con `${VAR:?}`.)

### Usarlo contra una base y un S3 reales

Los scripts no dependen del emulador. El host de la base va como argumento (`respaldar.sh <host>`, `restaurar.sh <host> <clave privada>`, `comparar.sh <origen> <destino>`) y todo lo demás sale de variables de entorno (`PGUSER`, `PGPASSWORD`, `PGDATABASE`, `S3_ENDPOINT`, `S3_BUCKET`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AGE_PUBLICA`). En el servidor de producción va **sólo** la clave pública y `respaldar.sh`; la clave privada se guarda fuera (gestor de secretos o copia offline) y se usa únicamente para restaurar. El bucket se configura una vez con `preparar-bucket.sh` y una credencial de administración (el almacenamiento tiene que aceptar versionado y reglas de ciclo de vida de la API de S3). La credencial del servidor sólo necesita esta política:

```json
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"s3:PutObject","Resource":"arn:aws:s3:::<bucket>/*"}]}
```

La de restauración necesita `s3:ListBucket` y `s3:GetObject`.

## Estructura

Para reconstruir el proyecto desde una carpeta vacía (requisitos, orden de los archivos, comandos, salida esperada, CI y página), ver [`docs/paso-a-paso.md`](docs/paso-a-paso.md).

```
scripts/
  demo.sh             punta a punta con un comando (es lo que corre el CI)
  preparar-bucket.sh  una vez, con credencial de administración: bucket, versionado y retención
  respaldar.sh        pg_dump → age → S3 con SHA-256 (sólo necesita s3:PutObject)
  restaurar.sh        S3 → verificación SHA-256 → age -d → pg_restore en una transacción
  comparar.sh         columnas, filas, md5 por tabla y secuencias, origen contra destino
datos/semilla.sql      esquema y datos sintéticos de una tienda
Dockerfile             cliente PostgreSQL 18 + age + AWS CLI, corre como usuario postgres
docker-compose.yml     origen, destino, Moto y el contenedor de respaldo
site/index.html        página del proyecto (GitHub Pages, en inglés)
docs/paso-a-paso.md    cómo se arma el proyecto de 0 a 100
.github/workflows/     respaldo.yml (prueba, deja el log como artefacto) y pages.yml (publica la página con ese log)
```

## Herramientas y metodologías

### Herramientas

| Herramienta | Qué es | Qué hace en este proyecto | Para qué sirve |
|---|---|---|---|
| Debian 12 «bookworm» y `apt-get` | Distribución Linux y su gestor de paquetes | Base de la imagen `postgres:18.7-bookworm`; el `Dockerfile` instala `age`, `awscli` y `ca-certificates` con `apt-get` y borra la caché | Partir de una imagen conocida y agregar sólo lo necesario |
| `ca-certificates` | Paquete con los certificados raíz de confianza | Se instala en la imagen de respaldo | Que la AWS CLI pueda validar TLS contra un S3 real por HTTPS (Moto en la demo va por HTTP) |
| PostgreSQL 18 (`postgres:18.7-bookworm`) | Base de datos relacional de código abierto | Dos contenedores: el origen con la tienda de ejemplo y el destino vacío donde se restaura | Guardar datos transaccionales (pedidos, stock) con garantías ACID |
| `pg_dump` | Herramienta oficial de PostgreSQL para exportar una base | Saca el respaldo lógico en formato custom (comprimido, restaurable por partes) | Respaldos portables entre servidores y versiones |
| `pg_restore` | Contraparte de `pg_dump` para el formato custom | Carga el respaldo descifrado en la base vacía con `--exit-on-error` | Restaurar una base completa o tablas sueltas |
| `psql` | Cliente de línea de comandos de PostgreSQL | Ejecuta la consulta de `comparar.sh` en las dos bases | Consultas y scripts contra la base |
| `pg_isready` | Utilidad que indica si PostgreSQL acepta conexiones | Healthcheck de los contenedores, para que la demo espere a que estén listos | Ordenar el arranque de servicios dependientes |
| age (y `age-keygen`) | Herramienta de cifrado de archivos simple y moderna, de Filippo Valsorda | Cifra el dump con la clave pública y lo descifra con la privada; genera el par de claves | Cifrado asimétrico sin la complejidad de GPG: quien respalda no puede leer |
| AWS CLI | Cliente oficial de línea de comandos de la API de AWS | Crea el bucket, activa versionado y ciclo de vida, sube y baja objetos, lee la metadata | Hablar con S3 o cualquier almacenamiento compatible cambiando `--endpoint-url` |
| JMESPath (`--query` de la AWS CLI) | Lenguaje de consultas sobre JSON | `sort_by(Contents,&LastModified)[-1].Key` elige el respaldo más nuevo y `Metadata.sha256` lee el hash guardado | Filtrar respuestas de la API sin instalar `jq` |
| Amazon S3 (API) | Estándar de facto para almacenamiento de objetos | Destino de los respaldos, con versionado, retención de 30 días (y 30 más para versiones viejas) y SHA-256 como metadata | Guardar archivos fuera del servidor, duraderos y baratos |
| Moto (`motoserver/moto:5.2.6`) | Emulador de código abierto de servicios de AWS | Hace de S3 local en Compose y en el CI | Probar código que usa AWS sin cuenta, sin costo y sin credenciales reales |
| `sha256sum` | Utilidad de GNU coreutils que calcula hashes SHA-256 | Huella del archivo cifrado al subir y al bajar | Detectar archivos corruptos o reemplazados sin actualizar la metadata (no autentica: ver «Qué mejoraría») |
| `md5`, `information_schema` y `pg_sequences` (PostgreSQL) | Función hash de SQL y vistas del catálogo con tablas, columnas y secuencias | Huella del contenido de cada tabla, lista de tablas y columnas, y valor de cada secuencia en `comparar.sh` | Comparar dos bases sin transferir los datos |
| `grep`, `cut`, `stat`, `date`, `tee`, `diff` | Utilidades estándar de Unix (GNU grep y coreutils) | `grep -o` saca la clave pública del archivo de `age-keygen`; `cut` separa el hash; `stat -c %s` mide el respaldo; `date -u` arma el nombre con fecha; `tee` guarda la salida de la demo en `last-run.txt` en `respaldo.yml`; `diff` muestra qué difiere si la comparación falla | Componer pasos chicos sin dependencias extra |
| `openssl rand` | Generador de números aleatorios de OpenSSL | Crea una contraseña de PostgreSQL distinta en cada corrida | Evitar contraseñas fijas en el repo |
| Docker | Plataforma de contenedores | Construye la imagen de la herramienta de respaldo y corre todo aislado | Que el entorno sea idéntico en mi PC, en la tuya y en el CI |
| Docker Compose | Orquestador de varios contenedores definido en YAML | Declara origen, destino, S3 y respaldo con healthchecks, dependencias y variables obligatorias | Levantar un entorno completo con un comando |
| Bash | Intérprete de comandos de Unix | Lenguaje de los cuatro scripts, con `set -euo pipefail` | Automatizar tareas de operación |
| ShellCheck | Analizador estático de scripts de shell | Corre en el CI antes de la demo; si encuentra problemas, corta el pipeline | Atrapar errores de comillas, variables y lógica antes de producción |
| Git | Control de versiones distribuido | Historial del proyecto; `.gitattributes` fuerza finales de línea LF y `.gitignore` excluye `claves/` y `.env` | Trazabilidad de cada cambio y que los scripts corran igual desde Windows |
| GitHub Actions (y artefactos) | Servicio de CI/CD de GitHub | Corre ShellCheck y la demo en cada push a `main` o PR que toque código, y semanalmente; guarda su salida como artefacto y la publica en la página | Probar automáticamente cada cambio y programar simulacros |
| Runner `ubuntu-24.04` | Máquina virtual Linux de GitHub, con versión fija | Ejecuta los dos workflows; ya trae Docker, Compose y ShellCheck | Un entorno de CI limpio en cada corrida, sin servidores propios |
| GitHub Pages | Hosting estático de GitHub | Publica `site/index.html` con la salida real de la última corrida exitosa de `respaldo.yml` en `main` | Documentación y demo pública sin servidor propio |
| Mermaid | Lenguaje de diagramas en texto que GitHub dibuja | Diagrama del flujo en este README | Diagramas versionados junto al código |
| HTML, CSS y JavaScript | Tecnologías estándar de la web | Página en un solo archivo, sin frameworks ni CDNs, con SVG animado | Mostrar el proyecto funcionando a quien no lo clona |

### Metodologías y prácticas

| Metodología o práctica | Cómo se aplica en este repo |
|---|---|
| Pruebas de recuperación ante desastres (DR drills) | El workflow restaura el respaldo en cada push a `main` que toque código y además todos los domingos con `schedule`, aunque nadie toque el código (el job `keepalive` evita que GitHub pause el `schedule` tras 60 días sin actividad en el repo) |
| Respaldo verificado (restore testing) | Un respaldo sólo cuenta como bueno si la restauración es idéntica al origen: columnas, filas y `md5` de cada tabla, y secuencias |
| Prueba negativa | La demo altera un respaldo a propósito y exige que la restauración lo rechace con código 2, y exige que la comparación falle si en el destino cambia una fila o una secuencia |
| Cifrado de extremo a extremo y mínimo privilegio | `respaldar.sh` sólo usa la clave pública y una credencial con `s3:PutObject`; la configuración del bucket va aparte (`preparar-bucket.sh`, otra credencial); la privada sólo la pide `restaurar.sh`. En la demo el mismo contenedor hace las dos cosas y monta `./claves` en modo lectura; en producción la privada no va al servidor. El contenedor corre como usuario `postgres`, no root. El workflow tiene `permissions: contents: read` y `persist-credentials: false`; sólo el job de publicación de la página recibe `pages: write` e `id-token: write`, y el que baja el artefacto, `actions: read`; la página nunca publica artefactos de un PR |
| DevSecOps / shift-left | ShellCheck en el CI antes de ejecutar nada; secretos fuera del repo (`.gitignore`, contraseña aleatoria por corrida) |
| Seguridad de la cadena de suministro | Acciones de GitHub fijadas por SHA de commit e imágenes de contenedor fijadas por digest (`@sha256:…`), no por tag |
| Infraestructura como código | Todo el entorno (bases, S3, herramienta) está declarado en `docker-compose.yml` y el `Dockerfile` |
| Configuración por entorno (12-factor) | Bucket, endpoint, credenciales y clave pública salen de variables de entorno; el host de la base es un argumento del script. Compose falla con un mensaje claro si falta alguna variable (`${VAR:?}`) |
| Fail fast | `set -euo pipefail`, validación de argumentos con `${1:?}`, tamaño mínimo del respaldo y `pg_restore --exit-on-error` |
| Política de retención | Versionado del bucket; los respaldos expiran a los 30 días y sus versiones viejas 30 días después, y se limpian los *delete markers* huérfanos |
| Entornos efímeros y reproducibles | `demo.sh` empieza con `docker compose down -v`, así que cada corrida (local o en el CI) crea bases, volúmenes y S3 desde cero y se puede repetir; el CI además lo borra al terminar (`if: always()`) |
| Documentación viva | La página publica la salida real de la misma corrida del CI que muestra el badge, no una captura armada a mano |

## Qué salió mal y cómo lo resolví

- **El primer push falló en ShellCheck** ([corrida](https://github.com/reyalejandro/postgres-backup-restore/actions/runs/46744509083)): SC2155 (`export VAR=$(...)` oculta el código de salida del comando), SC2015 (`A && B || C` no es un if/else: C puede correr aunque A sea verdadero) y SC2016 (comillas simples en un `bash -c`). Separé el `export` de la asignación, reemplacé el `&& ||` por un `if` explícito y documenté con `# shellcheck disable=SC2016` que esas variables se expanden adentro del contenedor a propósito.
- **El paso de apagado también falló** con `required variable PG_CLAVE is missing a value`: Compose exige las variables obligatorias hasta para `down`. Le pasé valores de relleno sólo a los pasos de logs y apagado.
- **La demo no se podía repetir en una PC.** En el CI siempre funcionaba porque el runner es nuevo, pero localmente una segunda corrida fallaba: la contraseña aleatoria cambia, Compose recrea las bases pero conserva su volumen anónimo (con la contraseña vieja) y además el destino ya tenía las tablas, así que `pg_restore --exit-on-error` cortaba con «already exists». Lo encontró una revisión leyendo el código; ahora `demo.sh` arranca con `docker compose down -v` y el CI la corre dos veces seguidas para que no vuelva a pasar.
- **En Windows con Git Bash la demo moría en el paso de restauración.** Git Bash convierte los argumentos que parecen rutas Unix al llamar a un programa de Windows: `/claves/respaldo.agekey` le llegaba a `docker.exe` como `C:/Program Files/Git/claves/respaldo.agekey`. `demo.sh` ahora exporta `MSYS_NO_PATHCONV=1` (en Linux y macOS no tiene efecto).
- **Probar que un respaldo alterado se rechaza no es trivial**: si se cambia el archivo y también la metadata, el SHA-256 coincide. La prueba conserva el hash original a propósito para simular un archivo corrompido o reemplazado en el almacenamiento.

## Qué mejoraría

- **Integridad autenticada.** Hoy el SHA-256 vive en la metadata del objeto y el cifrado es con clave pública: quien pueda escribir en el bucket puede subir un respaldo propio con su hash. Firmaría los respaldos (por ejemplo con `minisign` y una clave que sólo tenga el servidor) o guardaría los hashes fuera del bucket, y usaría S3 Object Lock (modo WORM) para que no se puedan reescribir ni borrar.
- **Recuperación a un punto en el tiempo.** `pg_dump` da un respaldo por corrida (RPO igual al intervalo). Para perder minutos y no horas agregaría archivado de WAL con pgBackRest o WAL-G.
- **Elegir qué respaldo restaurar.** `restaurar.sh` toma siempre el último; le sumaría un argumento opcional con la clave del objeto.
- **Métricas y alertas.** Publicar tamaño, duración y fecha del último respaldo correcto y alertar si pasan más de 24 horas sin uno.
