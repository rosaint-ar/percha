-- 169 · «Web para revisar» › Prenda nueva › Crearla en Percha usa el alta nueva (sql/166): código = último de la familia + 1 y SKU
-- por talle·color. Si la familia no se deduce del nombre, la pantalla la pide (p_datos.familia).
CREATE OR REPLACE FUNCTION public.web_alerta_decidir(p_id bigint, p_accion text, p_datos jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare a web_alertas%rowtype; e uuid; cx uuid := '6ecb8eee-1108-463b-a6e4-8161815c730c'; pid uuid; vid uuid; o record; dep uuid; t_id uuid; c_id uuid; cod text;
  ofl uuid; osl uuid; n int := 0; moda numeric; res jsonb;
begin
  select * into a from web_alertas where id = p_id;
  if a.id is null or not es_admin(a.empresa_id) then raise exception 'Alerta inexistente'; end if;
  e := a.empresa_id; dep := (select id from depositos where empresa_id = e and principal limit 1);
  pid := coalesce(a.producto_id, (select producto_id from variantes where id = a.variante_id));
  a.opcion_ext := coalesce(a.opcion_ext, (select variante_ext from canal_items where conexion_id = cx and variante_id = a.variante_id order by publicado desc limit 1));
  select mo.*, mp.nombre pub_nombre, (mp.visible and mo.visible) a_la_venta into o
    from maestro_opciones mo join maestro_publicaciones mp using (publicacion_ext) where mo.opcion_ext = a.opcion_ext;

  if p_accion = 'ignorar' then
    update web_alertas set estado = 'descartada', cerrada = now(), cerrada_por = auth.uid() where id = a.id;
  elsif p_accion = 'ya_corregido' then
    update web_alertas set estado = 'resuelta', cerrada = now(), cerrada_por = auth.uid() where id = a.id;
  elsif p_accion = 'es_lo_mismo' then   -- todas las del mismo par «web = Percha»
    update web_alertas set estado = 'descartada', cerrada = now(), cerrada_por = auth.uid()
    where empresa_id = e and tipo = 'nombre_distinto' and estado = 'abierta' and datos->>'par' = a.datos->>'par';
    get diagnostics n = row_count;
  elsif p_accion in ('vale_web', 'vale_percha') then
    perform canal_decidir_stock(a.variante_id, case when p_accion = 'vale_web' then 'web' else 'percha' end);
    update web_alertas set estado = 'resuelta', cerrada = now(), cerrada_por = auth.uid() where id = a.id;
  elsif p_accion = 'conectar' then   -- esta opción de la web es este talle·color de Percha
    vid := (p_datos->>'variante_id')::uuid;
    if vid is null or not exists (select 1 from variantes where id = vid and empresa_id = e) then raise exception 'Elegí un talle·color de Percha'; end if;
    if o.opcion_ext is null then raise exception 'La opción ya no está en la web'; end if;
    if exists (select 1 from canal_items where conexion_id = cx and variante_id = vid and variante_ext <> o.opcion_ext) and not coalesce((p_datos->>'aunque_tenga_otra')::boolean, false) then
      raise exception 'Ese talle·color de Percha ya está conectado a otra opción de la web';
    end if;
    insert into canal_items (empresa_id, conexion_id, producto_ext, variante_ext, nombre, valores, sku, talle_canal, color_canal, precio, precio_promo, stock, publicado, variante_id, cruce, actualizado)
    values (e, cx, o.publicacion_ext, o.opcion_ext, o.pub_nombre, array_to_string(o.valores, ' / '), o.sku, o.talle, o.color, o.precio, o.oferta, o.stock, o.a_la_venta, vid, 'manual', now())
    on conflict (conexion_id, variante_ext) do update set variante_id = excluded.variante_id, cruce = 'manual', actualizado = now();
    if o.a_la_venta then update variantes set activa = true where id = vid and not activa; end if;
    update web_alertas set estado = 'resuelta', cerrada = now(), cerrada_por = auth.uid() where id = a.id;
    -- las informativas de esa misma opción también quedan resueltas
    update web_alertas set estado = 'resuelta', cerrada = now() where empresa_id = e and opcion_ext = o.opcion_ext and estado = 'abierta';
  elsif p_accion = 'crear_variante' then   -- crear en Percha el talle·color de esta opción (stock inicial = el de la web)
    pid := coalesce((p_datos->>'producto_id')::uuid, pid);
    if pid is null then raise exception 'No sé a qué prenda de Percha va: abrí la ficha'; end if;
    if o.opcion_ext is null then raise exception 'La opción ya no está en la web'; end if;
    select v.talle_id into t_id from variantes v join atributos t on t.id = v.talle_id where v.producto_id = pid and o.talle is not null and talle_equivale(t.nombre, o.talle) limit 1;
    select v.color_id into c_id from variantes v join atributos c on c.id = v.color_id where v.producto_id = pid and o.color is not null and color_equivale(c.nombre, o.color) limit 1;
    if t_id is null and o.talle is not null then t_id := atributo_desde_canal(e, 'talle', o.talle); end if;
    if c_id is null and o.color is not null then c_id := atributo_desde_canal(e, 'color', o.color); end if;
    select id into vid from variantes where producto_id = pid and talle_id is not distinct from t_id and color_id is not distinct from c_id and estampa_id is null;
    if vid is null then
      cod := (select codigo from productos where id = pid) || coalesce('-' || (select codigo from atributos where id = t_id), '') || coalesce('-' || (select codigo from atributos where id = c_id), '');
      insert into variantes (empresa_id, producto_id, talle_id, color_id, sku) values (e, pid, t_id, c_id, cod) returning id into vid;
      update productos set tiene_variantes = true where id = pid and not tiene_variantes and (t_id is not null or c_id is not null);
      if coalesce(o.stock, 0) > 0 and not o.sin_limite then
        insert into stock_movimientos (empresa_id, variante_id, deposito_id, cantidad, tipo, motivo, nota) values (e, vid, dep, o.stock, 'ajuste', 'Alta desde la web', 'Talle·color nuevo en Tienda Nube: toma el stock de la web');
      end if;
    else update variantes set activa = true where id = vid and not activa; end if;
    insert into canal_items (empresa_id, conexion_id, producto_ext, variante_ext, nombre, valores, sku, talle_canal, color_canal, precio, precio_promo, stock, publicado, variante_id, cruce, actualizado)
    values (e, cx, o.publicacion_ext, o.opcion_ext, o.pub_nombre, array_to_string(o.valores, ' / '), o.sku, o.talle, o.color, o.precio, o.oferta, o.stock, o.a_la_venta, vid, 'manual', now())
    on conflict (conexion_id, variante_ext) do update set variante_id = excluded.variante_id, cruce = 'manual', actualizado = now();
    update web_alertas set estado = 'resuelta', cerrada = now(), cerrada_por = auth.uid() where id = a.id;
  elsif p_accion = 'crear_prenda' then
    -- 166: el alta nueva (código = último de la familia + 1, SKU por talle·color); la familia, si no se deduce del nombre, la elige quien decide
    res := canal_alta_publicacion(a.publicacion_ext, p_datos->>'familia');
    if not coalesce((res->>'ok')::boolean, false) then raise exception '%', coalesce(res->>'error', 'No se pudo crear'); end if;
    update web_alertas set estado = 'resuelta', cerrada = now(), cerrada_por = auth.uid() where id = a.id;
    return jsonb_build_object('ok', true, 'creada', res);
  elsif p_accion = 'aceptar_precios_web' then   -- cada talle·color con el precio que tiene en la web (lo que está a la venta)
    if pid is null then raise exception 'Sin prenda'; end if;
    select mo.precio into moda from canal_items ci join variantes v on v.id = ci.variante_id join maestro_opciones mo on mo.opcion_ext = ci.variante_ext
      join maestro_publicaciones mp on mp.publicacion_ext = mo.publicacion_ext
      where v.producto_id = pid and mp.visible and mo.visible and mo.en_web group by mo.precio order by count(*) desc, mo.precio limit 1;
    if moda is null then raise exception 'No hay nada a la venta de esa prenda en la web'; end if;
    update productos set precio = moda where id = pid and precio is distinct from moda;
    for o in select distinct v.id vid, mo.precio from canal_items ci join variantes v on v.id = ci.variante_id join maestro_opciones mo on mo.opcion_ext = ci.variante_ext
             join maestro_publicaciones mp on mp.publicacion_ext = mo.publicacion_ext where v.producto_id = pid and mp.visible and mo.visible and mo.en_web loop
      update variantes set precio = case when o.precio = moda then null else o.precio end where id = o.vid and precio is distinct from (case when o.precio = moda then null else o.precio end);
      n := n + 1;
    end loop;
    update web_alertas set estado = 'resuelta', cerrada = now(), cerrada_por = auth.uid() where id = a.id;
  elsif p_accion = 'sacar_oferta_percha' then
    select id into ofl from promociones where empresa_id = e and nombre = 'Ofertas · local y web';
    delete from rebaja_precios where promocion_id = ofl and producto_id = pid;
    get diagnostics n = row_count;
    update web_alertas set estado = 'resuelta', cerrada = now(), cerrada_por = auth.uid() where id = a.id;
  elsif p_accion = 'oferta_solo_local' then
    select id into ofl from promociones where empresa_id = e and nombre = 'Ofertas · local y web';
    select id into osl from promociones where empresa_id = e and nombre = 'Ofertas · solo local';
    if osl is null then insert into promociones (empresa_id, nombre, tipo, alcance, canal, canales, activa) values (e, 'Ofertas · solo local', 'rebaja', 'productos', 'local', array['local'], true) returning id into osl; end if;
    insert into rebaja_precios (empresa_id, promocion_id, producto_id, variante_id, precio)
    select e, osl, producto_id, variante_id, precio from rebaja_precios where promocion_id = ofl and producto_id = pid and precio is not null
    on conflict (promocion_id, producto_id, coalesce(variante_id, '00000000-0000-0000-0000-000000000000'::uuid)) do update set precio = excluded.precio;
    get diagnostics n = row_count;
    delete from rebaja_precios where promocion_id = ofl and producto_id = pid;
    update web_alertas set estado = 'resuelta', cerrada = now(), cerrada_por = auth.uid() where id = a.id;
  else raise exception 'Acción desconocida: %', p_accion; end if;
  return jsonb_build_object('ok', true, 'n', n);
end $function$;
