-- 160 · Pantallas de «Tienda Nube manda» (01/12/2026):
--  · oferta_web_en_local(prenda, sí/no): el interruptor de la ficha «la oferta de la web vale también en el local». Pasa las
--    filas de la prenda entre «Ofertas · solo web» (la caja no la toma) y «Ofertas · local y web». Las próximas lecturas de la
--    web respetan dónde quedó (sql/159).
--  · pendientes_resumen: suma «web para revisar» (alertas abiertas importantes de web_alertas, solo administración).
create or replace function oferta_web_en_local(p_producto uuid, p_si boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare e uuid; de uuid; a uuid; n int;
begin
  select empresa_id into e from productos where id = p_producto;
  if e is null or not es_admin(e) then raise exception 'Solo administración'; end if;
  select id into de from promociones where empresa_id = e and nombre = case when p_si then 'Ofertas · solo web' else 'Ofertas · local y web' end;
  select id into a from promociones where empresa_id = e and nombre = case when p_si then 'Ofertas · local y web' else 'Ofertas · solo web' end;
  if de is null or a is null then raise exception 'Faltan las promociones de ofertas'; end if;
  insert into rebaja_precios (empresa_id, promocion_id, producto_id, variante_id, precio)
  select e, a, producto_id, variante_id, precio from rebaja_precios where promocion_id = de and producto_id = p_producto and precio is not null
  on conflict (promocion_id, producto_id, coalesce(variante_id, '00000000-0000-0000-0000-000000000000'::uuid)) do update set precio = excluded.precio;
  get diagnostics n = row_count;
  delete from rebaja_precios where promocion_id = de and producto_id = p_producto;
  return jsonb_build_object('ok', true, 'pasadas', n);
end $$;
grant execute on function oferta_web_en_local(uuid, boolean) to authenticated;

-- dónde está la oferta de una prenda: 'local' (local y web), 'web' (solo web) o null (sin oferta)
create or replace function oferta_web_donde(p_producto uuid) returns text
language sql stable security definer set search_path = public as $$
  select case when exists (select 1 from rebaja_precios rp join promociones p on p.id = rp.promocion_id where rp.producto_id = p_producto and p.nombre = 'Ofertas · local y web' and rp.precio is not null) then 'local'
              when exists (select 1 from rebaja_precios rp join promociones p on p.id = rp.promocion_id where rp.producto_id = p_producto and p.nombre = 'Ofertas · solo web' and rp.precio is not null) then 'web' end
$$;
grant execute on function oferta_web_donde(uuid) to authenticated;

create or replace function pendientes_resumen(e uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when not es_miembro(e) or rol_en(e) = 'visor' then jsonb_build_object('total', 0) else (
    with d as (select coalesce(sum(pendiente), 0) u, count(*) n from v_pendientes_definir where empresa_id = e),
         r as (select count(distinct variante_id) n from stock_revisar where empresa_id = e and resuelto is null),
         c as (select count(*) n from recuentos where empresa_id = e and estado = 'abierto'),
         w as (select case when es_admin(e) then count(*) else 0 end n from web_alertas where empresa_id = e and estado = 'abierta' and prioridad <= 2)
    select jsonb_build_object('definir', d.n, 'definir_unidades', d.u, 'revisar', r.n, 'recuentos', c.n, 'web', w.n, 'total', d.n + r.n + c.n + w.n) from d, r, c, w) end
$$;

-- una alerta que se arregló con un botón (conectar, crear, decidir stock): queda «resuelta»; si en la próxima lectura de la web
-- el problema sigue, vuelve a abrirse sola (a diferencia de «Ya lo revisé», que no vuelve a avisar lo mismo)
create or replace function web_alerta_resolver(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  update web_alertas set estado = 'resuelta', cerrada = now(), cerrada_por = auth.uid() where id = p_id and es_admin(empresa_id);
end $$;
grant execute on function web_alerta_resolver(bigint) to authenticated;
