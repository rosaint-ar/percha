-- 166 · Alta automática de prendas nuevas desde Tienda Nube + SKU único por talle·color (15/12/2026, Diego: «los productos se crean
-- en Tienda Nube, eso es regla; el tema es que luego Percha les asigne el código exacto, a partir de alguna característica de la prenda»;
-- «hay que cargar 150 bombachas, ¿cómo hacemos para no cargar una a una?»).
--
-- Cómo funciona:
--  · Emi crea la publicación en Tienda Nube (nombre, fotos, precio, propiedades Talle y/o Color, stock de cada opción).
--  · En la próxima lectura de la web (tn_a_percha) Percha la crea sola:
--      - FAMILIA: por el tipo de prenda del nombre (LESS, VEDETINA, COLALESS… → BOMBACHAS), cuando ese tipo cae siempre (≥ 90 %)
--        en la misma familia. Si no se puede saber (BODY, CORPIÑO, BOMBACHA de bikini…) queda en «Web para revisar» para elegirla.
--      - CÓDIGO: el último de la familia + 1 (nunca un hueco: los huecos pueden ser códigos viejos impresos).
--      - TALLE·COLOR: los de la web (si ya existe uno equivalente —XXL = 2XL, Blanca = Blanco— se usa ese).
--      - SKU de cada talle·color: MODELO-COLOR-TALLE con abreviaturas fijas (atributos.codigo_sku). tn-push lo escribe en la web
--        (solo el campo SKU) para que web y Percha tengan el mismo.
--      - STOCK: el que tiene cada opción en la web («Alta desde la web»). Lo que entre después va por Compra.
--  · Solo para publicaciones creadas en la web desde el 15/12/2026: lo viejo sin conectar sigue como estaba (alertas).
--  · Las prendas viejas no cambian de SKU (sku_por_variante = false) hasta que se apruebe la migración.

alter table atributos add column if not exists codigo_sku text;
alter table productos add column if not exists sku_por_variante boolean not null default false;
comment on column atributos.codigo_sku is 'Abreviatura fija para el SKU único (MODELO-COLOR-TALLE). sql/166';
comment on column productos.sku_por_variante is 'El SKU de cada talle·color es MODELO-COLOR-TALLE y se escribe en la web (prendas dadas de alta desde la web). sql/166';

-- ---------- abreviaturas ----------
create or replace function abrev_atributo(p_tipo text, p_nombre text) returns text
language plpgsql stable set search_path = public as $$
declare s text; w text[];
begin
  s := upper(btrim(unaccent_simple(coalesce(p_nombre, ''))));
  if p_tipo = 'talle' then
    s := regexp_replace(s, '\.$', '');
    s := regexp_replace(s, '\mXXXL\M', '3XL', 'g'); s := regexp_replace(s, '\mXXL\M', '2XL', 'g');
    s := regexp_replace(s, '^UNICO\M', 'U'); s := regexp_replace(s, '^TALLE\s*', 'T');
    s := regexp_replace(s, '\s+(AL|A)\s+', 'A', 'g');
    s := regexp_replace(s, '[^A-Z0-9]', '', 'g');
    return nullif(s, '');
  end if;
  w := array(select x from regexp_split_to_table(regexp_replace(s, '[^A-Z0-9 ]', ' ', 'g'), '\s+') x where x <> '' and x not in ('Y', 'DE', 'CON', 'EN', 'LA', 'EL'));
  if cardinality(w) = 0 then return 'C'; end if;
  if cardinality(w) = 1 and w[1] ~ '^\d+$' then return 'D' || w[1]; end if;
  return left(left(w[1], 3) || coalesce((select string_agg(left(x, 1), '' order by i) from unnest(w[2:]) with ordinality t(x, i)), ''), 5);
end $$;

-- la abreviatura de un talle o color (si no tiene, se le asigna una que no choque; mismo nombre = misma abreviatura)
create or replace function atributo_codigo_sku(p_id uuid) returns text
language plpgsql security definer set search_path = public as $$
declare a atributos%rowtype; base text; c text; k int := 2;
begin
  select * into a from atributos where id = p_id;
  if a.id is null then return null; end if;
  if a.codigo_sku is not null then return a.codigo_sku; end if;
  select codigo_sku into c from atributos where empresa_id = a.empresa_id and tipo = a.tipo and lower(nombre) = lower(a.nombre) and codigo_sku is not null limit 1;
  if c is null then
    if a.tipo = 'color' and a.codigo ~ '^[A-Z]{1,5}$' and not exists (select 1 from atributos where empresa_id = a.empresa_id and tipo = 'color' and codigo_sku = a.codigo) then
      c := a.codigo;
    else
      base := coalesce(abrev_atributo(a.tipo, a.nombre), upper(left(a.tipo, 1))); c := base;
      if a.tipo = 'color' and exists (select 1 from atributos where empresa_id = a.empresa_id and tipo = 'color' and codigo_sku = c) then
        c := left(regexp_replace(upper(unaccent_simple(a.nombre)), '[^A-Z0-9]', '', 'g'), 4);
      end if;
      while exists (select 1 from atributos where empresa_id = a.empresa_id and tipo = a.tipo and codigo_sku = c) loop c := left(base, 5) || k; k := k + 1; end loop;
    end if;
  end if;
  update atributos set codigo_sku = c where id = a.id;
  return c;
end $$;

-- el SKU de un talle·color: MODELO-COLOR-TALLE en las prendas nuevas; el formato viejo (código-talle-color) en las demás
create or replace function sku_variante(p_prod uuid, t uuid, c uuid) returns text
language plpgsql security definer set search_path = public as $$
declare p productos%rowtype; base text; s text; k int := 2;
begin
  select * into p from productos where id = p_prod;
  if not p.sku_por_variante then
    return p.codigo || coalesce('-' || (select codigo from atributos where id = t), '') || coalesce('-' || (select codigo from atributos where id = c), '');
  end if;
  base := concat_ws('-', p.codigo, case when c is not null then atributo_codigo_sku(c) end, case when t is not null then atributo_codigo_sku(t) end);
  s := base;
  while exists (select 1 from variantes where empresa_id = p.empresa_id and sku = s) loop s := base || '-' || k; k := k + 1; end loop;
  return s;
end $$;

-- ---------- familia y código ----------
-- el tipo de prenda: la primera palabra del nombre, sin «[PACK x3]» ni lo que va entre comillas
create or replace function tipo_de_prenda(p_nombre text) returns text
language sql stable set search_path = public as $$
  select nullif(upper(split_part(btrim(regexp_replace(regexp_replace(unaccent_simple(coalesce(p_nombre, '')), '^\s*\[?\s*(PACK|BOX)\s*X?\s*\d+\s*\]?\s*', '', 'i'), '[«"].*$', '')), ' ', 1)), '')
$$;

-- la familia (código de 2 dígitos) que corresponde a ese tipo de prenda, si no hay dudas (≥ 3 prendas y ≥ 90 % en la misma)
create or replace function familia_de_nombre(e uuid, p_nombre text) returns text
language sql stable security definer set search_path = public as $$
  with p as (select left(codigo, 2) fam from productos where empresa_id = e and codigo ~ '^\d{6}$' and not es_generico and tipo_de_prenda(nombre) = tipo_de_prenda(p_nombre)),
       m as (select fam, count(*) n, sum(count(*)) over () tot from p group by fam)
  select fam from m where tot >= 3 and n >= 0.9 * tot order by n desc limit 1
$$;

-- el próximo código de un modelo: el último de la familia + 1
create or replace function proximo_codigo_modelo(e uuid, p_fam text) returns text
language plpgsql stable security definer set search_path = public as $$
declare n int; cod text;
begin
  select coalesce(max(substr(codigo, 3)::int), 0) + 1 into n from productos where empresa_id = e and codigo ~ ('^' || p_fam || '\d{4}$');
  loop cod := p_fam || lpad(n::text, 4, '0'); exit when not exists (select 1 from productos where empresa_id = e and codigo = cod); n := n + 1; end loop;
  return cod;
end $$;

-- ---------- talle/color desde la web: por nombre equivalente, nunca por código ----------
-- (antes también buscaba por código: «Art» de la web caía en «Arte», cuyo código es ART)
create or replace function atributo_desde_canal(e uuid, p_tipo text, p_nombre text) returns uuid
language plpgsql security definer set search_path = public as $$
declare a_id uuid; cod text; base text; nom text; k int := 2; esc uuid;
begin
  nom := nullif(btrim(regexp_replace(coalesce(p_nombre, ''), '\s+', ' ', 'g')), '');
  if nom is null then return null; end if;
  -- «Único» solo = sin talle; «Único (S al 2XL)» y los rangos SÍ son talles (sql/139)
  if p_tipo = 'talle' then nom := talle_canal_nombre(nom); if nom is null then return null; end if; end if;
  -- 1) el que ya existe con ese nombre (activo); talles: XXL = 2XL; colores: Blanca = Blanco, sin acentos ni signos
  select id into a_id from atributos where empresa_id = e and tipo = p_tipo and activo
    and (lower(nombre) = lower(nom)
         or (p_tipo = 'talle' and (lower(codigo) = lower(nom) or talle_norm(nombre) = talle_norm(nom)))
         or (p_tipo = 'color' and color_equivale(nombre, nom)))
    order by (lower(nombre) = lower(nom)) desc, (escala_id is not null) desc, orden limit 1;
  if a_id is not null then return a_id; end if;
  -- 2) nuevo, con un código limpio que no choque con ninguno (tampoco con los apagados); un rango va a su escala
  base := coalesce(left(abrev_atributo(p_tipo, nom), case when p_tipo = 'talle' then 12 else 5 end), upper(left(p_tipo, 1)));
  cod := base;
  while exists (select 1 from atributos where empresa_id = e and tipo = p_tipo and codigo = cod) loop cod := base || k; k := k + 1; end loop;
  if p_tipo = 'talle' then
    esc := case when nom ~* '\m(XS|S|M|L|XL|[234]XL)\M' and nom ~* ' al ' then (select id from talle_escalas where empresa_id = e and nombre ilike 'bombachas' limit 1)
                when nom ~* '\m(2[6-9]|3[0-9]|4[0-6])\M al \m(2[6-9]|3[0-9]|4[0-6])\M' then (select id from talle_escalas where empresa_id = e and nombre ilike 'medias%' limit 1) end;
  end if;
  insert into atributos (empresa_id, tipo, codigo, nombre, orden, escala_id)
  values (e, p_tipo, cod, nom, case when esc is not null then coalesce((select max(orden) + 1 from atributos where escala_id = esc), 999) else 999 end, esc)
  returning id into a_id;
  perform atributo_codigo_sku(a_id);
  return a_id;
end $$;

-- ---------- el alta ----------
create or replace function canal_alta_publicacion(p_pub text, p_fam text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  e uuid := '82c05bbf-e63e-4d25-a762-6f1ee6d27f43'; cx uuid := '6ecb8eee-1108-463b-a6e4-8161815c730c';
  pb maestro_publicaciones%rowtype; o record; fam text; cod text; cat uuid; pid uuid; pre numeric; dep uuid;
  t_id uuid; c_id uuid; v_id uuid; con_talle boolean; con_color boolean; n int := 0; st numeric := 0; avisos text[] := '{}';
begin
  if coalesce(current_setting('request.jwt.claims', true), '') not in ('', '{}') and not es_admin(e) then raise exception 'Solo administración'; end if;
  select * into pb from maestro_publicaciones where empresa_id = e and publicacion_ext = p_pub;
  if pb.publicacion_ext is null then return jsonb_build_object('ok', false, 'error', 'La publicación no está en la última lectura de la web'); end if;
  -- ya creada (una opción conectada): no se crea otra vez
  select pr.codigo into cod from canal_items ci join variantes v on v.id = ci.variante_id join productos pr on pr.id = v.producto_id
    where ci.conexion_id = cx and ci.producto_ext = p_pub limit 1;
  if cod is not null then return jsonb_build_object('ok', true, 'ya', true, 'codigo', cod); end if;
  if exists (select 1 from unnest(pb.atributos) a where lower(unaccent_simple(a)) not in ('talle', 'talles', 'talla', 'tamano', 'medida', 'color', 'colores', 'estampa')) then
    return jsonb_build_object('ok', false, 'error', 'La publicación usa propiedades que Percha no maneja (' || array_to_string(pb.atributos, ', ') || '): solo Talle y Color.');
  end if;
  con_talle := exists (select 1 from unnest(pb.atributos) a where lower(unaccent_simple(a)) in ('talle', 'talles', 'talla', 'tamano', 'medida'));
  con_color := exists (select 1 from unnest(pb.atributos) a where lower(unaccent_simple(a)) in ('color', 'colores', 'estampa'));
  fam := coalesce(nullif(p_fam, ''), familia_de_nombre(e, pb.nombre));
  if fam is null then return jsonb_build_object('ok', false, 'falta_familia', true, 'error', 'No sé de qué familia es «' || coalesce(tipo_de_prenda(pb.nombre), pb.nombre) || '»: elegila.'); end if;
  cat := (select id from categorias where empresa_id = e and codigo = fam);
  if cat is null then return jsonb_build_object('ok', false, 'error', 'No existe la familia ' || fam); end if;
  -- dos opciones con el mismo talle·color: no se adivina
  if exists (select 1 from maestro_opciones where publicacion_ext = p_pub and en_web
             group by case when con_talle then talle_canal_nombre(talle) end, case when con_color then lower(btrim(color)) end having count(*) > 1) then
    return jsonb_build_object('ok', false, 'error', 'En la web hay dos opciones con el mismo talle y color: corregilo en Tienda Nube.');
  end if;
  cod := proximo_codigo_modelo(e, fam);
  select precio into pre from maestro_opciones where publicacion_ext = p_pub and en_web and precio > 0 group by precio order by count(*) desc, precio limit 1;
  dep := (select id from depositos where empresa_id = e and principal limit 1);
  insert into productos (empresa_id, codigo, nombre, categoria_id, precio, tipo, imagen_url, descripcion, activo, publicar_web, sku_por_variante, tiene_variantes)
  values (e, cod, btrim(regexp_replace(pb.nombre, '\s+', ' ', 'g')), cat, coalesce(pre, 0), 'prenda', pb.foto,
          'Alta automática desde Tienda Nube el ' || to_char(now() at time zone 'America/Argentina/Buenos_Aires', 'DD/MM/YYYY HH24:MI'), true, true, true, con_talle or con_color)
  returning id into pid;
  for o in select * from maestro_opciones where publicacion_ext = p_pub and en_web order by posicion loop
    t_id := case when con_talle then atributo_desde_canal(e, 'talle', o.talle) end;
    c_id := case when con_color then atributo_desde_canal(e, 'color', o.color) end;
    if exists (select 1 from variantes where producto_id = pid and talle_id is not distinct from t_id and color_id is not distinct from c_id and estampa_id is null) then
      raise exception 'Dos opciones de la web dan el mismo talle·color en Percha (%, %): corregilo en Tienda Nube', o.talle, o.color;
    end if;
    insert into variantes (empresa_id, producto_id, talle_id, color_id, sku, ean, precio)
    values (e, pid, t_id, c_id, sku_variante(pid, t_id, c_id), nullif(btrim(coalesce(o.barcode, '')), ''), case when o.precio > 0 and o.precio <> coalesce(pre, 0) then o.precio end)
    returning id into v_id;
    if coalesce(o.stock, 0) > 0 and not coalesce(o.sin_limite, false) then
      insert into stock_movimientos (empresa_id, variante_id, deposito_id, cantidad, tipo, motivo, nota)
      values (e, v_id, dep, o.stock, 'ajuste', 'Alta desde la web', 'Prenda nueva en Tienda Nube: toma el stock que se cargó en la web');
      st := st + o.stock;
    end if;
    insert into canal_items (empresa_id, conexion_id, producto_ext, variante_ext, nombre, valores, sku, talle_canal, color_canal, precio, precio_promo, stock, stock_acordado, publicado, variante_id, cruce, actualizado)
    values (e, cx, p_pub, o.opcion_ext, pb.nombre, array_to_string(o.valores, ' / '), o.sku, case when con_talle then o.talle end, case when con_color then o.color end,
            o.precio, o.oferta, o.stock, case when coalesce(o.sin_limite, false) then null else coalesce(o.stock, 0) end, pb.visible and o.visible, v_id, 'manual', now())
    on conflict (conexion_id, variante_ext) do update set variante_id = excluded.variante_id, cruce = 'manual', stock_acordado = excluded.stock_acordado, actualizado = now();
    n := n + 1;
  end loop;
  return jsonb_build_object('ok', true, 'codigo', cod, 'producto_id', pid, 'nombre', pb.nombre, 'familia', fam, 'variantes', n, 'stock', st);
end $$;

-- ---------- los SKU que hay que escribir en la web (los lee tn-push) ----------
create or replace function canal_sku_pendientes(p_conexion uuid, p_limite int default 40) returns table (id bigint, producto_ext text, variante_ext text, sku text, codigo text)
language sql stable security definer set search_path = public as $$
  select ci.id, ci.producto_ext, ci.variante_ext, v.sku, p.codigo
  from canal_items ci join variantes v on v.id = ci.variante_id join productos p on p.id = v.producto_id
  where ci.conexion_id = p_conexion and p.sku_por_variante and v.sku is not null and ci.sku is distinct from v.sku
  order by ci.id limit p_limite
$$;
revoke all on function canal_sku_pendientes(uuid, int) from public, anon, authenticated;
revoke all on function canal_alta_publicacion(text, text) from public, anon;
grant execute on function canal_alta_publicacion(text, text) to authenticated;
