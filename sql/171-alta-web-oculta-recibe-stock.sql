-- 171 · 15/12 · Las prendas dadas de alta desde la web se crean OCULTAS (sin fotos) y Emi les carga el stock en Tienda Nube.
-- tn-push no lee ni manda stock a lo oculto (pensado para publicaciones viejas o pausadas), salvo canal_items.de_percha
-- (sql/140, el mismo caso cuando Percha creaba las publicaciones). Ahora: todo talle·color conectado a una prenda con
-- SKU por talle·color (alta desde la web, sql/166) queda de_percha → su stock va y viene aunque la publicación esté oculta.
begin;
create or replace function public.canal_items_de_percha_alta_web() returns trigger
language plpgsql set search_path to 'public' as $$
begin
  if new.variante_id is not null and not coalesce(new.de_percha, false)
     and exists (select 1 from variantes v join productos p on p.id = v.producto_id where v.id = new.variante_id and p.sku_por_variante) then
    new.de_percha := true;
  end if;
  return new;
end $$;
drop trigger if exists trg_de_percha_alta_web on canal_items;
create trigger trg_de_percha_alta_web before insert or update of variante_id on canal_items
  for each row execute function canal_items_de_percha_alta_web();
-- las 27 de hoy
update canal_items ci set de_percha = true
from variantes v join productos p on p.id = v.producto_id
where v.id = ci.variante_id and p.sku_por_variante and not ci.de_percha;
commit;
