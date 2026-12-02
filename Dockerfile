# Herramienta de respaldo: cliente de PostgreSQL 18 (pg_dump y pg_restore de la misma versión que la base),
# age para cifrar y la AWS CLI para subir a cualquier almacenamiento compatible con S3.
FROM postgres:18.7-bookworm@sha256:e742a2668255221388004f3a42b6150a2103f5054ab3a4a93ae9e4f01e551c35
RUN apt-get update \
 && apt-get install -y --no-install-recommends age awscli ca-certificates \
 && rm -rf /var/lib/apt/lists/*
COPY scripts/ /usr/local/bin/
RUN chmod +x /usr/local/bin/*.sh
USER postgres
