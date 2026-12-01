-- 161 · Pedidos VIEJOS de Tienda Nube cargados como ventas nuevas (01/12/2026, Diego: «los 4 que hay en stock para revisar no
-- existen, no se hicieron esas ventas, los Jade y otras cosas… creo que son inventadas»).
-- Causa: tn-pedidos lee los pedidos «actualizados» desde la última vuelta. Cuando en Tienda Nube se toca un pedido viejo (se marca
-- entregado, se archiva…), aparece como actualizado y, como Percha no lo tenía, lo cargaba como venta nueva:
--   · pedido #2091 (28/01/2026) → venta #120 del 24/11/2026: CONJUNTO «JADE» Habano 85 y Crema 85
--   · pedido #1642 (24/11/2024) → venta #122 del 25/11/2026: LESS «CHRISTMAS ROSÉ», LESS «TINI» y 3 LESS «LEILA» (sin cruzar)
-- Esas ventas no existieron ahora y restaron stock. Se ANULAN por el camino normal (caja_anular_venta devuelve cada movimiento),
-- se cierran sus avisos de «stock para revisar» y el pedido queda marcado como anterior a Percha (no vuelve a cargarse).
-- Desde ahora tn-pedidos no carga pedidos creados antes de app_config.tn_pedidos_desde (arranque de Percha: 22/10/2026).
insert into app_config (clave, valor) values ('tn_pedidos_desde', '2026-10-22T00:00:00-03:00')
on conflict (clave) do update set valor = excluded.valor;

do $$
declare e uuid := '82c05bbf-e63e-4d25-a762-6f1ee6d27f43'; cx uuid := '6ecb8eee-1108-463b-a6e4-8161815c730c'; r record;
begin
  for r in select vt.id, vt.numero, cp.numero_ext, cp.fecha from canal_pedidos cp join ventas vt on vt.id = cp.venta_id
           where cp.conexion_id = cx and cp.numero_ext in ('2091', '1642') and cp.fecha < '2026-10-22' and vt.estado <> 'anulada' loop
    perform caja_anular_venta(r.id, 'Pedido viejo de la web #' || r.numero_ext || ' (del ' || to_char(r.fecha at time zone 'America/Argentina/Buenos_Aires', 'DD/MM/YYYY') || ') cargado por error el ' || to_char(now() at time zone 'America/Argentina/Buenos_Aires', 'DD/MM') || ': no es una venta nueva');
    update stock_revisar set resuelto = now(), resolucion = 'La venta #' || r.numero || ' era un pedido viejo de la web cargado por error: se anuló y el stock volvió'
      where venta_id = r.id and resuelto is null;
  end loop;
  update canal_pedidos set problema = null,
    datos = coalesce(datos, '{}'::jsonb) || jsonb_build_object('anterior_a_percha', 'Pedido anterior al arranque de Percha: no es una venta nueva (sql/161)')
  where conexion_id = cx and numero_ext in ('2091', '1642') and fecha < '2026-10-22';
end $$;
