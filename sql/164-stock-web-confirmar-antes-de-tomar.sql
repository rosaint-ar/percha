-- 164 · 15/12/2026 · Un cambio de stock en la web NO se toma en el momento: se confirma.
-- Pasó el 9/12 con el pedido #2444: Tienda Nube descuenta el stock UN SEGUNDO ANTES de crear el pedido, el aviso de
-- «producto modificado» llegó antes que el pedido y Percha lo tomó como una corrección a mano («Corregido en Tienda Nube»).
-- Después el pedido se cargó como venta y descontó otra vez: 6 prendas quedaron con una unidad de menos.
-- Ahora (tn-push): la primera vez que se ve la web distinta se anota (web_cambio_visto / web_cambio_valor) y se espera;
-- se toma recién si a los 15 minutos la web sigue igual Y ningún pedido de la web (de cualquier estado) creado desde
-- 2 h antes tiene esa opción. Mientras tanto no se manda nada a esa opción (la web queda con lo suyo, que es lo más bajo).

alter table canal_items add column if not exists web_cambio_visto timestamptz;
alter table canal_items add column if not exists web_cambio_valor numeric;
