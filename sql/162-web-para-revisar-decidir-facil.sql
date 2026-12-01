-- 162 · «Web para revisar» fácil de decidir + «Sincronizar ahora» (01/12/2026, Diego: «en la pantalla de a revisar deberías
-- permitirme corregir más fácil, decidir más fácil qué está bien y qué no; que salga una pantalla con la duda a decidir, de fácil
-- aplicación, y si hay que hacer un cambio más detallado que abra la ficha o me diga corregirlo en Tienda Nube» + «que haga una
-- animación de sincronización con Tienda Nube exitosa si sale bien y error si sale mal»).
--  · web_alerta_detalle(id): todo lo necesario para mostrar la duda (la opción de la web, los talle·color de Percha, precios…).
--  · web_alerta_decidir(id, acción, datos): aplica la decisión de un toque y cierra la alerta. Acciones:
--      ignorar · ya_corregido · vale_web · vale_percha · conectar {variante_id} · crear_variante · crear_prenda
--      aceptar_precios_web (cada talle·color con el precio de la web) · sacar_oferta_percha · oferta_solo_local
--      es_lo_mismo (todas las «nombre escrito distinto» del mismo par)
--  · «Ofertas · solo local» (canales = local): la oferta que Diego quiere solo para la caja.
--  · web_sincronizar_ahora() + web_sincronizar_paso(id): la misma lectura del cron, a pedido, para la animación.
--  · web_estado_sync(): cómo salió la última sincronización.

create or replace function web_alerta_detalle(p_id bigint) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare a web_alertas%rowtype; pid uuid; r jsonb; cx uuid := '6ecb8eee-1108-463b-a6e4-8161815c730c'; base text;
begin
  select * into a from web_alertas where id = p_id;
  if a.id is null or not es_admin(a.empresa_id) then raise exception 'Alerta inexistente'; end if;
  -- las alertas por talle·color de Percha (oferta mal cargada, stock…) no guardan la opción de la web: se toma la conectada
  a.opcion_ext := coalesce(a.opcion_ext, (select variante_ext from canal_items where conexion_id = cx and variante_id = a.variante_id order by publicado desc limit 1));
  pid := coalesce(a.producto_id, (select producto_id from variantes where id = a.variante_id));
  if pid is null and a.opcion_ext is not null then
    pid := (select pr.id from maestro_opciones o join productos pr on pr.empresa_id = a.empresa_id and pr.codigo = btrim(o.sku) and not pr.es_generico where o.opcion_ext = a.opcion_ext limit 1);
  end if;
  -- el panel de Tienda Nube: el dominio de la tienda + /admin
  base := (select regexp_replace(url, '^(https?://[^/]+).*$', '\1') from canal_items where conexion_id = cx and url is not null limit 1);
  select jsonb_build_object(
    'alerta', to_jsonb(a),
    'tn_admin', base || '/admin/products/',
    'producto', (select jsonb_build_object('id', p.id, 'codigo', p.codigo, 'nombre', p.nombre, 'precio', p.precio) from productos p where p.id = pid),
    -- la opción de la web de la alerta (exacta)
    'opcion', (select jsonb_build_object('ext', o.opcion_ext, 'pub', o.publicacion_ext, 'pub_nombre', mp.nombre, 'valores', o.valores, 'talle', o.talle, 'color', o.color,
                 'precio', o.precio, 'oferta', o.oferta, 'stock', o.stock, 'visible', mp.visible and o.visible, 'sku', o.sku)
               from maestro_opciones o join maestro_publicaciones mp using (publicacion_ext) where o.opcion_ext = a.opcion_ext),
    -- las opciones de la web de esa prenda (las conectadas a sus talle·color, y las de su publicación)
    'web', (select coalesce(jsonb_agg(jsonb_build_object('ext', o.opcion_ext, 'pub', o.publicacion_ext, 'pub_nombre', mp.nombre, 'valores', o.valores, 'precio', o.precio, 'oferta', o.oferta,
                 'stock', o.stock, 'visible', mp.visible and o.visible, 'variante_id', ci.variante_id) order by mp.nombre, o.posicion), '[]')
            from maestro_opciones o join maestro_publicaciones mp using (publicacion_ext) left join canal_items ci on ci.conexion_id = cx and ci.variante_ext = o.opcion_ext
            where o.en_web and (ci.variante_id in (select id from variantes where producto_id = pid) or o.publicacion_ext = a.publicacion_ext
                                or o.publicacion_ext = (select publicacion_ext from maestro_opciones where opcion_ext = a.opcion_ext))),
    -- los talle·color de Percha de esa prenda
    'percha', (select coalesce(jsonb_agg(jsonb_build_object('id', v.id, 'talle', t.nombre, 'color', c.nombre, 'activa', v.activa,
                 'stock', (select coalesce(sum(cantidad), 0) from stock where variante_id = v.id), 'precio', coalesce(v.precio, p.precio),
                 'conectada', exists (select 1 from canal_items x where x.variante_id = v.id and x.conexion_id = cx)) order by c.nombre, t.orden), '[]')
               from variantes v join productos p on p.id = v.producto_id left join atributos t on t.id = v.talle_id left join atributos c on c.id = v.color_id where v.producto_id = pid),
    'ofertas', (select coalesce(jsonb_agg(jsonb_build_object('promo', pr.nombre, 'precio', rp.precio, 'variante_id', rp.variante_id)), '[]')
                from rebaja_precios rp join promociones pr on pr.id = rp.promocion_id where rp.producto_id = pid and pr.nombre like 'Ofertas ·%'),
    'pedido', (select jsonb_build_object('numero', cp.numero_ext, 'fecha', cp.fecha, 'lineas', cp.datos->'products', 'venta', (select numero from ventas where id = cp.venta_id))
               from canal_pedidos cp where cp.conexion_id = cx and a.tipo = 'pedido_sin_descontar' and cp.numero_ext = a.clave),
    'mismo_par', case when a.tipo = 'nombre_distinto' then (select count(*) from web_alertas w where w.empresa_id = a.empresa_id and w.tipo = 'nombre_distinto' and w.estado = 'abierta' and w.datos->>'par' = a.datos->>'par') end
  ) into r;
  return r;
end $$;
grant execute on function web_alerta_detalle(bigint) to authenticated;

create or replace function web_alerta_decidir(p_id bigint, p_accion text, p_datos jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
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
    res := canal_crear_producto(cx, a.publicacion_ext);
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
end $$;
grant execute on function web_alerta_decidir(bigint, text, jsonb) to authenticated;

-- ===================== «Sincronizar ahora» (la misma lectura del cron, a pedido) =====================
create or replace function web_sincronizar_ahora() returns jsonb
language plpgsql security definer set search_path = public as $$
declare e uuid := '82c05bbf-e63e-4d25-a762-6f1ee6d27f43'; cx uuid := '6ecb8eee-1108-463b-a6e4-8161815c730c'; l maestro_lecturas%rowtype; nid bigint;
begin
  if not es_admin(e) then raise exception 'Solo administración'; end if;
  select * into l from maestro_lecturas where empresa_id = e order by id desc limit 1;
  if l.id is not null and l.estado = 'leyendo' and l.inicio > now() - interval '20 minutes' then return jsonb_build_object('lectura', l.id, 'ya_estaba', true); end if;
  if l.id is not null and l.estado = 'leyendo' then update maestro_lecturas set estado = 'error', error = 'quedó colgada', fin = now() where id = l.id; end if;
  insert into maestro_lecturas (empresa_id, conexion_id) values (e, cx) returning id into nid;
  perform maestro_pedir_pagina(nid);
  return jsonb_build_object('lectura', nid);
end $$;
grant execute on function web_sincronizar_ahora() to authenticated;

create or replace function web_sincronizar_paso(p_lectura bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare e uuid := '82c05bbf-e63e-4d25-a762-6f1ee6d27f43'; cx uuid := '6ecb8eee-1108-463b-a6e4-8161815c730c'; l maestro_lecturas%rowtype; r jsonb; ap jsonb;
begin
  if not es_admin(e) then raise exception 'Solo administración'; end if;
  select * into l from maestro_lecturas where id = p_lectura and empresa_id = e;
  if l.id is null then raise exception 'Lectura inexistente'; end if;
  if l.estado = 'listo' then
    return jsonb_build_object('estado', 'listo', 'publicaciones', l.publicaciones, 'opciones', l.opciones,
      'aplicado', (select resumen->'aplicado' from fn_corridas where funcion = 'tn-a-percha' and inicio = l.inicio order by fin desc limit 1));
  end if;
  if l.estado = 'error' then return jsonb_build_object('estado', 'error', 'error', l.error); end if;
  r := maestro_paso_interno(l.id);
  if r->>'estado' = 'listo' and not coalesce((r->>'ya')::boolean, false) then
    ap := tn_a_percha(true) - 'hechos' - 'alertas';
    r := r || jsonb_build_object('aplicado', ap);
    insert into fn_corridas (funcion, conexion_id, inicio, ok, errores, resumen) values ('tn-a-percha', cx, l.inicio, true, 0, r || jsonb_build_object('a_pedido', true));
  elsif r->>'estado' = 'error' and not coalesce((r->>'ya')::boolean, false) then
    insert into fn_corridas (funcion, conexion_id, inicio, ok, errores, resumen) values ('tn-a-percha', cx, l.inicio, false, 1, r || jsonb_build_object('a_pedido', true));
  end if;
  return r;
end $$;
grant execute on function web_sincronizar_paso(bigint) to authenticated;

create or replace function web_estado_sync() returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not es_admin('82c05bbf-e63e-4d25-a762-6f1ee6d27f43') then null else jsonb_build_object(
    'lectura', (select jsonb_build_object('id', id, 'estado', estado, 'inicio', inicio, 'fin', fin, 'error', error, 'pagina', pagina) from maestro_lecturas where empresa_id = '82c05bbf-e63e-4d25-a762-6f1ee6d27f43' order by id desc limit 1),
    'ultima_ok', (select max(fin) from fn_corridas where funcion = 'tn-a-percha' and ok),
    'ultimo_error', (select jsonb_build_object('fin', fin, 'resumen', resumen) from fn_corridas where funcion = 'tn-a-percha' and not ok order by fin desc limit 1),
    'stock', (select jsonb_build_object('fin', max(fin), 'ok', bool_and(ok)) from (select fin, ok from fn_corridas where funcion = 'tn-push' order by fin desc limit 5) z)) end
$$;
grant execute on function web_estado_sync() to authenticated;
