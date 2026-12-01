-- 155 · Los cambios de talle o color de Percha van a la web (21/11/2026, Diego: "¿por qué no envía los cambios de talle?
-- …audita todo el mecanismo").
-- Lo que pasaba (KATIE / LOVE / FUNNY, 21/11): al sumar «Único (XS al XL)» a una prenda «sin talle», Percha creaba variantes
-- NUEVAS y apagaba las viejas. En la web eso se traducía en BORRAR las opciones viejas («Rojo / Único», con su foto) y crear
-- otras nuevas («Rojo / Único (XS al XL)», ocultas y sin foto). La que tenía stock (Blanco) quedaba con el nombre viejo, y
-- ningún cambio de nombre de talle viajaba nunca a la web (solo había un botón manual para colores en Revisión).
-- Ahora:
--  · canal_items.renombrar: una opción de la web que tiene que tomar el talle/color que hoy tiene Percha. La marcan:
--      - cambiarle el talle o el color a un talle·color conectado (ficha, Revisión, «Talles y colores»);
--      - pasar la conexión de un «sin talle» que sobra a su talle (sql/154).
--    tn-publicar (cada minuto) le cambia el valor a ESA opción en su publicación: conserva foto, stock, ventas y posición.
--    Si ya hay otra opción con ese nombre, no toca nada y deja el motivo en canal_items.renombrar_error.
--  · el «sin talle» que sobra con varias tallas nuevas del mismo color le pasa la conexión a la primera talla (por orden),
--    en vez de quedar colgado (y que la web termine borrando esa opción).

alter table canal_items add column if not exists renombrar boolean not null default false;
alter table canal_items add column if not exists renombrar_error text;
create index if not exists canal_items_renombrar on canal_items (conexion_id) where renombrar;

-- cambiarle el talle o el color a un talle·color conectado → su opción de la web se renombra
create or replace function trg_variante_renombrar_canal() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.talle_id is distinct from old.talle_id or new.color_id is distinct from old.color_id then
    update canal_items set renombrar = true, renombrar_error = null where variante_id = new.id;
  end if;
  return new;
end $$;
drop trigger if exists trg_variante_renombrar_canal on variantes;
create trigger trg_variante_renombrar_canal after update of talle_id, color_id on variantes
  for each row execute function trg_variante_renombrar_canal();

-- destino del «sin talle»: la primera talla (por orden) del mismo color que todavía no está en la web.
-- «sin color»: solo si hay un único color posible (los colores no tienen un orden que permita elegir).
create or replace function variante_sobrante_destino(p_variante uuid) returns uuid
language sql stable security definer set search_path = public as $$
  with v as (select * from variantes where id = p_variante),
  t as (
    select o.id from variantes o join v on o.producto_id = v.producto_id and o.id <> v.id and o.activa
    left join atributos a on a.id = o.talle_id
    where v.talle_id is null and o.talle_id is not null and o.color_id is not distinct from v.color_id
      and not exists (select 1 from canal_items ci where ci.variante_id = o.id)
    order by a.orden nulls last, a.nombre limit 1),
  c as (
    select o.id from variantes o join v on o.producto_id = v.producto_id and o.id <> v.id and o.activa
    where v.talle_id is not null and v.color_id is null and o.talle_id = v.talle_id and o.color_id is not null
      and not exists (select 1 from canal_items ci where ci.variante_id = o.id))
  select coalesce((select id from t), case when (select count(*) from c) = 1 then (select id from c) end);
$$;

-- pasar la conexión ahora también marca el renombre (la opción de la web toma el talle del destino)
create or replace function variante_sobrante_cerrar(p_variante uuid, p_dest uuid, p_nota text) returns int
language plpgsql security definer set search_path = public as $$
declare e uuid; n int := 0;
begin
  select empresa_id into e from variantes where id = p_variante;
  if p_dest is not null then
    update canal_items set variante_id = p_dest, cruce = 'manual', renombrar = true, renombrar_error = null where variante_id = p_variante;
    get diagnostics n = row_count;
    if n > 0 then
      -- se movió el stock a mano en el local: vale el local (no se pregunta «¿qué vale?»)
      update canal_items set stock_a_decidir = false where variante_id = p_dest and stock_a_decidir;
      update canal_cola set estado = 'hecho', hecho = now(), error = 'pasó a otro talle·color' where variante_id = p_variante and estado = 'pendiente';
      perform encolar_canal(e, p_dest);
    end if;
  end if;
  -- apagada, no borrada: sus ventas y movimientos quedan (como al destildar en «Talles y colores»)
  update variantes set activa = false, chequear = coalesce(chequear, p_nota) where id = p_variante and activa;
  return n;
end $$;
revoke execute on function variante_sobrante_cerrar(uuid, uuid, text) from public, anon, authenticated;
