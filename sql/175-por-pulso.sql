-- 175 · POR PULSO (17/12, Diego: «que cuando hay un cambio mande la info, sin que tengan que correr cronos… no se puede escapar nada»)
-- Supabase bloqueó el proyecto por pasarse de la cuota de tráfico (exceed_egress_quota). El gasto no era el reloj sino que cada
-- vuelta leía mucho aunque no hubiera nada que hacer. Ahora:
--  · tn-push: el reloj (cada minuto, adentro de la base, sin tráfico) PREGUNTA si hay trabajo y solo entonces llama a la función.
--    Hay trabajo si: (a) hay algo en la cola (ventas, remitos, ajustes, avisos de Tienda Nube, lo que la web frenó con 429, lo
--    tomado y no cerrado hace 10 min) · (b) hay SKU para escribir · (c) un cambio hecho en la web cumplió los 15 minutos de
--    confirmación (se vuelve a encolar, como mucho una vez cada 15 min por talle·color) · (d) toca el control completo de cada
--    hora (red de seguridad: relee la web, encola lo que no coincide y reabre lo que quedó en error).
--    Los avisos de Tienda Nube y la caja siguen llamando a tn-push al instante, como siempre.
--  · tn-pedidos: los pedidos entran al instante por el aviso de Tienda Nube; el reloj queda cada 10 min como red de seguridad
--    (lee desde la última vez con 2 h de margen: si se pierde un aviso, el pedido entra igual).
--  · tn-sincronizar (fotos, categorías, propuestas): cada 3 horas. Nombres, precios, talles y ofertas los trae tn_lectura_auto,
--    que corre adentro de la base (sin este tráfico) cada 30 minutos.
create or replace function public.tn_push_trabajo(p_conexion uuid)
 returns text language plpgsql security definer set search_path to 'public' as $$
declare cx conexiones%rowtype; e uuid; x record; n int := 0;
begin
  select * into cx from conexiones where id = p_conexion; e := cx.empresa_id;
  -- (c) cambios de la web que ya cumplieron los 15 minutos: se vuelven a encolar para confirmarlos
  for x in select distinct ci.variante_id from canal_items ci
           where ci.conexion_id = p_conexion and ci.variante_id is not null and ci.web_cambio_visto is not null and ci.web_cambio_visto < now() - interval '15 minutes'
             and not exists (select 1 from canal_cola q where q.conexion_id = p_conexion and q.variante_id = ci.variante_id and (q.estado in ('pendiente', 'procesando') or q.creado > now() - interval '15 minutes'))
  loop perform encolar_canal(e, x.variante_id); n := n + 1; end loop;
  if exists (select 1 from canal_cola where conexion_id = p_conexion and intentos < 5
             and (estado = 'pendiente' or (estado = 'procesando' and tomado < now() - interval '10 minutes'))) then
    return case when n > 0 then 'confirmar cambios de la web' else 'cola' end;
  end if;
  if exists (select 1 from canal_sku_pendientes(p_conexion, 1)) then return 'sku'; end if;
  if cx.ultimo_refresco_web is null or cx.ultimo_refresco_web < now() - interval '60 minutes' then return 'control de cada hora'; end if;
  return null;
end $$;

create or replace function public.tn_push_cron()
 returns text language plpgsql security definer set search_path to 'public' as $$
declare c record; m text;
begin
  for c in select id from conexiones where estado = 'activa' and canal = 'tiendanube' loop
    m := tn_push_trabajo(c.id);
    if m is not null then perform cron_llamar('tn-push'); return m; end if;   -- una llamada procesa todas las conexiones
  end loop;
  return null;
end $$;
revoke all on function public.tn_push_trabajo(uuid) from public, anon, authenticated;
revoke all on function public.tn_push_cron() from public, anon, authenticated;

select cron.alter_job((select jobid from cron.job where jobname = 'percha_tn_push'), command := 'select tn_push_cron()');
select cron.alter_job((select jobid from cron.job where jobname = 'percha_tn_pedidos'), schedule := '*/10 * * * *');
select cron.alter_job((select jobid from cron.job where jobname = 'percha_tn_sincronizar'), schedule := '20 */3 * * *');
