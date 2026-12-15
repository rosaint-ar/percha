-- 174 · La migración de SKU no le quita lugar al stock: cada SKU escrito dispara un aviso de Tienda Nube que vuelve a llamar a tn-push,
-- así que las vueltas se multiplicaban y Tienda Nube empezó a responder 429 (demasiados pedidos), demorando el stock.
-- Ahora los SKU de la migración (no las altas desde la web) se escriben como mucho una tanda cada ~55 s, y nunca si una vuelta
-- de los últimos 55 s quedó frenada por la web.
create or replace function public.canal_sku_pendientes(p_conexion uuid, p_limite integer default 40)
 returns table(id bigint, producto_ext text, variante_ext text, sku text, codigo text)
 language sql stable security definer set search_path to 'public' as $$
  with cfg as (select coalesce(config->>'sku_variantes', 'no') modo, coalesce(config->'sku_piloto', '[]'::jsonb) piloto from conexiones where id = p_conexion),
  pausa as (select exists (select 1 from fn_corridas f where f.funcion = 'tn-push' and f.conexion_id = p_conexion and f.inicio > now() - interval '55 seconds'
                           and (coalesce((f.resumen->'skus'->>'escritos')::int, 0) > 0 or f.resumen->>'frenado' = 'true' or f.resumen->'skus'->'errores' @> '[]'::jsonb and jsonb_array_length(f.resumen->'skus'->'errores') > 0)) si)
  select ci.id, ci.producto_ext, ci.variante_ext, v.sku, p.codigo
  from canal_items ci join variantes v on v.id = ci.variante_id join productos p on p.id = v.producto_id cross join cfg cross join pausa
  where ci.conexion_id = p_conexion and coalesce(btrim(v.sku), '') <> '' and ci.sku is distinct from v.sku
    and (p.sku_por_variante
         or (not pausa.si and not p.es_generico and p.tipo = 'prenda' and v.sku !~* '-SD$' and v.sku like p.codigo || '-%' and (cfg.modo = 'todos' or cfg.piloto ? p.codigo)))
  order by p.sku_por_variante desc, ci.producto_ext, ci.id
  limit case when exists (select 1 from canal_items c2 join variantes v2 on v2.id = c2.variante_id join productos p2 on p2.id = v2.producto_id
                          where c2.conexion_id = p_conexion and p2.sku_por_variante and c2.sku is distinct from v2.sku) then p_limite else least(p_limite, 25) end
$$;
