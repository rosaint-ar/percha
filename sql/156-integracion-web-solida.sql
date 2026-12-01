-- 156 · Integración Percha ↔ Tienda Nube sólida (21/11/2026, Diego: "audita toda la integración… no es aplicar correcciones
-- todo el tiempo, es solucionarlo completo"). Sale de la auditoría con 3 agentes (stock y pedidos / catálogo / robustez).
-- Reglas que quedan:
--  1) En la web no se borra nada solo: apagar en Percha = stock 0 y opción oculta (canal_items.oculta_por_percha). Al
--     prenderla de nuevo vuelve a verse. (tn-push)
--  2) Una opción conectada queda conectada: la lectura de la web no la cambia sola; si encuentra otra mejor, la propone
--     (canal_items.sugerida_variante_id). Cada cambio de conexión queda en canal_items_historial.
--  3) Nombres: qué talle/color es, manda Percha; cómo se escribe, la web. Se renombra solo lo que cambió (renombrar_talle /
--     renombrar_color) y nunca si el de la web ya es equivalente (tn-publicar).
--  4) Una corrida por vez por función y conexión (func_candados) y la cola de stock se TOMA (estado «procesando»): un
--     movimiento que entra mientras se manda crea su propia fila y no se pierde.
--  5) Los packs/boxes se avisan cuando cambia cualquier prenda que usan (por producto o por filtro, no solo por variante).
--  6) Un control cada hora (canal_reconciliar) encola lo que no coincide, sin esperar a que pase algo; reabre lo trabado.
--  7) Todo queda anotado (fn_corridas) y se ve en Conexiones › Salud de la web (v_salud_web).

-- ===================== candados =====================
create table if not exists func_candados (clave text primary key, hasta timestamptz not null, tomado timestamptz not null default now());
alter table func_candados enable row level security;
create or replace function candado_tomar(p_clave text, p_segundos int) returns boolean
language plpgsql security definer set search_path = public as $$
begin
  insert into func_candados (clave, hasta, tomado) values (p_clave, now() + make_interval(secs => p_segundos), now())
  on conflict (clave) do update set hasta = excluded.hasta, tomado = now() where func_candados.hasta < now();
  return found;
end $$;
create or replace function candado_soltar(p_clave text) returns void
language sql security definer set search_path = public as $$ delete from func_candados where clave = p_clave $$;
revoke execute on function candado_tomar(text, int) from public, anon, authenticated;
revoke execute on function candado_soltar(text) from public, anon, authenticated;

-- ===================== cola de stock: se toma =====================
alter table canal_cola drop constraint if exists canal_cola_estado_check;
alter table canal_cola add constraint canal_cola_estado_check check (estado = any (array['pendiente', 'procesando', 'hecho', 'error']));
alter table canal_cola add column if not exists tomado timestamptz;
alter table canal_cola add column if not exists reabierta int not null default 0;
create or replace function canal_cola_tomar(p_conexion uuid, p_n int) returns setof canal_cola
language sql security definer set search_path = public as $$
  update canal_cola set estado = 'procesando', tomado = now()
  where id in (select id from canal_cola
               where conexion_id = p_conexion and intentos < 5
                 and (estado = 'pendiente' or (estado = 'procesando' and tomado < now() - interval '10 minutes'))
               order by id limit p_n for update skip locked)
  returning *;
$$;
revoke execute on function canal_cola_tomar(uuid, int) from public, anon, authenticated;

-- ===================== packs: se avisan por producto y por filtro =====================
create or replace function encolar_canal(e uuid, v uuid) returns void
language plpgsql security definer set search_path = public as $$
declare prod uuid;
begin
  -- la variante misma, en todos los canales donde está cruzada
  insert into canal_cola (empresa_id, conexion_id, variante_id)
  select e, ci.conexion_id, v from canal_items ci join conexiones c on c.id = ci.conexion_id
  where ci.variante_id = v and c.estado = 'activa' and c.empresa_id = e
    and not exists (select 1 from canal_cola q where q.conexion_id = ci.conexion_id and q.variante_id = v and q.estado = 'pendiente')
  group by ci.conexion_id;
  -- y los kits que la usan: por variante exacta, por producto («cualquier talle·color») o por filtro
  select producto_id into prod from variantes where id = v;
  insert into canal_cola (empresa_id, conexion_id, variante_id)
  select e, ci.conexion_id, kv.id
  from producto_componentes pc join variantes kv on kv.producto_id = pc.producto_id
  join canal_items ci on ci.variante_id = kv.id join conexiones c on c.id = ci.conexion_id
  where c.estado = 'activa' and c.empresa_id = e
    and (pc.variante_id = v
         or pc.componente_producto_id = prod
         or (pc.filtro is not null and ((pc.filtro->>'defecto_producto_id')::uuid = prod or prod in (select filtro_productos(e, pc.filtro)))))
    and not exists (select 1 from canal_cola q where q.conexion_id = ci.conexion_id and q.variante_id = kv.id and q.estado = 'pendiente')
  group by ci.conexion_id, kv.id;
end $$;

-- prender o apagar un talle·color, o una prenda entera → su opción de la web se actualiza (oculta y en 0, o visible otra vez)
create or replace function trg_variante_apagada_a_canal() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if old.activa is distinct from new.activa and exists (select 1 from canal_items where variante_id = new.id) then perform encolar_canal(new.empresa_id, new.id); end if;
  return new;
end $$;
create or replace function trg_producto_activo_a_canal() returns trigger
language plpgsql security definer set search_path = public as $$
declare x uuid;
begin
  if old.activo is distinct from new.activo then
    for x in select distinct v.id from variantes v join canal_items ci on ci.variante_id = v.id where v.producto_id = new.id loop
      perform encolar_canal(new.empresa_id, x);
    end loop;
  end if;
  return new;
end $$;
drop trigger if exists trg_producto_activo_a_canal on productos;
create trigger trg_producto_activo_a_canal after update of activo on productos for each row execute function trg_producto_activo_a_canal();

-- entra stock a un talle·color activo de una prenda que ya está en la web y que nunca se publicó → se publica
create or replace function trg_encolar_stock() returns trigger
language plpgsql security definer set search_path = public as $$
declare pid uuid;
begin
  perform encolar_canal(new.empresa_id, new.variante_id);
  if new.cantidad > 0 and not exists (select 1 from canal_items where variante_id = new.variante_id) then
    select v.producto_id into pid from variantes v where v.id = new.variante_id and v.activa;
    if pid is not null and exists (select 1 from canal_items ci join variantes o on o.id = ci.variante_id where o.producto_id = pid) then
      perform encolar_publicar(pid, new.variante_id);
    end if;
  end if;
  return new;
end $$;

-- ===================== conexiones: fijas, con historial y propuestas =====================
alter table canal_items add column if not exists oculta_por_percha boolean not null default false;
-- sin clave foránea: una segunda relación canal_items→variantes rompe los «variantes!inner(...)» de PostgREST (pasó el 21/11 10:36)
alter table canal_items add column if not exists sugerida_variante_id uuid;
alter table canal_items add column if not exists renombrar_talle boolean not null default false;
alter table canal_items add column if not exists renombrar_color boolean not null default false;
alter table canal_items add column if not exists renombrar_intentos int not null default 0;
create table if not exists canal_items_historial (
  id bigserial primary key, conexion_id uuid, canal_item_id bigint, producto_ext text, variante_ext text, valores text,
  antes uuid, despues uuid, que text not null, quien text, cuando timestamptz not null default now());
create index if not exists canal_items_historial_ext on canal_items_historial (variante_ext, cuando desc);
alter table canal_items_historial enable row level security;
drop policy if exists canal_items_historial_ver on canal_items_historial;
create policy canal_items_historial_ver on canal_items_historial for select using (exists (select 1 from conexiones c where c.id = conexion_id and es_miembro(c.empresa_id)));
grant select on canal_items_historial to authenticated;
create or replace function trg_canal_items_historial() returns trigger
language plpgsql security definer set search_path = public as $$
declare q text := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb->>'sub', nullif(current_setting('request.jwt.claims', true), '')::jsonb->>'role', current_user);
begin
  if tg_op = 'DELETE' then
    insert into canal_items_historial (conexion_id, canal_item_id, producto_ext, variante_ext, valores, antes, despues, que, quien)
    values (old.conexion_id, old.id, old.producto_ext, old.variante_ext, old.valores, old.variante_id, null, 'ya no está en la web', q);
    return old;
  end if;
  if new.variante_id is distinct from old.variante_id then
    insert into canal_items_historial (conexion_id, canal_item_id, producto_ext, variante_ext, valores, antes, despues, que, quien)
    values (new.conexion_id, new.id, new.producto_ext, new.variante_ext, new.valores, old.variante_id, new.variante_id, 'conexión cambiada', q);
  end if;
  return new;
end $$;
drop trigger if exists trg_canal_items_historial on canal_items;
create trigger trg_canal_items_historial after update of variante_id or delete on canal_items for each row execute function trg_canal_items_historial();

-- ===================== nombres: se renombra solo lo que cambió =====================
create or replace function trg_variante_renombrar_canal() returns trigger
language plpgsql security definer set search_path = public as $$
declare t boolean := new.talle_id is distinct from old.talle_id; c boolean := new.color_id is distinct from old.color_id;
begin
  if t or c then
    update canal_items set renombrar = true, renombrar_error = null, renombrar_intentos = 0,
      renombrar_talle = renombrar_talle or t, renombrar_color = renombrar_color or c
    where variante_id = new.id;
  end if;
  return new;
end $$;

-- ===================== el «sin talle» que sobra, sin adivinar =====================
-- talle de la web comparable con el de Percha (la misma idea que talleClave de _shared/tn.ts)
create or replace function talle_clave(t text) returns text language sql immutable as $$
  select case when lower(unaccent_simple(btrim(coalesce(t, '')))) ~ '^(unico|unica|talle unico)$' then ''
    else regexp_replace(replace(replace(replace(regexp_replace(regexp_replace(lower(unaccent_simple(coalesce(t, ''))), '\s*-\s*', ' al ', 'g'), '\s+a\s+', ' al ', 'g'),
      'xxxxl', '4xl'), 'xxxl', '3xl'), 'xxl', '2xl'), '[^a-z0-9]', '', 'g') end
$$;
-- destino de UNA opción de la web conectada al sobrante: el talle (mismo color) cuyo nombre coincide con el de la opción;
-- si el sobrante tiene una sola opción y ninguna coincide, el primer talle por orden (la opción se renombra a ese talle).
-- «sin color»: el color cuyo nombre coincide, o el único posible.
create or replace function variante_sobrante_destino_item(p_variante uuid, p_item bigint) returns uuid
language sql stable security definer set search_path = public as $$
  with v as (select * from variantes where id = p_variante),
  it as (select * from canal_items where id = p_item),
  n as (select count(*) k from canal_items where variante_id = p_variante),
  cand as (
    select o.id, a.nombre tn, a.orden tor, b.nombre cn from variantes o join v on o.producto_id = v.producto_id and o.id <> v.id and o.activa
    left join atributos a on a.id = o.talle_id left join atributos b on b.id = o.color_id
    where not exists (select 1 from canal_items ci where ci.variante_id = o.id)
      and ((v.talle_id is null and o.talle_id is not null and o.color_id is not distinct from v.color_id)
        or (v.talle_id is not null and v.color_id is null and o.talle_id = v.talle_id and o.color_id is not null)))
  select coalesce(
    (select c.id from cand c, v, it where v.talle_id is null and talle_clave(c.tn) <> '' and talle_clave(c.tn) = talle_clave(it.talle_canal) limit 1),
    (select c.id from cand c, v, it where v.talle_id is not null and lower(unaccent_simple(c.cn)) = lower(unaccent_simple(it.color_canal)) limit 1),
    (select c.id from cand c, v where v.talle_id is null and (select k from n) = 1 order by c.tor nulls last, c.tn limit 1),
    (select case when count(*) = 1 then min(c.id::text)::uuid end from cand c, v where v.talle_id is not null and (select k from n) = 1));
$$;
-- (compatibilidad con 154/155: el destino de la única opción)
create or replace function variante_sobrante_destino(p_variante uuid) returns uuid
language sql stable security definer set search_path = public as $$
  select variante_sobrante_destino_item(p_variante, (select min(id) from canal_items where variante_id = p_variante));
$$;
-- cada opción va a su destino (o se queda, y al apagarse el sobrante queda oculta y en 0 en la web: no se borra)
create or replace function variante_sobrante_cerrar(p_variante uuid, p_dest uuid, p_nota text) returns int
language plpgsql security definer set search_path = public as $$
declare e uuid; n int := 0; it record; d uuid; vt uuid; vc uuid;
begin
  select empresa_id, talle_id, color_id into e, vt, vc from variantes where id = p_variante;
  for it in select id from canal_items where variante_id = p_variante order by id loop
    d := coalesce(variante_sobrante_destino_item(p_variante, it.id), case when n = 0 then p_dest end);
    if d is null or exists (select 1 from canal_items where variante_id = d) then continue; end if;
    update canal_items set variante_id = d, cruce = 'manual', renombrar = true, renombrar_error = null, renombrar_intentos = 0,
      renombrar_talle = (select talle_id from variantes where id = d) is distinct from vt,
      renombrar_color = (select color_id from variantes where id = d) is distinct from vc,
      stock_a_decidir = false
    where id = it.id;
    perform encolar_canal(e, d); n := n + 1;
  end loop;
  update canal_cola set estado = 'hecho', hecho = now(), error = 'pasó a otro talle·color'
    where variante_id = p_variante and estado = 'pendiente' and not exists (select 1 from canal_items where variante_id = p_variante);
  update variantes set activa = false, chequear = coalesce(chequear, p_nota) where id = p_variante and activa;
  return n;
end $$;
revoke execute on function variante_sobrante_cerrar(uuid, uuid, text) from public, anon, authenticated;
-- automático: ahora también con varias opciones o sin destino (apagar ya no borra en la web: la deja oculta y en 0).
-- No corre dentro de funciones que mueven stock de a pasos (separar color, fusionar): percha.sin_sobrante = '1'.
create or replace function variante_sobrante_auto(p_variante uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v variantes%rowtype; p productos%rowtype;
begin
  if coalesce(current_setting('percha.sin_sobrante', true), '') = '1' then return; end if;
  select * into v from variantes where id = p_variante;
  if v.id is null or not v.activa or (v.talle_id is not null and v.color_id is not null) or coalesce(v.fallas, 0) > 0 then return; end if;
  if v.talle_id is null and v.color_id is null then return; end if;   -- la única de un artículo sin talles ni colores no sobra
  select * into p from productos where id = v.producto_id;
  if p.tipo <> 'prenda' or p.es_generico then return; end if;
  if coalesce((select sum(cantidad) from stock where variante_id = v.id), 0) <> 0 then return; end if;
  if exists (select 1 from producto_componentes where variante_id = v.id) then return; end if;
  if not exists (select 1 from variantes o where o.producto_id = v.producto_id and o.id <> v.id and o.activa
                 and ((v.talle_id is null and o.talle_id is not null and o.color_id is not distinct from v.color_id)
                   or (v.color_id is null and o.color_id is not null and o.talle_id is not distinct from v.talle_id))) then return; end if;
  perform variante_sobrante_cerrar(v.id, null, 'Sobraba: ya tiene su talle');
end $$;
revoke execute on function variante_sobrante_auto(uuid) from public, anon, authenticated;
-- botón «Quitar»: ahora la web queda oculta (no se borra)
create or replace function variante_quitar(p_variante uuid, p_simular boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v variantes%rowtype; st numeric; web int; dnom text; pasan int := 0; it record; d uuid;
begin
  select * into v from variantes where id = p_variante;
  if v.id is null then raise exception 'No se encontró ese talle·color'; end if;
  if not es_miembro(v.empresa_id) or rol_en(v.empresa_id) not in ('duenio', 'admin') then raise exception 'Solo administración saca talles o colores'; end if;
  if not v.activa then return jsonb_build_object('ok', true, 'nada', true); end if;
  st := coalesce((select sum(cantidad) from stock where variante_id = p_variante), 0);
  if st <> 0 then raise exception 'Tiene stock (%): primero pasalo al talle·color que corresponde', st; end if;
  if coalesce(v.fallas, 0) > 0 then raise exception 'Tiene prendas con falla anotadas'; end if;
  if exists (select 1 from producto_componentes where variante_id = p_variante) then raise exception 'Es parte de un kit: primero cambialo en el kit'; end if;
  web := (select count(*) from canal_items where variante_id = p_variante);
  for it in select id from canal_items where variante_id = p_variante loop
    d := variante_sobrante_destino_item(p_variante, it.id);
    if d is not null then pasan := pasan + 1; if dnom is null then select concat_ws(' · ', t.nombre, c.nombre) into dnom from variantes x left join atributos t on t.id = x.talle_id left join atributos c on c.id = x.color_id where x.id = d; end if; end if;
  end loop;
  if not p_simular then perform variante_sobrante_cerrar(p_variante, null, 'Quitado a mano'); end if;
  return jsonb_build_object('ok', true, 'web', web, 'pasa_a', dnom, 'pasan', pasan, 'quedan_ocultas', web - pasan);
end $$;
grant execute on function variante_quitar(uuid, boolean) to authenticated;
-- las funciones que mueven stock de a pasos no disparan el cierre automático a la mitad
create or replace function trg_sobrante_por_movimiento() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.cantidad < 0 then perform variante_sobrante_auto(new.variante_id); end if;
  return new;
end $$;
do $$
declare f text;
begin
  -- separar color y fusionar variantes: marcan la transacción para que el cierre automático no corra a mitad de camino
  foreach f in array array['canal_separar_color(bigint,text)', 'variante_fusionar(uuid,uuid)'] loop
    execute (select regexp_replace(pg_get_functiondef(f::regprocedure), E'\nbegin\n', E'\nbegin\n  perform set_config(''percha.sin_sobrante'', ''1'', true);\n'));
  end loop;
end $$;

-- ===================== control cada hora =====================
-- encola lo que en la web no coincide con Percha (la web se acaba de releer), lo oculto por Percha que hay que mostrar, y
-- todos los packs visibles; reabre lo que quedó en error (hasta un día).
create or replace function canal_reconciliar(p_conexion uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare e uuid; n int := 0; r int := 0; x uuid;
begin
  select empresa_id into e from conexiones where id = p_conexion;
  for x in
    select distinct ci.variante_id from canal_items ci join variantes v on v.id = ci.variante_id join productos p on p.id = v.producto_id
    where ci.conexion_id = p_conexion and ci.stock is not null and (ci.publicado or ci.de_percha) and not p.es_generico and coalesce(v.sku, '') !~* '-SD$'
      and (p.tipo = 'kit'
        or ci.oculta_por_percha <> not (v.activa and p.activo)   -- (un pack se encola siempre: se calcula con sus prendas)
        or (not (v.activa and p.activo) and ci.stock <> 0)
        or ((v.activa and p.activo) and not exists (select 1 from canal_items o where o.variante_id = ci.variante_id and o.id <> ci.id)
            and ci.stock <> greatest(0, floor(coalesce((select sum(s.cantidad) from stock s where s.variante_id = v.id), 0) - coalesce(v.fallas, 0) + coalesce(p.preventa_cupo, 0)))))
  loop perform encolar_canal(e, x); n := n + 1; end loop;
  update canal_cola set estado = 'pendiente', intentos = 0, reabierta = reabierta + 1, error = 'reabierta: ' || coalesce(error, '')
    where conexion_id = p_conexion and estado = 'error' and reabierta < 24 and coalesce(hecho, creado) < now() - interval '1 hour';
  get diagnostics r = row_count;
  return jsonb_build_object('encoladas', n, 'reabiertas', r);
end $$;
revoke execute on function canal_reconciliar(uuid) from public, anon, authenticated;

-- ===================== registro de corridas y salud =====================
create table if not exists fn_corridas (
  id bigserial primary key, funcion text not null, conexion_id uuid, inicio timestamptz not null, fin timestamptz not null default now(),
  ok boolean not null, errores int not null default 0, resumen jsonb);
create index if not exists fn_corridas_fn on fn_corridas (funcion, fin desc);
alter table fn_corridas enable row level security;
drop policy if exists fn_corridas_ver on fn_corridas;
create policy fn_corridas_ver on fn_corridas for select using (conexion_id is null or exists (select 1 from conexiones c where c.id = conexion_id and es_miembro(c.empresa_id)));
grant select on fn_corridas to authenticated;
create table if not exists canal_avisos_recibidos (conexion_id uuid not null, dia date not null, n int not null default 0, ultimo timestamptz, primary key (conexion_id, dia));
alter table canal_avisos_recibidos enable row level security;
create or replace function canal_aviso_contar(p_conexion uuid) returns void
language sql security definer set search_path = public as $$
  insert into canal_avisos_recibidos (conexion_id, dia, n, ultimo) values (p_conexion, current_date, 1, now())
  on conflict (conexion_id, dia) do update set n = canal_avisos_recibidos.n + 1, ultimo = now();
$$;
revoke execute on function canal_aviso_contar(uuid) from public, anon, authenticated;

-- la salud, para la pantalla (solo administración de la empresa)
create or replace function salud_web(e uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare cx conexiones%rowtype; r jsonb;
begin
  if not es_admin(e) then raise exception 'Solo administración'; end if;
  select * into cx from conexiones where empresa_id = e and canal = 'tiendanube' order by creada limit 1;
  if cx.id is null then return jsonb_build_object('conexion', null); end if;
  select jsonb_build_object(
    'conexion', jsonb_build_object('estado', cx.estado, 'ultimo_error', cx.ultimo_error, 'ultima_sync', cx.ultima_sync, 'ultima_sync_pedidos', cx.ultima_sync_pedidos, 'ultimo_refresco_web', cx.ultimo_refresco_web, 'empujar_stock', cx.empujar_stock),
    'funciones', (select coalesce(jsonb_agg(f order by f->>'funcion'), '[]') from (
        select jsonb_build_object('funcion', funcion, 'ultima', max(fin), 'ultima_ok', max(fin) filter (where ok),
          'corridas_24h', count(*), 'con_error_24h', count(*) filter (where not ok), 'errores_24h', coalesce(sum(errores), 0),
          'ultimo_error', (select resumen from fn_corridas z where z.funcion = fc.funcion and (z.conexion_id = cx.id or z.conexion_id is null) and not z.ok order by fin desc limit 1)) f
        from fn_corridas fc where (conexion_id = cx.id or conexion_id is null) and fin > now() - interval '24 hours' group by funcion) s),
    'cola_stock', jsonb_build_object(
        'pendientes', (select count(*) from canal_cola where conexion_id = cx.id and estado in ('pendiente', 'procesando')),
        'atrasadas', (select count(*) from canal_cola where conexion_id = cx.id and estado in ('pendiente', 'procesando') and creado < now() - interval '10 minutes'),
        'en_error', (select count(*) from canal_cola where conexion_id = cx.id and estado = 'error'),
        'errores', (select coalesce(jsonb_agg(jsonb_build_object('prenda', p.nombre, 'talle_color', concat_ws(' · ', t.nombre, c.nombre), 'error', q.error, 'desde', q.creado)), '[]')
                    from (select * from canal_cola where conexion_id = cx.id and estado = 'error' order by creado desc limit 20) q
                    left join variantes v on v.id = q.variante_id left join productos p on p.id = v.producto_id left join atributos t on t.id = v.talle_id left join atributos c on c.id = v.color_id)),
    'publicar', jsonb_build_object(
        'pendientes', (select count(*) from canal_publicar where empresa_id = e and estado = 'pendiente'),
        'esperando', (select coalesce(jsonb_agg(jsonb_build_object('prenda', p.nombre, 'motivo', q.error)), '[]') from canal_publicar q join productos p on p.id = q.producto_id where q.empresa_id = e and q.estado = 'pendiente' and q.error is not null),
        'en_error', (select coalesce(jsonb_agg(jsonb_build_object('prenda', p.nombre, 'error', q.error)), '[]') from canal_publicar q join productos p on p.id = q.producto_id where q.empresa_id = e and q.estado = 'error')),
    'nombres', jsonb_build_object(
        'pendientes', (select count(*) from canal_items where conexion_id = cx.id and renombrar),
        'con_aviso', (select coalesce(jsonb_agg(jsonb_build_object('opcion', nombre || ' [' || coalesce(valores, '') || ']', 'aviso', renombrar_error)), '[]') from canal_items where conexion_id = cx.id and renombrar_error is not null)),
    'conexiones', jsonb_build_object(
        'propuestas', (select count(*) from canal_items where conexion_id = cx.id and sugerida_variante_id is not null),
        'ocultas_por_percha', (select count(*) from canal_items where conexion_id = cx.id and oculta_por_percha),
        'cambios_7d', (select count(*) from canal_items_historial where conexion_id = cx.id and cuando > now() - interval '7 days')),
    'avisos_web', jsonb_build_object(
        'hoy', (select coalesce(sum(n), 0) from canal_avisos_recibidos where conexion_id = cx.id and dia = current_date),
        'ultimo', (select max(ultimo) from canal_avisos_recibidos where conexion_id = cx.id),
        'registro', (select resumen from fn_corridas where funcion = 'avisos-web' and conexion_id = cx.id order by fin desc limit 1))
  ) into r;
  return r;
end $$;
grant execute on function salud_web(uuid) to authenticated;

-- ===================== crons: escalonados, avisos de la web verificados cada día, limpieza =====================
do $$
begin
  perform cron.alter_job((select jobid from cron.job where jobname = 'percha_tn_precios'), schedule := '5,15,25,35,45,55 * * * *');
  perform cron.alter_job((select jobid from cron.job where jobname = 'percha_tn_codigos'), schedule := '8,38 * * * *');
  perform cron.alter_job((select jobid from cron.job where jobname = 'percha_limpieza'), command :=
    'delete from canal_cola where estado = ''hecho'' and hecho < now() - interval ''30 days''; delete from cron.job_run_details where end_time < now() - interval ''7 days''; delete from fn_corridas where fin < now() - interval ''14 days''; delete from canal_items_historial where cuando < now() - interval ''180 days''; delete from canal_avisos_recibidos where dia < current_date - 60');
end $$;
create or replace function cron_avisos_web() returns void
language plpgsql security definer set search_path = public as $$
declare k text;
begin
  select valor into k from app_config where clave = 'cron_key';
  perform net.http_post(url := 'https://ooqcdpxehcehuofolefq.supabase.co/functions/v1/tn-publicar',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-key', coalesce(k, '')),
    body := '{"avisos":"registrar"}'::jsonb, timeout_milliseconds := 55000);
end $$;
select cron.unschedule('percha_avisos_web') where exists (select 1 from cron.job where jobname = 'percha_avisos_web');
select cron.schedule('percha_avisos_web', '40 10 * * *', 'select cron_avisos_web()');
