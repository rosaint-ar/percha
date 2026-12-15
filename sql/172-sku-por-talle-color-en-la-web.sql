-- 172 · SKU por talle·color en la web para TODAS las prendas (Diego 15/12: «corrijamos todos los sku… que todo funcione al 100»)
-- Antes cada opción de la web llevaba como SKU el código del modelo (100373). Ahora lleva el SKU del talle·color de Percha
-- (100373-SAL), y el MPN sigue siendo el código del modelo. Percha NO cambia sus SKU (las etiquetas impresas siguen sirviendo).
-- Lo que leía el SKU de la web para saber de qué prenda es, ahora lo lleva primero a su código de modelo:
--  · codigo_de_sku(): «100373-SAL» → «100373» (si ya es un código de modelo, queda igual)
--  · tn_a_percha: cruce de opciones nuevas, color en el nombre y la alerta «código distinto» (ya no salta si la web tiene el SKU de ese talle·color)
--  · canal_crear_variante / canal_crear_producto / web_alerta_detalle
--  · canal_sku_pendientes: además de las altas desde la web, escribe el SKU de las demás prendas según conexiones.config.sku_variantes
--    ('no' | 'todos') o la lista conexiones.config.sku_piloto (códigos de modelo). Hasta 25 por vuelta, de a una publicación por vez.
--    Fuera: genéricos, kits, envíos, las variantes -SD y los SKU que no empiezan con el código del modelo (pantuflones 910103).
begin;
create or replace function public.codigo_de_sku(e uuid, s text) returns text
language sql stable set search_path to 'public' as $$
  select case when s is null then null else coalesce(
    (select p.codigo from productos p where p.empresa_id = e and p.codigo = btrim(s) limit 1),
    (select p.codigo from variantes v join productos p on p.id = v.producto_id
      where p.empresa_id = e and v.sku = btrim(s) and not p.es_generico order by v.activa desc limit 1),
    btrim(s)) end
$$;
CREATE OR REPLACE FUNCTION public.tn_a_percha(p_aplicar boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  e uuid := '82c05bbf-e63e-4d25-a762-6f1ee6d27f43'; cx uuid := '6ecb8eee-1108-463b-a6e4-8161815c730c';
  lec maestro_lecturas%rowtype; dep uuid; p_ofl uuid; p_osw uuid; corrida timestamptz := now();
  r record; q record; p_sel uuid; v_sel uuid; n int; t_id uuid; c_id uuid; cod text; base numeric; moda numeric;
  hechos jsonb := '[]'::jsonb; alertas jsonb := '[]'::jsonb; res jsonb;
begin
  -- desde la app: solo administración; el proceso automático (cron) corre sin usuario
  if coalesce(current_setting('request.jwt.claims', true), '') not in ('', '{}') and not es_admin(e) then raise exception 'Solo administración'; end if;
  select * into lec from maestro_lecturas where empresa_id = e and estado = 'listo' order by id desc limit 1;
  if lec.id is null or lec.fin < now() - interval '3 hours' then return jsonb_build_object('ok', false, 'error', 'No hay una lectura de la web reciente'); end if;
  dep := (select id from depositos where empresa_id = e and principal limit 1);
  select id into p_ofl from promociones where empresa_id = e and nombre = 'Ofertas · local y web';
  select id into p_osw from promociones where empresa_id = e and nombre = 'Ofertas · solo web';

  -- la web de hoy, opción por opción, con lo que se sabe de Percha
  -- 172: el SKU de la web puede ser el de un talle·color de Percha (100373-SAL): para saber de qué prenda es se lo lleva a su código
  drop table if exists _sk;
  create temp table _sk on commit drop as
  select distinct on (v.sku) v.sku, p.codigo from variantes v join productos p on p.id = v.producto_id
  where p.empresa_id = e and not p.es_generico and coalesce(btrim(v.sku), '') <> '' and v.sku <> p.codigo order by v.sku, v.activa desc;
  drop table if exists _cw;
  create temp table _cw on commit drop as
  select o.opcion_ext, o.publicacion_ext, coalesce(sk.codigo, btrim(coalesce(o.sku, ''))) codm from maestro_opciones o left join _sk sk on sk.sku = btrim(o.sku) where o.en_web and o.empresa_id = e;
  drop table if exists _cn;
  create temp table _cn on commit drop as select _cw.codm, count(distinct _cw.publicacion_ext) n from _cw group by _cw.codm;
  drop table if exists _w;
  create temp table _w on commit drop as
  select o.opcion_ext, o.publicacion_ext, p.nombre pub_nombre, p.visible pub_visible, p.atributos, o.valores, btrim(coalesce(o.sku, '')) sku, coalesce(cw.codm, btrim(coalesce(o.sku, ''))) cod_web, o.precio, o.oferta, o.stock, o.sin_limite, o.visible,
    (p.visible and o.visible) a_la_venta,
    case when exists (select 1 from unnest(p.atributos) a where lower(unaccent_simple(a)) in ('talle', 'talles', 'talla', 'tamano', 'medida')) then o.talle end talle_web,
    case when exists (select 1 from unnest(p.atributos) a where lower(unaccent_simple(a)) in ('color', 'colores', 'estampa')) then o.color
         when coalesce(cn.n, 0) > 1 then btrim(substring(p.nombre from '»\s*([^«»]+)$')) end color_web,
    cardinality(p.atributos) > 0 and not exists (select 1 from unnest(p.atributos) a where lower(unaccent_simple(a)) not in ('talle', 'talles', 'talla', 'tamano', 'medida', 'color', 'colores', 'estampa')) solo_tc,
    ci.id ci_id, ci.variante_id vid, ci.stock_a_decidir
  from maestro_opciones o join maestro_publicaciones p using (publicacion_ext)
  left join canal_items ci on ci.conexion_id = cx and ci.variante_ext = o.opcion_ext
  left join _cw cw on cw.opcion_ext = o.opcion_ext left join _cn cn on cn.codm = cw.codm
  where o.en_web and p.en_web and o.empresa_id = e;
  -- la prenda de Percha que corresponde a cada publicación: la de sus opciones ya conectadas (si es una sola)
  drop table if exists _pp;
  create temp table _pp on commit drop as
  select w.publicacion_ext, min(v.producto_id::text)::uuid pid, count(distinct v.producto_id) n from _w w join variantes v on v.id = w.vid group by 1;

  -- ---------- 1) opciones sin conectar ----------
  for r in select * from _w where _w.vid is null order by _w.sku, _w.publicacion_ext loop
    -- ya conectada en esta misma corrida (alta automática de su publicación)
    if exists (select 1 from canal_items x where x.conexion_id = cx and x.variante_ext = r.opcion_ext and x.variante_id is not null) then continue; end if;
    -- la prenda: la de su publicación (sin dudas) o la del código con el mismo nombre (sin el color)
    p_sel := null;
    select pp.pid into p_sel from _pp pp where pp.publicacion_ext = r.publicacion_ext and pp.n = 1;
    -- 166: la prenda que ya se creó desde esa publicación (aunque sus opciones de antes ya no estén en la web)
    if p_sel is null then select v.producto_id into p_sel from canal_items ci join variantes v on v.id = ci.variante_id join productos pr on pr.id = v.producto_id
      where ci.conexion_id = cx and ci.producto_ext = r.publicacion_ext and pr.sku_por_variante group by v.producto_id having count(distinct v.producto_id) = 1 limit 1; end if;
    if p_sel is null then
      select pr.id into p_sel from productos pr where pr.empresa_id = e and pr.codigo = r.cod_web and not pr.es_generico and pr.tipo in ('prenda', 'varios')
        and nombre_clave(pr.nombre) = nombre_clave(case when r.color_web is not null and color_clave(btrim(substring(r.pub_nombre from '»\s*([^«»]+)$'))) = color_clave(r.color_web)
                                                         then regexp_replace(r.pub_nombre, '\s*[^«»]+$', '') else r.pub_nombre end);
    end if;
    -- 166: publicación NUEVA en la web (desde el 15/12/2026) que no existe en Percha → se crea sola (código, talle·color, SKU y stock)
    if p_sel is null and (select mp.creada_web from maestro_publicaciones mp where mp.publicacion_ext = r.publicacion_ext) >= timestamptz '2026-12-15 00:00-03' then
      if p_aplicar then
        res := canal_alta_publicacion(r.publicacion_ext);
        if coalesce((res->>'ok')::boolean, false) then
          if not coalesce((res->>'ya')::boolean, false) then hechos := hechos || jsonb_build_object('que', 'alta desde la web', 'opcion', r.pub_nombre, 'codigo', res->>'codigo', 'variantes', res->'variantes'); end if;
        else
          alertas := alertas || jsonb_build_object('tipo', 'prenda_nueva', 'clave', r.publicacion_ext, 'prioridad', 1, 'publicacion_ext', r.publicacion_ext,
            'titulo', r.pub_nombre, 'detalle', 'Prenda nueva en la web: no se pudo crear sola. ' || coalesce(res->>'error', ''), 'datos', jsonb_build_object('falta_familia', coalesce((res->>'falta_familia')::boolean, false)));
        end if;
      else
        hechos := hechos || jsonb_build_object('que', 'alta desde la web', 'opcion', r.pub_nombre, 'familia', coalesce(familia_de_nombre(e, r.pub_nombre), '(elegir)'));
      end if;
      continue;
    end if;
    if p_sel is null then
      if r.a_la_venta then
        if exists (select 1 from productos pr where pr.empresa_id = e and pr.codigo = r.cod_web and not pr.es_generico) then
          alertas := alertas || jsonb_build_object('tipo', 'opcion_sin_conectar', 'clave', r.opcion_ext, 'prioridad', 1, 'publicacion_ext', r.publicacion_ext, 'opcion_ext', r.opcion_ext,
            'titulo', r.pub_nombre || ' · ' || array_to_string(r.valores, ' / '), 'detalle', 'Está a la venta en la web con el código ' || r.sku || ', pero el nombre no coincide con la prenda de Percha de ese código: no sé si es la misma. Conectala a mano.');
        else
          alertas := alertas || jsonb_build_object('tipo', 'prenda_nueva', 'clave', r.publicacion_ext, 'prioridad', 1, 'publicacion_ext', r.publicacion_ext,
            'titulo', r.pub_nombre, 'detalle', 'Está a la venta en la web y no existe en Percha (código ' || coalesce(nullif(r.sku, ''), 'sin código') || '). Creala en Percha.');
        end if;
      end if;
      continue;
    end if;
    -- el talle·color: uno solo que coincida y esté libre (prendido primero)
    select count(*), (array_agg(v.id order by v.activa desc))[1] into n, v_sel
    from variantes v left join atributos t on t.id = v.talle_id left join atributos c on c.id = v.color_id
    where v.producto_id = p_sel and talle_equivale(coalesce(t.nombre, ''), coalesce(r.talle_web, ''))
      and (r.color_web is null or color_equivale(coalesce(c.nombre, ''), r.color_web))
      and not exists (select 1 from canal_items x where x.variante_id = v.id and x.conexion_id = cx);
    if n > 1 then select count(*), (array_agg(v.id))[1] into n, v_sel from variantes v left join atributos t on t.id = v.talle_id left join atributos c on c.id = v.color_id
      where v.producto_id = p_sel and v.activa and talle_equivale(coalesce(t.nombre, ''), coalesce(r.talle_web, '')) and (r.color_web is null or color_equivale(coalesce(c.nombre, ''), r.color_web))
        and not exists (select 1 from canal_items x where x.variante_id = v.id and x.conexion_id = cx); end if;
    if n = 1 and (r.solo_tc or cardinality(r.atributos) = 0) then
      hechos := hechos || jsonb_build_object('que', 'conectar', 'opcion', r.pub_nombre || ' · ' || array_to_string(r.valores, ' / '), 'a', (select concat_ws(' · ', pr.codigo, t.nombre, c.nombre) from variantes v join productos pr on pr.id = v.producto_id left join atributos t on t.id = v.talle_id left join atributos c on c.id = v.color_id where v.id = v_sel));
      if p_aplicar then
        insert into canal_items (empresa_id, conexion_id, producto_ext, variante_ext, nombre, valores, sku, talle_canal, color_canal, precio, precio_promo, stock, publicado, variante_id, cruce, actualizado)
        values (e, cx, r.publicacion_ext, r.opcion_ext, r.pub_nombre, array_to_string(r.valores, ' / '), r.sku, r.talle_web, r.color_web, r.precio, r.oferta, r.stock, r.pub_visible, v_sel, 'manual', now())
        on conflict (conexion_id, variante_ext) do update set variante_id = excluded.variante_id, cruce = 'manual', actualizado = now();
        if r.a_la_venta then update variantes set activa = true where id = v_sel and not activa; end if;
      end if;
    elsif n > 1 then
      alertas := alertas || jsonb_build_object('tipo', 'opcion_sin_conectar', 'clave', r.opcion_ext, 'prioridad', case when r.a_la_venta then 1 else 3 end, 'publicacion_ext', r.publicacion_ext, 'opcion_ext', r.opcion_ext, 'producto_id', p_sel,
        'titulo', r.pub_nombre || ' · ' || array_to_string(r.valores, ' / '), 'detalle', n || ' talle·color de Percha podrían ser esta opción: conectala a mano.');
    elsif n = 0 and (r.a_la_venta or (select sku_por_variante from productos where id = p_sel)) and (r.solo_tc or cardinality(r.atributos) = 0) then
      -- crear el talle·color (reusando el talle/color equivalente que la prenda ya usa; si no, el de la web exacto)
      select v.talle_id into t_id from variantes v join atributos t on t.id = v.talle_id where v.producto_id = p_sel and talle_equivale(t.nombre, r.talle_web) limit 1;
      select v.color_id into c_id from variantes v join atributos c on c.id = v.color_id where v.producto_id = p_sel and r.color_web is not null and color_equivale(c.nombre, r.color_web) limit 1;
      hechos := hechos || jsonb_build_object('que', 'crear talle·color', 'opcion', r.pub_nombre || ' · ' || array_to_string(r.valores, ' / '), 'en', (select codigo || ' ' || nombre from productos where id = p_sel), 'stock_inicial', coalesce(r.stock, 0));
      if p_aplicar then
        if t_id is null and r.talle_web is not null then t_id := atributo_desde_canal(e, 'talle', r.talle_web); end if;
        if c_id is null and r.color_web is not null then c_id := atributo_desde_canal(e, 'color', r.color_web); end if;
        select id into v_sel from variantes where producto_id = p_sel and talle_id is not distinct from t_id and color_id is not distinct from c_id and estampa_id is null;
        if v_sel is not null and exists (select 1 from canal_items x where x.variante_id = v_sel and x.conexion_id = cx) then
          alertas := alertas || jsonb_build_object('tipo', 'opcion_sin_conectar', 'clave', r.opcion_ext, 'prioridad', 1, 'publicacion_ext', r.publicacion_ext, 'opcion_ext', r.opcion_ext, 'producto_id', p_sel,
            'titulo', r.pub_nombre || ' · ' || array_to_string(r.valores, ' / '), 'detalle', 'Ese talle·color de Percha ya está conectado a otra opción de la web: revisalo a mano.');
          continue;
        end if;
        if v_sel is null then
          cod := sku_variante(p_sel, t_id, c_id);   -- 166: MODELO-COLOR-TALLE en las prendas nuevas
          insert into variantes (empresa_id, producto_id, talle_id, color_id, sku) values (e, p_sel, t_id, c_id, cod) returning id into v_sel;
          update productos set tiene_variantes = true where id = p_sel and not tiene_variantes and (t_id is not null or c_id is not null);
        else update variantes set activa = true where id = v_sel and not activa; end if;
        if coalesce(r.stock, 0) > 0 and not r.sin_limite and coalesce((select sum(cantidad) from stock where variante_id = v_sel), 0) = 0 then
          insert into stock_movimientos (empresa_id, variante_id, deposito_id, cantidad, tipo, motivo, nota) values (e, v_sel, dep, r.stock, 'ajuste', 'Alta desde la web', 'Talle·color nuevo en Tienda Nube: toma el stock de la web');
        end if;
        insert into canal_items (empresa_id, conexion_id, producto_ext, variante_ext, nombre, valores, sku, talle_canal, color_canal, precio, precio_promo, stock, publicado, variante_id, cruce, actualizado)
        values (e, cx, r.publicacion_ext, r.opcion_ext, r.pub_nombre, array_to_string(r.valores, ' / '), r.sku, r.talle_web, r.color_web, r.precio, r.oferta, r.stock, r.pub_visible, v_sel, 'manual', now())
        on conflict (conexion_id, variante_ext) do update set variante_id = excluded.variante_id, cruce = 'manual', actualizado = now();
      end if;
    elsif r.a_la_venta then
      alertas := alertas || jsonb_build_object('tipo', 'opcion_sin_conectar', 'clave', r.opcion_ext, 'prioridad', 1, 'publicacion_ext', r.publicacion_ext, 'opcion_ext', r.opcion_ext, 'producto_id', p_sel,
        'titulo', r.pub_nombre || ' · ' || array_to_string(r.valores, ' / '), 'detalle', 'La publicación usa atributos que Percha no maneja (' || array_to_string(r.atributos, ', ') || '): conectala a mano.');
    end if;
  end loop;

  -- ---------- 2) conexiones a opciones que ya no existen en la web ----------
  for r in select ci.id, ci.variante_ext, ci.nombre, ci.valores, ci.variante_id, (select coalesce(sum(cantidad), 0) from stock where variante_id = ci.variante_id) st
           from canal_items ci where ci.conexion_id = cx and ci.variante_id is not null
             and not exists (select 1 from maestro_opciones o where o.opcion_ext = ci.variante_ext and o.en_web) loop
    hechos := hechos || jsonb_build_object('que', 'quitar conexión (la opción ya no está en la web)', 'opcion', r.nombre || ' · ' || coalesce(r.valores, ''));
    if p_aplicar then delete from canal_items where id = r.id; end if;
    if r.st > 0 and not exists (select 1 from canal_items x where x.variante_id = r.variante_id and x.id <> r.id) then
      alertas := alertas || jsonb_build_object('tipo', 'sin_lugar_en_la_web', 'clave', r.variante_id::text, 'prioridad', 2, 'variante_id', r.variante_id,
        'titulo', r.nombre || ' · ' || coalesce(r.valores, ''), 'detalle', 'Esa opción ya no está en la web y en Percha quedan ' || r.st || ': no se ofrecen online.');
    end if;
  end loop;

  -- ---------- 3) precio y oferta (solo lo que está a la venta) ----------
  for q in
    select v.producto_id pid, pr.precio pprecio, pr.nombre, pr.codigo,
      jsonb_agg(jsonb_build_object('vid', v.id, 'vprecio', v.precio, 'web', w.precio, 'oferta', w.oferta) order by v.id) vs
    from _w w join variantes v on v.id = w.vid join productos pr on pr.id = v.producto_id
    where w.a_la_venta and pr.tipo in ('prenda', 'varios') and not pr.es_generico and pr.nombre !~* 'gift card' and w.precio is not null
    group by v.producto_id, pr.precio, pr.nombre, pr.codigo
  loop
    -- precio: SOLO si todo lo que está a la venta de la prenda tiene el MISMO precio en la web. Si la web tiene precios
    -- distintos para la misma prenda (unos colores a un precio y otros a otro), no se adivina cuál vale: alerta.
    if (select count(distinct (x->>'web')::numeric) from jsonb_array_elements(q.vs) x) > 1 then
      -- (si ya se aceptaron «cada color con su precio», Percha coincide talle·color por talle·color y no hay nada que avisar)
      if exists (select 1 from jsonb_array_elements(q.vs) x where coalesce((x->>'vprecio')::numeric, q.pprecio) is distinct from (x->>'web')::numeric) then
      alertas := alertas || jsonb_build_object('tipo', 'precios_distintos_web', 'clave', q.pid::text, 'prioridad', 2, 'producto_id', q.pid, 'titulo', q.codigo || ' ' || q.nombre,
        'detalle', 'En la web la misma prenda tiene precios distintos (' || (select string_agg(distinct '$' || (x->>'web'), ', ') from jsonb_array_elements(q.vs) x) || ') y en Percha vale $' || coalesce(q.pprecio::text, '—') || '. Unificalos en Tienda Nube o decime cuál vale.');
      end if;
    else
      moda := (select (x->>'web')::numeric from jsonb_array_elements(q.vs) x limit 1);
      if moda is distinct from q.pprecio then
        hechos := hechos || jsonb_build_object('que', 'precio', 'prenda', q.codigo || ' ' || q.nombre, 'de', q.pprecio, 'a', moda);
        if p_aplicar then update productos set precio = moda where id = q.pid; end if;
      end if;
      -- un talle·color con precio propio distinto al de la web vuelve al precio de la prenda
      for r in select distinct (x->>'vid')::uuid vid, (x->>'vprecio')::numeric vprecio from jsonb_array_elements(q.vs) x where (x->>'vprecio') is not null and (x->>'vprecio')::numeric <> moda loop
        hechos := hechos || jsonb_build_object('que', 'precio del talle·color', 'prenda', q.codigo || ' ' || q.nombre, 'de', r.vprecio, 'a', moda);
        if p_aplicar then update variantes set precio = null where id = r.vid; end if;
      end loop;
    end if;
    -- oferta: igual o mayor que el precio = mal cargada (no se toma)
    for r in select distinct (x->>'vid')::uuid vid, (x->>'web')::numeric web, (x->>'oferta')::numeric oferta from jsonb_array_elements(q.vs) x where (x->>'oferta') is not null and (x->>'oferta')::numeric >= (x->>'web')::numeric loop
      alertas := alertas || jsonb_build_object('tipo', 'oferta_mal_cargada', 'clave', r.vid::text, 'prioridad', 2, 'producto_id', q.pid, 'variante_id', r.vid,
        'titulo', q.codigo || ' ' || q.nombre, 'detalle', 'En la web la «oferta» (' || r.oferta || ') es igual o mayor que el precio (' || r.web || '): no es una oferta. Corregila en Tienda Nube.');
    end loop;
    -- (una fila por prenda en «solo web» se reparte en filas por talle·color: así se puede sacar la oferta de uno solo sin
    --  dejar filas con precio vacío, que Percha leería como $0)
    if p_aplicar and exists (select 1 from rebaja_precios where promocion_id = p_osw and producto_id = q.pid and variante_id is null) then
      insert into rebaja_precios (empresa_id, promocion_id, producto_id, variante_id, precio)
      select e, p_osw, q.pid, v.id, rp.precio from rebaja_precios rp join variantes v on v.producto_id = q.pid
      where rp.promocion_id = p_osw and rp.producto_id = q.pid and rp.variante_id is null
      on conflict (promocion_id, producto_id, coalesce(variante_id, '00000000-0000-0000-0000-000000000000'::uuid)) do nothing;
      delete from rebaja_precios where promocion_id = p_osw and producto_id = q.pid and variante_id is null;
    end if;
    for r in
      select v.vid, v.oferta,
        (select rp.precio from rebaja_precios rp where rp.promocion_id = p_ofl and rp.producto_id = q.pid and rp.variante_id = v.vid) l_var,
        (select rp.precio from rebaja_precios rp where rp.promocion_id = p_ofl and rp.producto_id = q.pid and rp.variante_id is null) l_prod,
        (select rp.precio from rebaja_precios rp where rp.promocion_id = p_osw and rp.producto_id = q.pid and rp.variante_id = v.vid) s_var,
        (select rp.precio from rebaja_precios rp where rp.promocion_id = p_osw and rp.producto_id = q.pid and rp.variante_id is null) s_prod
      from (select distinct (x->>'vid')::uuid vid, case when (x->>'oferta')::numeric < (x->>'web')::numeric then (x->>'oferta')::numeric end oferta from jsonb_array_elements(q.vs) x) v
    loop
      if coalesce(r.l_var, r.l_prod) is not null then   -- la prenda tiene oferta también en el local
        if r.oferta is null then
          alertas := alertas || jsonb_build_object('tipo', 'oferta_solo_percha', 'clave', q.pid::text, 'prioridad', 2, 'producto_id', q.pid,
            'titulo', q.codigo || ' ' || q.nombre, 'detalle', 'En Percha tiene oferta «local y web» (' || coalesce(r.l_var, r.l_prod) || ') y en la web no tiene oferta. ¿La sacás de Percha o la cargás en la web?');
        elsif r.oferta is distinct from coalesce(r.l_var, r.l_prod) then
          hechos := hechos || jsonb_build_object('que', 'oferta local y web', 'prenda', q.codigo || ' ' || q.nombre, 'de', coalesce(r.l_var, r.l_prod), 'a', r.oferta);
          if p_aplicar then
            insert into rebaja_precios (empresa_id, promocion_id, producto_id, variante_id, precio) values (e, p_ofl, q.pid, r.vid, r.oferta)
            on conflict (promocion_id, producto_id, coalesce(variante_id, '00000000-0000-0000-0000-000000000000'::uuid)) do update set precio = excluded.precio;
          end if;
        end if;
      elsif r.oferta is distinct from coalesce(r.s_var, r.s_prod) then   -- solo web
        hechos := hechos || jsonb_build_object('que', 'oferta solo web', 'prenda', q.codigo || ' ' || q.nombre, 'de', coalesce(r.s_var, r.s_prod), 'a', r.oferta);
        if p_aplicar then
          if r.oferta is null then
            delete from rebaja_precios where promocion_id = p_osw and producto_id = q.pid and variante_id = r.vid;
          else
            insert into rebaja_precios (empresa_id, promocion_id, producto_id, variante_id, precio) values (e, p_osw, q.pid, r.vid, r.oferta)
            on conflict (promocion_id, producto_id, coalesce(variante_id, '00000000-0000-0000-0000-000000000000'::uuid)) do update set precio = excluded.precio;
          end if;
        end if;
      end if;
    end loop;
  end loop;

  -- ---------- 4) otras cosas para revisar ----------
  -- stock distinto al conectar (Percha espera la decisión: «vale la web» o «vale Percha»)
  for r in select ci.id, ci.variante_ext, ci.nombre, ci.valores, ci.variante_id, ci.stock web_st, (select coalesce(sum(cantidad), 0) from stock where variante_id = ci.variante_id) percha_st
           from canal_items ci where ci.conexion_id = cx and ci.stock_a_decidir loop
    alertas := alertas || jsonb_build_object('tipo', 'stock_a_decidir', 'clave', r.variante_ext, 'prioridad', 1, 'variante_id', r.variante_id, 'opcion_ext', r.variante_ext, 'datos', jsonb_build_object('web', r.web_st, 'percha', r.percha_st),
      'titulo', r.nombre || ' · ' || coalesce(r.valores, ''), 'detalle', 'La web dice ' || coalesce(r.web_st::text, '—') || ' y Percha ' || r.percha_st || ': cambió en los dos lados (o al conectarla ya eran distintos). No se pisa ninguno hasta que elijas cuál vale.');
  end loop;
  -- pedidos de la web que no descontaron stock
  for r in select numero_ext, problema, fecha from canal_pedidos where conexion_id = cx and problema is not null loop
    alertas := alertas || jsonb_build_object('tipo', 'pedido_sin_descontar', 'clave', r.numero_ext, 'prioridad', 1,
      'titulo', 'Pedido #' || r.numero_ext || ' de la web', 'detalle', r.problema);
  end loop;
  -- código distinto entre la web y la prenda conectada
  for r in select w.opcion_ext, w.pub_nombre, w.valores, w.sku, pr.codigo, w.vid from _w w join variantes v on v.id = w.vid join productos pr on pr.id = v.producto_id
           where w.a_la_venta and w.sku <> '' and w.sku <> pr.codigo and w.sku <> coalesce(v.sku, '') and not pr.es_generico and pr.tipo <> 'kit' and not pr.sku_por_variante loop
    alertas := alertas || jsonb_build_object('tipo', 'codigo_distinto', 'clave', r.opcion_ext, 'prioridad', 2, 'variante_id', r.vid, 'opcion_ext', r.opcion_ext,
      'titulo', r.pub_nombre || ' · ' || array_to_string(r.valores, ' / '), 'detalle', 'En la web tiene el código ' || r.sku || ' y está conectada a la prenda ' || r.codigo || ' de Percha.');
  end loop;
  -- talle o color escrito distinto (informativo: Percha no se renombra)
  for r in select w.opcion_ext, w.pub_nombre, w.valores, w.talle_web, w.color_web, t.nombre tp, c.nombre cp, w.vid, exists (select 1 from unnest(w.atributos) x where lower(unaccent_simple(x)) in ('color', 'colores', 'estampa')) con_color from _w w join variantes v on v.id = w.vid
             join productos pr on pr.id = v.producto_id left join atributos t on t.id = v.talle_id left join atributos c on c.id = v.color_id
           where w.a_la_venta and not pr.es_generico and pr.tipo <> 'kit'
             and ((w.talle_web is not null and not talle_equivale(coalesce(t.nombre, ''), w.talle_web)) or (w.color_web is not null and c.nombre is not null and not color_equivale(c.nombre, w.color_web) and exists (select 1 from unnest(w.atributos) x where lower(unaccent_simple(x)) in ('color', 'colores', 'estampa')))) loop
    alertas := alertas || jsonb_build_object('tipo', 'nombre_distinto', 'clave', r.opcion_ext, 'prioridad', 3, 'variante_id', r.vid, 'opcion_ext', r.opcion_ext,
      'datos', jsonb_build_object('par', concat_ws(' · ', case when r.talle_web is not null and not talle_equivale(coalesce(r.tp, ''), r.talle_web) then 'talle «' || r.talle_web || '» = «' || coalesce(r.tp, 'sin talle') || '»' end,
                                                case when r.color_web is not null and r.cp is not null and not color_equivale(r.cp, r.color_web) and r.con_color then 'color «' || r.color_web || '» = «' || r.cp || '»' end)),
      'titulo', r.pub_nombre || ' · ' || array_to_string(r.valores, ' / '), 'detalle', 'En Percha es «' || concat_ws(' · ', r.tp, r.cp) || '». Si es solo cómo se escribe, vale el de la web. Si en la web son publicaciones o talles separados y en Percha una sola prenda, hay que separarla en Percha (una por publicación de la web).');
  end loop;

  -- ---------- alertas al día ----------
  if p_aplicar then
    insert into web_alertas as a (empresa_id, tipo, clave, prioridad, titulo, detalle, producto_id, variante_id, opcion_ext, publicacion_ext, datos, estado, vista)
    select e, x->>'tipo', x->>'clave', coalesce((x->>'prioridad')::int, 2), x->>'titulo', x->>'detalle', (x->>'producto_id')::uuid, (x->>'variante_id')::uuid, x->>'opcion_ext', x->>'publicacion_ext', x->'datos', 'abierta', corrida
    from (select distinct on (x->>'tipo', x->>'clave') x from jsonb_array_elements(alertas) x) z
    on conflict (empresa_id, tipo, clave) do update set titulo = excluded.titulo, detalle = excluded.detalle, prioridad = excluded.prioridad, datos = excluded.datos, vista = corrida,
      estado = case when a.estado = 'descartada' then 'descartada' else 'abierta' end, cerrada = case when a.estado = 'descartada' then a.cerrada else null end;
    -- lo que ya no aparece, se resolvió solo
    update web_alertas set estado = 'resuelta', cerrada = now() where empresa_id = e and estado = 'abierta' and vista < corrida;
  end if;
  return jsonb_build_object('ok', true, 'lectura', lec.fin, 'aplicado', p_aplicar, 'hechos', hechos, 'alertas', alertas,
    'resumen', (select jsonb_object_agg(k, cnt) from (select x->>'que' k, count(*) cnt from jsonb_array_elements(hechos) x group by 1) z),
    'resumen_alertas', (select jsonb_object_agg(k, cnt) from (select x->>'tipo' k, count(*) cnt from jsonb_array_elements(alertas) x group by 1) z));
end $function$
;
CREATE OR REPLACE FUNCTION public.canal_crear_variante(p_item bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare it canal_items%rowtype; prod productos%rowtype; e uuid; t_id uuid; c_id uuid; v_id uuid; unica variantes%rowtype; dep uuid; st numeric; cod text; vact variantes%rowtype;
begin
  select * into it from canal_items where id = p_item;
  if it.id is null or not es_admin(it.empresa_id) then raise exception 'Sin permiso'; end if;
  e := it.empresa_id;
  if it.variante_id is not null then
    select * into vact from variantes where id = it.variante_id;
    if vact.talle_id is not null or vact.color_id is not null or vact.estampa_id is not null then raise exception 'Ya está cruzada a una variante con talle/color'; end if;
    select * into prod from productos where id = vact.producto_id;
  else
    select * into prod from productos where empresa_id = e and codigo = coalesce(codigo_de_sku(e, nullif(btrim(it.sku), '')), it.mpn);
  end if;
  if prod.id is null then raise exception 'El producto % no existe en Percha: crealo primero', coalesce(it.sku, it.mpn); end if;
  dep := (select id from depositos where empresa_id = e and principal limit 1);
  -- talle y color: los mismos que usa todo Percha (antes podía devolver otro color con el mismo código, o un talle apagado)
  t_id := atributo_desde_canal(e, 'talle', it.talle_canal);
  c_id := atributo_desde_canal(e, 'color', it.color_canal);
  if t_id is null and c_id is null then raise exception 'La variante del canal no tiene talle ni color: cruzala a mano'; end if;
  select id into v_id from variantes where producto_id = prod.id and talle_id is not distinct from t_id and color_id is not distinct from c_id and estampa_id is null;
  if v_id is null then
    insert into variantes (empresa_id, producto_id, talle_id, color_id, sku, ean)
    values (e, prod.id, t_id, c_id, prod.codigo || '-' || coalesce((select codigo from atributos where id = t_id), '') || '-' || coalesce((select codigo from atributos where id = c_id), ''), it.barcode)
    returning id into v_id;
    select * into unica from variantes where producto_id = prod.id and talle_id is null and color_id is null and estampa_id is null and activa limit 1;
    if unica.id is not null then
      st := coalesce(it.stock, 0);
      if st > 0 then
        insert into stock_movimientos (empresa_id, variante_id, deposito_id, cantidad, tipo, nota) values (e, v_id, dep, st, 'ajuste', 'Variante creada desde ' || it.nombre || ' (' || coalesce(it.valores, '') || '): toma el stock del canal');
        insert into stock_movimientos (empresa_id, variante_id, deposito_id, cantidad, tipo, nota) select e, unica.id, dep, -least(st, coalesce(sum(s.cantidad), 0)), 'ajuste', 'Pasa a la variante ' || coalesce(it.valores, '') from stock s where s.variante_id = unica.id having coalesce(sum(s.cantidad), 0) > 0;
      end if;
    end if;
    update productos set tiene_variantes = true where id = prod.id;
  end if;
  update canal_items set variante_id = v_id, cruce = 'manual' where id = it.id;
  if unica.id is not null and coalesce((select sum(cantidad) from stock where variante_id = unica.id), 0) <= 0
     and not exists (select 1 from canal_items where variante_id = unica.id and id <> it.id) then
    update variantes set activa = false where id = unica.id;
  end if;
  return jsonb_build_object('variante_id', v_id, 'creada', true);
end $function$
;
CREATE OR REPLACE FUNCTION public.canal_crear_producto(p_conexion uuid, p_producto_ext text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare e uuid; it record; prod_id uuid; cod text; base text; nom text; img text; pre numeric; cat uuid; dep uuid; bolsa variantes%rowtype;
        t_id uuid; c_id uuid; v_id uuid; st numeric; disponible numeric; n int := 0; tiene boolean := false; movidas numeric := 0; pub boolean;
begin
  select empresa_id into e from conexiones where id = p_conexion;
  if e is null or not es_admin(e) then raise exception 'Sin permiso'; end if;
  if not exists (select 1 from canal_items where conexion_id = p_conexion and producto_ext = p_producto_ext) then raise exception 'Ese producto no está en el canal'; end if;
  if exists (select 1 from canal_items ci join variantes v on v.id = ci.variante_id where ci.conexion_id = p_conexion and ci.producto_ext = p_producto_ext and (v.talle_id is not null or v.color_id is not null or v.estampa_id is not null)) then
    raise exception 'Ya está cruzado a un producto del local con talle/color';
  end if;
  select coalesce(codigo_de_sku(e, nullif(btrim(ci.sku), '')), ci.mpn), ci.nombre, ci.imagen into base, nom, img from canal_items ci where ci.conexion_id = p_conexion and ci.producto_ext = p_producto_ext order by ci.id limit 1;
  select min(precio), bool_or(coalesce(publicado, true)) into pre, pub from canal_items where conexion_id = p_conexion and producto_ext = p_producto_ext;
  select v.* into bolsa from canal_items ci join variantes v on v.id = ci.variante_id where ci.conexion_id = p_conexion and ci.producto_ext = p_producto_ext limit 1;
  cat := coalesce((select categoria_id from productos where id = bolsa.producto_id), (select categoria_id from productos where empresa_id = e and codigo = base limit 1),
                  (select categoria_id from productos where empresa_id = e and categoria_id is not null and upper(split_part(nombre, ' ', 1)) = upper(split_part(nom, ' ', 1)) group by categoria_id order by count(*) desc limit 1));
  dep := (select id from depositos where empresa_id = e and principal limit 1);
  select id, codigo into prod_id, cod from productos where empresa_id = e and activo and tipo = 'prenda' and id is distinct from bolsa.producto_id
    and lower(regexp_replace(nombre, '\s+', ' ', 'g')) = lower(regexp_replace(nom, '\s+', ' ', 'g')) order by creado limit 1;
  if prod_id is null then
    cod := proximo_codigo(e, coalesce(base, 'P'));
    insert into productos (empresa_id, codigo, nombre, categoria_id, precio, tipo, imagen_url, descripcion, activo)
    values (e, cod, nom, cat, coalesce(pre, 0), 'prenda', img, 'Creado desde el canal · SKU compartido ' || coalesce(base, ''), coalesce(pub, true)) returning id into prod_id;
  else
    update productos set imagen_url = coalesce(imagen_url, img) where id = prod_id;
  end if;
  for it in select * from canal_items where conexion_id = p_conexion and producto_ext = p_producto_ext order by id loop
    t_id := atributo_desde_canal(e, 'talle', it.talle_canal);
    c_id := atributo_desde_canal(e, 'color', it.color_canal);
    if t_id is not null or c_id is not null then tiene := true; end if;
    select id into v_id from variantes where producto_id = prod_id and talle_id is not distinct from t_id and color_id is not distinct from c_id and estampa_id is null;
    if v_id is null then
      insert into variantes (empresa_id, producto_id, talle_id, color_id, sku, ean, precio)
      values (e, prod_id, t_id, c_id,
              cod || coalesce('-' || (select codigo from atributos where id = t_id), '') || coalesce('-' || (select codigo from atributos where id = c_id), ''),
              nullif(it.barcode, ''), case when it.precio is not null and it.precio > 0 and it.precio <> coalesce(pre, 0) then it.precio end)
      returning id into v_id;
    end if;
    st := coalesce(it.stock, 0);
    if st > 0 then
      insert into stock_movimientos (empresa_id, variante_id, deposito_id, cantidad, tipo, nota) values (e, v_id, dep, st, 'ajuste', 'Alta desde el canal: ' || it.nombre || ' (' || coalesce(it.valores, '') || ') toma el stock publicado');
      if bolsa.id is not null then
        disponible := coalesce((select sum(cantidad) from stock where variante_id = bolsa.id), 0);
        if disponible > 0 then
          insert into stock_movimientos (empresa_id, variante_id, deposito_id, cantidad, tipo, nota) values (e, bolsa.id, dep, -least(st, disponible), 'ajuste', 'Pasa a ' || cod || ' ' || nom || ' (' || coalesce(it.valores, '') || ')');
          movidas := movidas + least(st, disponible);
        end if;
      end if;
    end if;
    update canal_items set variante_id = v_id, cruce = 'manual' where id = it.id;
    n := n + 1;
  end loop;
  update productos set tiene_variantes = tiene or tiene_variantes where id = prod_id;
  return jsonb_build_object('producto_id', prod_id, 'codigo', cod, 'nombre', nom, 'variantes', n, 'stock_movido', movidas, 'activo', coalesce(pub, true));
end $function$
;
CREATE OR REPLACE FUNCTION public.web_alerta_detalle(p_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare a web_alertas%rowtype; pid uuid; r jsonb; cx uuid := '6ecb8eee-1108-463b-a6e4-8161815c730c'; base text;
begin
  select * into a from web_alertas where id = p_id;
  if a.id is null or not es_admin(a.empresa_id) then raise exception 'Alerta inexistente'; end if;
  -- las alertas por talle·color de Percha (oferta mal cargada, stock…) no guardan la opción de la web: se toma la conectada
  a.opcion_ext := coalesce(a.opcion_ext, (select variante_ext from canal_items where conexion_id = cx and variante_id = a.variante_id order by publicado desc limit 1));
  pid := coalesce(a.producto_id, (select producto_id from variantes where id = a.variante_id));
  if pid is null and a.opcion_ext is not null then
    pid := (select pr.id from maestro_opciones o join productos pr on pr.empresa_id = a.empresa_id and pr.codigo = codigo_de_sku(a.empresa_id, o.sku) and not pr.es_generico where o.opcion_ext = a.opcion_ext limit 1);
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
end $function$
;
create or replace function public.canal_sku_pendientes(p_conexion uuid, p_limite integer default 40)
 returns table(id bigint, producto_ext text, variante_ext text, sku text, codigo text)
 language sql stable security definer set search_path to 'public' as $$
  with cfg as (select coalesce(config->>'sku_variantes', 'no') modo, coalesce(config->'sku_piloto', '[]'::jsonb) piloto from conexiones where id = p_conexion)
  select ci.id, ci.producto_ext, ci.variante_ext, v.sku, p.codigo
  from canal_items ci join variantes v on v.id = ci.variante_id join productos p on p.id = v.producto_id cross join cfg
  where ci.conexion_id = p_conexion and coalesce(btrim(v.sku), '') <> '' and ci.sku is distinct from v.sku
    and (p.sku_por_variante
         or (not p.es_generico and p.tipo = 'prenda' and v.sku !~* '-SD$' and v.sku like p.codigo || '-%' and (cfg.modo = 'todos' or cfg.piloto ? p.codigo)))
  order by p.sku_por_variante desc, ci.producto_ext, ci.id
  limit case when exists (select 1 from canal_items c2 join variantes v2 on v2.id = c2.variante_id join productos p2 on p2.id = v2.producto_id
                          where c2.conexion_id = p_conexion and p2.sku_por_variante and c2.sku is distinct from v2.sku) then p_limite else least(p_limite, 25) end
$$;
commit;
