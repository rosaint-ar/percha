-- 157 · TIENDA NUBE MANDA EL CATÁLOGO (01/12/2026, Diego: "Tienda Nube manda, los productos se actualizan o agregan allí y se
-- cruzan con el código en Percha… Percha solo debe vender"). Decisiones de Diego: el STOCK lo sigue mandando Percha (tn-push);
-- todo lo demás (nombres, talles, colores, precios, ofertas, fotos, categorías) viene de la web y en la ficha de Percha queda
-- bloqueado.
-- PASO 1 (este archivo): Percha deja de escribir el catálogo en Tienda Nube, para siempre. Se DESACTIVAN (no se borran:
-- `enable trigger` las vuelve a prender) las reglas automáticas que generaban trabajo hacia la web o cambiaban la estructura
-- de Percha por su cuenta:
--   productos:  trg_producto_a_publicar (subir prenda nueva), productos_categorias_web (mandar categorías)
--   variantes:  trg_variante_a_publicar (subir talle·color nuevo), trg_variante_renombrar_canal (renombrar en la web),
--               trg_zz_sobrante («sin talle» que sobra), variantes_canal_al_modelo (mover conexiones solo)
--   stock_movimientos: trg_zz_sobrante
-- Quedan prendidas las del stock (Percha manda): trg_stock_a_canal, trg_fallas_a_canal, trg_variante_apagada_a_canal,
-- trg_producto_activo_a_canal, productos_preventa_encolar, trg_cruce_a_canal.
alter table productos disable trigger trg_producto_a_publicar;
alter table productos disable trigger productos_categorias_web;
alter table variantes disable trigger trg_variante_a_publicar;
alter table variantes disable trigger trg_variante_renombrar_canal;
alter table variantes disable trigger trg_zz_sobrante;
alter table variantes disable trigger variantes_canal_al_modelo;
alter table stock_movimientos disable trigger trg_zz_sobrante;

-- el stock que entra ya no pide publicar nada (vuelve a ser solo «avisar el stock», como antes de sql/156)
create or replace function trg_encolar_stock() returns trigger
language plpgsql security definer set search_path = public as $$
begin perform encolar_canal(new.empresa_id, new.variante_id); return new; end $$;

-- la conexión: no publica, no sube fotos, no pone códigos ni precios en la web (solo el stock)
update conexiones set empujar_precios = false,
  config = coalesce(config, '{}'::jsonb) || '{"publicar_nuevos": false, "fotos_desde_percha": false, "codigos_percha": false, "tienda_nube_manda": true}'::jsonb
where id = '6ecb8eee-1108-463b-a6e4-8161815c730c';
-- lo que quedó en las colas de publicar / renombrar no se manda nunca
update canal_publicar set estado = 'omitido', error = 'Tienda Nube manda el catálogo (sql/157)', actualizado = now() where estado in ('pendiente', 'error');
update canal_items set renombrar = false, renombrar_talle = false, renombrar_color = false where renombrar;
-- los procesos que escribían el catálogo en la web quedan apagados
select cron.alter_job(jobid, active := false) from cron.job where jobname in ('percha_tn_publicar', 'percha_tn_precios', 'percha_tn_codigos', 'percha_avisos_web');
