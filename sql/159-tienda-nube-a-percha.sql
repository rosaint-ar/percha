-- 159 · TIENDA NUBE → PERCHA automático, con ALERTAS (01/12/2026, Diego: «hacé la lectura automática y bloqueá la ficha. Debe
-- sincronizarse todo al detalle, sin errores, y si hay algo que no coincide debe largar una alerta en Percha para revisar»).
-- Reglas (decididas con Diego el 01/12, ver memoria percha-tienda-nube-manda):
--  · La web se lee EXACTA con la lectura del Maestro del Core (maestro_opciones / maestro_publicaciones, sql/016 de augusta-core).
--  · Percha NO renombra sus talles ni colores (Diego: «hoy en Percha ya salen bien los colores»). Se empareja por equivalencia
--    (talle_equivale / color_equivale: «S (85)» = «S», «Blanca» = «Blanco», «XXL» = «2XL»).
--  · Se CONECTA una opción de la web solo si hay UN talle·color de Percha que coincide, de la prenda correcta (otra opción de la
--    misma publicación ya conectada a esa prenda, o el nombre de la publicación —sin el color— igual al de la prenda) y libre.
--  · Se CREA el talle·color (con el stock inicial de la web) si la prenda es la correcta, la opción está a la venta (publicación
--    publicada y opción visible) y no existe en Percha.
--  · PRECIO y OFERTA salen SOLO de lo que está a la venta (las publicaciones ocultas tienen precios viejos). La oferta va a
--    «Ofertas · local y web» si la prenda ya estaba ahí; si no, a «Ofertas · solo web» (la caja no la toma). Una «oferta» igual o
--    mayor al precio no se toma (alerta). Gift cards, genéricos y packs no se tocan.
--  · Todo lo que no se puede resolver sin dudas = ALERTA (web_alertas), visible en Pendientes y en Conexiones › Web para revisar.
--  · Nada se borra en Percha ni en la web. Solo se quita la conexión a una opción que YA NO EXISTE en la web.

-- ===================== equivalencias (las mismas de _shared/tn.ts) =====================
create or replace function norm_txt(s text) returns text language sql immutable as $$
  select replace(replace(replace(regexp_replace(lower(unaccent_simple(coalesce(s, ''))), '[^a-z0-9]', '', 'g'), 'xxxxl', '4xl'), 'xxxl', '3xl'), 'xxl', '2xl')
$$;
create or replace function talle_equivale(a text, b text) returns boolean language plpgsql immutable as $$
declare x text := btrim(regexp_replace(coalesce(a, ''), '^\s*(talle|t\.)\s*', '', 'i')); y text := btrim(regexp_replace(coalesce(b, ''), '^\s*(talle|t\.)\s*', '', 'i'));
  con text; sin text; dentro text;
begin
  if talle_clave(x) = talle_clave(y) then return true; end if;
  if (x ~ '\(') <> (y ~ '\(') then
    if x ~ '\(' then con := x; sin := y; else con := y; sin := x; end if;
    if norm_txt(btrim(regexp_replace(regexp_replace(con, '\(.*?\)', ' ', 'g'), '^\s*(talle|t\.)\s*', '', 'i'))) = norm_txt(sin) and norm_txt(sin) <> '' then return true; end if;
    dentro := substring(con from '\(([^)]*)\)');
    if talle_clave(dentro) <> '' and talle_clave(dentro) = talle_clave(sin) then return true; end if;
  end if;
  return false;
end $$;
create or replace function color_clave(s text) returns text language sql immutable as $$
  select coalesce(string_agg(regexp_replace(w, 'a$', 'o'), '' order by i), '')
  from regexp_split_to_table(lower(unaccent_simple(coalesce(s, ''))), '[^a-z0-9]+') with ordinality t(w, i) where w <> '' and w <> 'y'
$$;
create or replace function color_equivale(a text, b text) returns boolean language sql immutable as $$ select color_clave(a) = color_clave(b) $$;
-- el nombre como conjunto de palabras (mismo criterio que nombreClave de _shared/catalogo.ts)
create or replace function nombre_clave(s text) returns text language sql immutable as $$
  select coalesce(string_agg(distinct w, ' ' order by w), '') from (select norm_txt(x) w from regexp_split_to_table(coalesce(s, ''), '[^[:alnum:]]+') x) z
  where w <> '' and w not in ('de', 'la', 'el', 'y', 'con', 'c')
$$;

-- ===================== alertas =====================
create table if not exists web_alertas (
  id bigserial primary key, empresa_id uuid not null, tipo text not null, clave text not null,
  prioridad int not null default 2,                                  -- 1 importante · 2 revisar · 3 informativo
  titulo text not null, detalle text, producto_id uuid, variante_id uuid, opcion_ext text, publicacion_ext text, datos jsonb,
  estado text not null default 'abierta' check (estado in ('abierta', 'resuelta', 'descartada')),
  creada timestamptz not null default now(), vista timestamptz not null default now(),
  cerrada timestamptz, cerrada_por uuid, unique (empresa_id, tipo, clave));
create index if not exists web_alertas_abiertas on web_alertas (empresa_id, estado, prioridad);
alter table web_alertas enable row level security;
drop policy if exists web_alertas_ver on web_alertas;
create policy web_alertas_ver on web_alertas for select using (es_admin(empresa_id));
grant select on web_alertas to authenticated;
-- descartar («ya lo revisé»): no vuelve a avisar lo mismo
create or replace function web_alerta_descartar(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  update web_alertas set estado = 'descartada', cerrada = now(), cerrada_por = auth.uid() where id = p_id and es_admin(empresa_id);
end $$;
grant execute on function web_alerta_descartar(bigint) to authenticated;

-- ===================== Tienda Nube → Percha =====================
-- p_aplicar = false: solo devuelve lo que haría (no escribe nada, ni alertas). true: aplica y deja las alertas al día.
create or replace function tn_a_percha(p_aplicar boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  e uuid := '82c05bbf-e63e-4d25-a762-6f1ee6d27f43'; cx uuid := '6ecb8eee-1108-463b-a6e4-8161815c730c';
  lec maestro_lecturas%rowtype; dep uuid; p_ofl uuid; p_osw uuid; corrida timestamptz := now();
  r record; q record; p_sel uuid; v_sel uuid; n int; t_id uuid; c_id uuid; cod text; base numeric; moda numeric;
  hechos jsonb := '[]'::jsonb; alertas jsonb := '[]'::jsonb;
begin
  -- desde la app: solo administración; el proceso automático (cron) corre sin usuario
  if coalesce(current_setting('request.jwt.claims', true), '') not in ('', '{}') and not es_admin(e) then raise exception 'Solo administración'; end if;
  select * into lec from maestro_lecturas where empresa_id = e and estado = 'listo' order by id desc limit 1;
  if lec.id is null or lec.fin < now() - interval '3 hours' then return jsonb_build_object('ok', false, 'error', 'No hay una lectura de la web reciente'); end if;
  dep := (select id from depositos where empresa_id = e and principal limit 1);
  select id into p_ofl from promociones where empresa_id = e and nombre = 'Ofertas · local y web';
  select id into p_osw from promociones where empresa_id = e and nombre = 'Ofertas · solo web';

  -- la web de hoy, opción por opción, con lo que se sabe de Percha
  drop table if exists _w;
  create temp table _w on commit drop as
  select o.opcion_ext, o.publicacion_ext, p.nombre pub_nombre, p.visible pub_visible, p.atributos, o.valores, btrim(coalesce(o.sku, '')) sku, o.precio, o.oferta, o.stock, o.sin_limite, o.visible,
    (p.visible and o.visible) a_la_venta,
    case when exists (select 1 from unnest(p.atributos) a where lower(unaccent_simple(a)) in ('talle', 'talles', 'talla', 'tamano', 'medida')) then o.talle end talle_web,
    case when exists (select 1 from unnest(p.atributos) a where lower(unaccent_simple(a)) in ('color', 'colores', 'estampa')) then o.color
         when (select count(distinct o2.publicacion_ext) from maestro_opciones o2 where o2.en_web and btrim(coalesce(o2.sku, '')) = btrim(coalesce(o.sku, ''))) > 1 then btrim(substring(p.nombre from '»\s*([^«»]+)$')) end color_web,
    cardinality(p.atributos) > 0 and not exists (select 1 from unnest(p.atributos) a where lower(unaccent_simple(a)) not in ('talle', 'talles', 'talla', 'tamano', 'medida', 'color', 'colores', 'estampa')) solo_tc,
    ci.id ci_id, ci.variante_id vid, ci.stock_a_decidir
  from maestro_opciones o join maestro_publicaciones p using (publicacion_ext)
  left join canal_items ci on ci.conexion_id = cx and ci.variante_ext = o.opcion_ext
  where o.en_web and p.en_web and o.empresa_id = e;
  -- la prenda de Percha que corresponde a cada publicación: la de sus opciones ya conectadas (si es una sola)
  drop table if exists _pp;
  create temp table _pp on commit drop as
  select w.publicacion_ext, min(v.producto_id::text)::uuid pid, count(distinct v.producto_id) n from _w w join variantes v on v.id = w.vid group by 1;

  -- ---------- 1) opciones sin conectar ----------
  for r in select * from _w where _w.vid is null order by _w.sku, _w.publicacion_ext loop
    -- la prenda: la de su publicación (sin dudas) o la del código con el mismo nombre (sin el color)
    p_sel := null;
    select pp.pid into p_sel from _pp pp where pp.publicacion_ext = r.publicacion_ext and pp.n = 1;
    if p_sel is null then
      select pr.id into p_sel from productos pr where pr.empresa_id = e and pr.codigo = r.sku and not pr.es_generico and pr.tipo in ('prenda', 'varios')
        and nombre_clave(pr.nombre) = nombre_clave(case when r.color_web is not null and color_clave(btrim(substring(r.pub_nombre from '»\s*([^«»]+)$'))) = color_clave(r.color_web)
                                                         then regexp_replace(r.pub_nombre, '\s*[^«»]+$', '') else r.pub_nombre end);
    end if;
    if p_sel is null then
      if r.a_la_venta then
        if exists (select 1 from productos pr where pr.empresa_id = e and pr.codigo = r.sku and not pr.es_generico) then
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
    elsif n = 0 and r.a_la_venta and (r.solo_tc or cardinality(r.atributos) = 0) then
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
          cod := (select codigo from productos where id = p_sel) || coalesce('-' || (select codigo from atributos where id = t_id), '') || coalesce('-' || (select codigo from atributos where id = c_id), '');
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
           where w.a_la_venta and w.sku <> '' and w.sku <> pr.codigo and not pr.es_generico and pr.tipo <> 'kit' loop
    alertas := alertas || jsonb_build_object('tipo', 'codigo_distinto', 'clave', r.opcion_ext, 'prioridad', 2, 'variante_id', r.vid, 'opcion_ext', r.opcion_ext,
      'titulo', r.pub_nombre || ' · ' || array_to_string(r.valores, ' / '), 'detalle', 'En la web tiene el código ' || r.sku || ' y está conectada a la prenda ' || r.codigo || ' de Percha.');
  end loop;
  -- talle o color escrito distinto (informativo: Percha no se renombra)
  for r in select w.opcion_ext, w.pub_nombre, w.valores, w.talle_web, w.color_web, t.nombre tp, c.nombre cp, w.vid from _w w join variantes v on v.id = w.vid
             join productos pr on pr.id = v.producto_id left join atributos t on t.id = v.talle_id left join atributos c on c.id = v.color_id
           where w.a_la_venta and not pr.es_generico and pr.tipo <> 'kit'
             and ((w.talle_web is not null and not talle_equivale(coalesce(t.nombre, ''), w.talle_web)) or (w.color_web is not null and c.nombre is not null and not color_equivale(c.nombre, w.color_web))) loop
    alertas := alertas || jsonb_build_object('tipo', 'nombre_distinto', 'clave', r.opcion_ext, 'prioridad', 3, 'variante_id', r.vid, 'opcion_ext', r.opcion_ext,
      'datos', jsonb_build_object('par', concat_ws(' · ', case when r.talle_web is not null and not talle_equivale(coalesce(r.tp, ''), r.talle_web) then 'talle «' || r.talle_web || '» = «' || coalesce(r.tp, 'sin talle') || '»' end,
                                                case when r.color_web is not null and r.cp is not null and not color_equivale(r.cp, r.color_web) then 'color «' || r.color_web || '» = «' || r.cp || '»' end)),
      'titulo', r.pub_nombre || ' · ' || array_to_string(r.valores, ' / '), 'detalle', 'En Percha es «' || concat_ws(' · ', r.tp, r.cp) || '». Percha no se renombra: si es otro talle o color, conectala a mano.');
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
end $$;
revoke execute on function tn_a_percha(boolean) from public, anon;
grant execute on function tn_a_percha(boolean) to authenticated;

-- ===================== automático: leer la web y aplicar =====================
-- la lectura del Maestro (sql/016 del Core) pide sesión; el proceso automático usa la misma lógica sin sesión
create or replace function maestro_paso_interno(p_lectura bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare l maestro_lecturas%rowtype; r record; lote jsonb; n int;
begin
  -- una sola vuelta por vez (el cron y «Sincronizar ahora» no piden la misma página dos veces)
  if not pg_try_advisory_xact_lock(hashtext('maestro_paso')) then return jsonb_build_object('estado', 'leyendo', 'ocupado', true); end if;
  select * into l from maestro_lecturas where id = p_lectura;
  -- ya la terminó otro (el cron o «Sincronizar ahora»): «ya» = no volver a aplicar
  if l.estado <> 'leyendo' then return jsonb_build_object('estado', l.estado, 'publicaciones', l.publicaciones, 'opciones', l.opciones, 'error', l.error, 'ya', true); end if;
  select status_code, content, error_msg, timed_out into r from net._http_response where id = l.req_id;
  if not found then return jsonb_build_object('estado', 'leyendo', 'pagina', l.pagina); end if;
  if r.status_code = 429 or r.timed_out or (r.status_code is null and r.error_msg is not null) then
    if l.reintentos >= 8 then update maestro_lecturas set estado = 'error', error = 'La web no respondió la página ' || l.pagina, fin = now() where id = l.id; return jsonb_build_object('estado', 'error'); end if;
    update maestro_lecturas set reintentos = reintentos + 1 where id = l.id; perform maestro_pedir_pagina(l.id);
    return jsonb_build_object('estado', 'leyendo', 'pagina', l.pagina, 'reintento', l.reintentos + 1);
  end if;
  if r.status_code = 404 then lote := '[]'::jsonb;
  elsif r.status_code <> 200 then
    update maestro_lecturas set estado = 'error', error = 'La web respondió ' || r.status_code || ': ' || left(coalesce(r.content, ''), 200), fin = now() where id = l.id;
    return jsonb_build_object('estado', 'error', 'error', 'La web respondió ' || r.status_code);
  else lote := r.content::jsonb; end if;
  n := coalesce(jsonb_array_length(lote), 0);
  if n > 0 then insert into maestro_web_paginas (lectura_id, pagina, contenido) values (l.id, l.pagina, lote) on conflict (lectura_id, pagina) do update set contenido = excluded.contenido; end if;
  if n = 200 then
    update maestro_lecturas set pagina = pagina + 1, reintentos = 0 where id = l.id; perform maestro_pedir_pagina(l.id);
    return jsonb_build_object('estado', 'leyendo', 'pagina', l.pagina + 1);
  end if;
  return maestro_aplicar(l.id);
end $$;
revoke execute on function maestro_paso_interno(bigint) from public, anon, authenticated;
-- la del Core: controla la sesión y usa la misma lógica
create or replace function maestro_paso(p_lectura bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare l maestro_lecturas%rowtype;
begin
  select * into l from maestro_lecturas where id = p_lectura;
  if l.id is null or not es_miembro(l.empresa_id) then raise exception 'Lectura inexistente'; end if;
  return maestro_paso_interno(p_lectura);
end $$;
grant execute on function maestro_paso(bigint) to authenticated;

-- cada minuto (cron): avanza la lectura en curso; al terminar aplica Tienda Nube → Percha; cada 30 min arranca una nueva
create or replace function tn_lectura_auto() returns jsonb
language plpgsql security definer set search_path = public as $$
declare e uuid := '82c05bbf-e63e-4d25-a762-6f1ee6d27f43'; cx uuid := '6ecb8eee-1108-463b-a6e4-8161815c730c'; l maestro_lecturas%rowtype; r jsonb; nid bigint;
begin
  if not exists (select 1 from conexiones where id = cx and estado = 'activa') then return jsonb_build_object('omitido', 'conexión no activa'); end if;
  select * into l from maestro_lecturas where empresa_id = e order by id desc limit 1;
  if l.id is not null and l.estado = 'leyendo' then
    if l.inicio < now() - interval '20 minutes' then
      update maestro_lecturas set estado = 'error', error = 'quedó colgada', fin = now() where id = l.id;
      insert into web_alertas (empresa_id, tipo, clave, prioridad, titulo, detalle) values (e, 'lectura_web', 'lectura', 1, 'No se pudo leer la web', 'La lectura de Tienda Nube quedó colgada: se reintenta sola.')
      on conflict (empresa_id, tipo, clave) do update set estado = case when web_alertas.estado = 'descartada' then 'descartada' else 'abierta' end, vista = now(), detalle = excluded.detalle;
      return jsonb_build_object('error', 'colgada');
    end if;
    r := maestro_paso_interno(l.id);
    if r->>'estado' = 'listo' and not coalesce((r->>'ya')::boolean, false) then
      r := r || jsonb_build_object('aplicado', tn_a_percha(true) - 'alertas');
      insert into fn_corridas (funcion, conexion_id, inicio, ok, errores, resumen) values ('tn-a-percha', cx, l.inicio, true, 0, r);
    elsif r->>'estado' = 'error' and not coalesce((r->>'ya')::boolean, false) then
      insert into web_alertas (empresa_id, tipo, clave, prioridad, titulo, detalle) values (e, 'lectura_web', 'lectura', 1, 'No se pudo leer la web', coalesce(r->>'error', 'La lectura de Tienda Nube falló') || ': se reintenta sola.')
      on conflict (empresa_id, tipo, clave) do update set estado = case when web_alertas.estado = 'descartada' then 'descartada' else 'abierta' end, vista = now(), detalle = excluded.detalle;
      insert into fn_corridas (funcion, conexion_id, inicio, ok, errores, resumen) values ('tn-a-percha', cx, l.inicio, false, 1, r);
    end if;
    return r;
  end if;
  -- una lectura nueva cada 30 minutos (y enseguida si la última falló)
  if l.id is null or (l.estado = 'listo' and l.fin < now() - interval '30 minutes') or (l.estado = 'error' and l.fin < now() - interval '5 minutes') then
    insert into maestro_lecturas (empresa_id, conexion_id) values (e, cx) returning id into nid;
    perform maestro_pedir_pagina(nid);
    return jsonb_build_object('lectura_nueva', nid);
  end if;
  return jsonb_build_object('esperando', true);
end $$;
revoke execute on function tn_lectura_auto() from public, anon, authenticated;
