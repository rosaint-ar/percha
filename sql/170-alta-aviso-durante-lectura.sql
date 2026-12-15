-- 170 · Un aviso de prenda nueva que llega MIENTRAS se lee la web (la lectura en curso puede no verla) también dispara la lectura siguiente enseguida: se compara con el INICIO de la última lectura, no con su fin.
CREATE OR REPLACE FUNCTION public.tn_lectura_auto()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
  if l.id is null or (l.estado = 'listo' and l.fin < now() - interval '30 minutes')
     -- 166: una prenda NUEVA en la web (aviso al instante de Tienda Nube) → se lee enseguida, así aparece en Percha en minutos
     or (l.estado = 'listo' and l.fin < now() - interval '2 minutes' and exists (select 1 from canal_cambios_web w where w.conexion_id = cx and w.recibido > l.inicio
           and not exists (select 1 from canal_items ci where ci.conexion_id = cx and ci.producto_ext = w.producto_ext and ci.variante_id is not null))) or (l.estado = 'error' and l.fin < now() - interval '5 minutes') then
    insert into maestro_lecturas (empresa_id, conexion_id) values (e, cx) returning id into nid;
    perform maestro_pedir_pagina(nid);
    return jsonb_build_object('lectura_nueva', nid);
  end if;
  return jsonb_build_object('esperando', true);
end $function$;
