-- 163 · Stock en los DOS sentidos entre Percha y Tienda Nube (06/12/2026, Diego: «debería sincronizar el stock de ambos lados,
-- siempre se corrige, de un lado o de otro»). Antes Percha pisaba siempre el stock de la web; si lo corregían a mano en Tienda
-- Nube, volvía al de Percha (PIJAMA «VICHY», 04-05/12, cada hora).
-- canal_items.stock_acordado = el último número en el que la web y Percha coincidieron. tn-push, con lo que la web tiene AHORA:
--   · cambió solo Percha → lo manda a la web · cambió solo la web → Percha lo toma (ajuste «Corregido en Tienda Nube»)
--   · cambiaron las dos → aviso «stock distinto» (no se pisa ninguno) · hay un pedido de la web en camino → espera
-- Arranca con lo que hoy coincide (al aplicar: 0 diferencias entre la web y Percha).
alter table canal_items add column if not exists stock_acordado numeric;
update canal_items set stock_acordado = stock where stock is not null and stock_acordado is null;
