-- 158 · Tienda Nube → Percha: primeras correcciones aprobadas por Diego (01/12/2026: «aplicá 1 y 2; el Vichy S/M es S y M,
-- están divididos en Tienda Nube; todo debe tomarse bien de Tienda Nube y matchear con Percha, sin errores»).
-- Con la lectura de la web frenada desde el 21/11, en Tienda Nube dividieron el talle S/M del PIJAMA «VICHY» en S y M y Percha
-- no se enteró: los pedidos #2437 y #2441 (Bordó M) entraron como ventas #129 y #134 SIN descontar stock («no está cruzado»).
--  1) ventas #129 y #134: la línea del Vichy pasa a M · Bordó (talle y color estaban al revés) y descuenta por el mismo camino
--     que la caja (venta_linea_mover_stock). El pedido queda sin problema.
--  2) se conectan las opciones nuevas de la web: Vichy S y M (Azul y Bordó) y los bikinis «MALIBÚ» Regulable y Culotte (M, L,
--     XL · Animal print; están ocultos en la web). Datos EXACTOS de la última lectura de la web (maestro_opciones).
--  3) las dos opciones viejas «S/M» ya no existen en la web: se quita su conexión (queda en canal_items_historial).
--  4) oferta «solo web» del Vichy ($72.000): promoción nueva «Ofertas · solo web» (canales = tiendanube: la caja no la toma).
-- Las ventas #117 y #118 (pedidos #2432 y #2433, comprados como «S/M» antes de dividir) quedan en el talle S/M de Percha.
do $$
declare e uuid := '82c05bbf-e63e-4d25-a762-6f1ee6d27f43'; cx uuid := '6ecb8eee-1108-463b-a6e4-8161815c730c';
  dep uuid; pv uuid; vm uuid; prom uuid; r record; n int;
begin
  dep := (select id from depositos where empresa_id = e and principal limit 1);
  select id into pv from productos where empresa_id = e and codigo = '500164';
  select v.id into vm from variantes v join atributos t on t.id = v.talle_id join atributos c on c.id = v.color_id where v.producto_id = pv and t.nombre = 'M' and c.nombre = 'Bordó';
  if pv is null or vm is null then raise exception 'No encontré el Vichy M · Bordó'; end if;

  -- 1) las dos ventas
  for r in select vl.id lin, vt.id vid, vt.numero num from venta_lineas vl join ventas vt on vt.id = vl.venta_id
           where vt.empresa_id = e and vt.numero in (129, 134) and vl.variante_id is null and vl.descripcion like 'PIJAMA «VICHY»%(Bordó, M)' loop
    if exists (select 1 from stock_movimientos where linea_id = r.lin) then raise exception 'La línea % ya tiene movimientos', r.lin; end if;
    update venta_lineas set variante_id = vm, producto_id = pv, talle = 'M', color = 'Bordó' where id = r.lin;
    perform venta_linea_mover_stock(e, r.vid, r.num, r.lin, dep, jsonb_build_object('cantidad', 1, 'producto_id', pv, 'variante_id', vm, 'descripcion', 'PIJAMA «VICHY» CAMISERO ALGODÓN (Bordó, M)'));
  end loop;
  get diagnostics n = row_count;
  update canal_pedidos set problema = null where conexion_id = cx and numero_ext in ('2437', '2441') and problema like '%no está cruzado%';

  -- 2) conectar (con los datos exactos de la web)
  for r in
    select o.opcion_ext, o.publicacion_ext, p.nombre, o.valores, o.sku, o.mpn, o.barcode, o.talle, o.color, o.precio, o.oferta, o.stock, p.visible, p.url, p.foto,
           (select v.id from variantes v join productos pr on pr.id = v.producto_id left join atributos t on t.id = v.talle_id left join atributos c on c.id = v.color_id
             where pr.empresa_id = e and pr.codigo = o.sku and v.activa
               and t.nombre = case when o.sku = '500164' then o.talle else split_part(o.talle, ' (', 1) end
               and c.nombre = case when o.sku = '500164' then o.color else 'Animal print' end) destino
    from maestro_opciones o join maestro_publicaciones p using (publicacion_ext)
    where o.en_web and o.opcion_ext in ('1646449612', '1646449613', '1646449864', '1646449865', '522480867', '522480869', '522480872', '522480874', '522480878', '522480881')
  loop
    if r.destino is null then raise exception 'Sin talle·color en Percha para la opción %', r.opcion_ext; end if;
    if exists (select 1 from canal_items where variante_id = r.destino and variante_ext <> r.opcion_ext) then raise exception 'El talle·color de Percha de la opción % ya está conectado a otra', r.opcion_ext; end if;
    insert into canal_items (empresa_id, conexion_id, producto_ext, variante_ext, nombre, valores, sku, mpn, barcode, talle_canal, color_canal, precio, precio_promo, stock, publicado, url, imagen, variante_id, cruce, actualizado)
    values (e, cx, r.publicacion_ext, r.opcion_ext, r.nombre, array_to_string(r.valores, ' / '), r.sku, r.mpn, r.barcode, r.talle, r.color, r.precio, r.oferta, r.stock, r.visible, r.url, r.foto, r.destino, 'manual', now())
    on conflict (conexion_id, variante_ext) do update set variante_id = excluded.variante_id, cruce = 'manual', nombre = excluded.nombre, valores = excluded.valores, talle_canal = excluded.talle_canal,
      color_canal = excluded.color_canal, precio = excluded.precio, precio_promo = excluded.precio_promo, stock = excluded.stock, publicado = excluded.publicado, actualizado = now();
  end loop;

  -- 3) las opciones «S/M» que ya no existen en la web
  delete from canal_items where conexion_id = cx and variante_ext in ('1641008389', '1641854997')
    and not exists (select 1 from maestro_opciones o where o.opcion_ext = canal_items.variante_ext and o.en_web);

  -- 4) oferta solo web
  select id into prom from promociones where empresa_id = e and nombre = 'Ofertas · solo web';
  if prom is null then
    insert into promociones (empresa_id, nombre, tipo, alcance, canal, canales, activa) values (e, 'Ofertas · solo web', 'rebaja', 'productos', 'online', array['tiendanube'], true) returning id into prom;
  end if;
  insert into rebaja_precios (empresa_id, promocion_id, producto_id, variante_id, precio) values (e, prom, pv, null, 72000)
  on conflict (promocion_id, producto_id, coalesce(variante_id, '00000000-0000-0000-0000-000000000000'::uuid)) do update set precio = excluded.precio;
end $$;
