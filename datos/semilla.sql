-- Datos de ejemplo de una tienda: lo justo para comprobar que la restauración trae todo.
CREATE TABLE productos (
  id serial PRIMARY KEY,
  sku text UNIQUE NOT NULL,
  nombre text NOT NULL,
  precio numeric(12,2) NOT NULL CHECK (precio >= 0),
  stock integer NOT NULL CHECK (stock >= 0)
);

CREATE TABLE pedidos (
  id serial PRIMARY KEY,
  creado timestamptz NOT NULL DEFAULT now(),
  total numeric(12,2) NOT NULL
);

CREATE TABLE pedido_items (
  pedido_id integer REFERENCES pedidos(id) ON DELETE CASCADE,
  producto_id integer REFERENCES productos(id),
  cantidad integer NOT NULL CHECK (cantidad > 0),
  PRIMARY KEY (pedido_id, producto_id)
);

INSERT INTO productos (sku, nombre, precio, stock)
SELECT 'SKU-' || g, 'Producto ' || g, round((random() * 50000)::numeric, 2), (random() * 100)::int
FROM generate_series(1, 500) g;

INSERT INTO pedidos (total)
SELECT round((random() * 100000)::numeric, 2) FROM generate_series(1, 2000);

INSERT INTO pedido_items (pedido_id, producto_id, cantidad)
SELECT p, 1 + (p % 500), 1 + (p % 3) FROM generate_series(1, 2000) p;
