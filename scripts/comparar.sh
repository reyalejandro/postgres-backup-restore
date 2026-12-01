#!/usr/bin/env bash
# Compara origen y destino tabla por tabla: cantidad de filas y una huella del contenido.
# Un respaldo sólo cuenta como bueno si lo restaurado es idéntico.
set -euo pipefail
origen=${1:?}; destino=${2:?}
consulta="SELECT string_agg(t || ':' || n || ':' || h, ' ' ORDER BY t) FROM (
  SELECT 'productos' t, count(*) n, md5(string_agg(p::text, ',' ORDER BY id)) h FROM productos p UNION ALL
  SELECT 'pedidos', count(*), md5(string_agg(p::text, ',' ORDER BY id)) FROM pedidos p UNION ALL
  SELECT 'pedido_items', count(*), md5(string_agg(i::text, ',' ORDER BY pedido_id, producto_id)) FROM pedido_items i
) x"
a=$(psql -h "$origen" -tAc "$consulta"); b=$(psql -h "$destino" -tAc "$consulta")
echo "origen:  $a"; echo "destino: $b"
if [ "$a" = "$b" ]; then
  echo "Restauración idéntica al origen."
else
  echo "La restauración NO coincide con el origen" >&2
  exit 1
fi
