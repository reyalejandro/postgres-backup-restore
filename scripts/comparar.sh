#!/usr/bin/env bash
# Compara origen y destino: columnas de cada tabla, y para cada tabla del esquema public su cantidad de filas y una
# huella del contenido, más el valor de cada secuencia. Las tablas salen de information_schema de cada base, así que
# una tabla faltante o de más también es una diferencia. Un respaldo sólo cuenta como bueno si lo restaurado es idéntico.
set -euo pipefail
origen=${1:?}; destino=${2:?}
huella() {
  psql -h "$1" -tAc "SELECT string_agg(table_name || '.' || column_name || ' ' || data_type, ', ' ORDER BY table_name, ordinal_position)
    FROM information_schema.columns WHERE table_schema = 'public'"
  for t in $(psql -h "$1" -tAc "SELECT table_name FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE' ORDER BY 1"); do
    psql -h "$1" -tAc "SELECT '${t}: ' || count(*) || ' rows, md5 ' || md5(coalesce(string_agg(x::text, ',' ORDER BY x::text), '')) FROM public.\"${t}\" x"
  done
  psql -h "$1" -tAc "SELECT 'sequences: ' || coalesce(string_agg(sequencename || '=' || coalesce(last_value::text, 'unused'), ' ' ORDER BY sequencename), 'none')
    FROM pg_sequences WHERE schemaname = 'public'"
}
a=$(huella "$origen"); b=$(huella "$destino")
echo "$a" | sed 1d # las columnas son largas: se comparan pero no se muestran
if [ "$a" = "$b" ]; then
  echo "Restore identical to source (columns, rows, content and sequences)."
else
  echo "Restore does NOT match the source:" >&2
  diff <(echo "$a") <(echo "$b") >&2 || true
  exit 1
fi
