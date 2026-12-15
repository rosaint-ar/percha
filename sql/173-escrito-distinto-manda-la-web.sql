-- 173 · «escrito distinto»: manda la web (Diego 15/12: «de esas 50 que siguen con problemas, debería mandar la web, corrijamos todo»)
-- Quedaban 50 avisos en 7 prendas donde la web y Percha están armadas distinto:
--  · Publicaciones que en la web son una prenda aparte y en Percha eran un color «inventado» dentro de otra
--    (MARTHA s/ coleta, CIELO c/ cobre y c/ crema, EMMA SOFT DELUXE, MARTHA SOFT II y SKIP, PANTUFLÓN CAPIBARA):
--    cada una pasa a ser su prenda en Percha con el color como lo escribe la web. El talle·color se MUEVE (mismo id): lleva
--    su stock, movimientos, ventas, compras, ofertas, EAN y la conexión con la web. CAPIBARA vuelve a su código 910109 (estaba apagado).
--    SKU nuevo = MODELO-COLOR-TALLE (sku_variante); el EAN no cambia. La web recibe el SKU nuevo (se suman a sku_piloto).
--  · Packs CATHERINE: en la web cada color tiene «XS al M» y «M al XL» y en Percha un solo stock sin talle → el que había pasa a
--    «XS al M» y se crea «M al XL» (todo en 0). Se crea apagado, se conecta y recién ahí se prende (si no, se encola para publicar).
-- Disparadores cuidados: renombrar en la web (se apaga: el nombre ya es el de la web), publicar (variante nueva sin conexión),
-- sobrante (no queda ningún «sin talle» al lado de uno con talle), publicar al reactivar 910109 (todo ya conectado).
begin;
do $$
declare
  e uuid := '82c05bbf-e63e-4d25-a762-6f1ee6d27f43'; cx uuid := '6ecb8eee-1108-463b-a6e4-8161815c730c';
  m record; x record; src productos%rowtype; pid uuid; vid uuid; t_xs uuid; t_ml uuid; movidas uuid[] := '{}'; nuevos text[] := '{}';
begin
  perform set_config('percha.cat_sync', '1', true);
  for m in select * from (values
      ('200122', 'Blanco s/ coleta',    'Blanco',        '200802', 'CONJUNTO «MARTHA» S/ COLETA'),
      ('200155', 'Rosa viejo c/ cobre', 'Rosa viejo',    '200803', 'CONJUNTO «CIELO» C/ COBRE'),
      ('200155', 'Rosa viejo c/ crema', 'Rosa viejo',    '200804', 'CONJUNTO «CIELO» C/ CREMA'),
      ('200201', 'Aqua Deluxe',         'Aqua',          '200805', 'CONJUNTO «EMMA SOFT DELUXE»'),
      ('200201', 'Negro Deluxe',        'Negro',         '200805', 'CONJUNTO «EMMA SOFT DELUXE»'),
      ('200201', 'Blanco Deluxe',       'Blanco Deluxe', '200805', 'CONJUNTO «EMMA SOFT DELUXE»'),
      ('200204', 'Aqua II',             'Aqua',          '200806', 'CONJUNTO «MARTHA SOFT» II'),
      ('200204', 'Gris Skip',           'Gris',          '200807', 'CONJUNTO «MARTHA SOFT» SKIP'),
      ('910103', 'Capibara Camel',      'Camel',         '910109', 'PANTUFLÓN «CAPIBARA»'),
      ('910103', 'Capibara Marrón oscuro', 'Marrón oscuro', '910109', 'PANTUFLÓN «CAPIBARA»')) t(de, color_de, color_a, a, nombre)
  loop
    select * into src from productos where empresa_id = e and codigo = m.de;
    select id into pid from productos where empresa_id = e and codigo = m.a;
    if pid is null then
      insert into productos (empresa_id, codigo, nombre, descripcion, categoria_id, proveedor_id, costo, precio, tipo, tiene_variantes, activo, es_generico,
                             temporada_id, marca_id, publicar_web, costo_envio, categorias_web, web_por_color, sku_por_variante)
      values (e, m.a, m.nombre, src.descripcion, src.categoria_id, src.proveedor_id, src.costo, src.precio, src.tipo, true, true, false,
              src.temporada_id, src.marca_id, src.publicar_web, src.costo_envio, src.categorias_web, src.web_por_color, false) returning id into pid;
    elsif not (select activo from productos where id = pid) then   -- 910109 CAPIBARA: vuelve con los datos del modelo de donde sale
      update productos set nombre = m.nombre, categoria_id = src.categoria_id, costo = src.costo, precio = src.precio, publicar_web = src.publicar_web,
             categorias_web = src.categorias_web, web_por_color = src.web_por_color, tiene_variantes = true where id = pid;
    end if;
    if not (m.a = any(nuevos)) then nuevos := nuevos || m.a; end if;
    for x in select v.id, v.talle_id from variantes v join atributos c on c.id = v.color_id where v.producto_id = src.id and c.nombre = m.color_de loop
      update variantes set producto_id = pid,
             color_id = (select id from atributos where empresa_id = e and tipo = 'color' and nombre = m.color_a order by orden limit 1)
       where id = x.id;
      movidas := movidas || x.id;
    end loop;
  end loop;
  if cardinality(movidas) <> 42 then raise exception 'Esperaba 42 talle·color y moví %', cardinality(movidas); end if;
  update variantes set sku = sku_variante(producto_id, talle_id, color_id) where id = any(movidas) and sku is not null;   -- primero se liberan
  update venta_lineas   l set producto_id = v.producto_id from variantes v where v.id = l.variante_id and v.id = any(movidas);
  update compra_lineas  l set producto_id = v.producto_id from variantes v where v.id = l.variante_id and v.id = any(movidas);
  update pedidos_clientas l set producto_id = v.producto_id from variantes v where v.id = l.variante_id and v.id = any(movidas);
  update rebaja_precios l set producto_id = v.producto_id from variantes v where v.id = l.variante_id and v.id = any(movidas);
  update productos set activo = true where empresa_id = e and codigo = '910109' and not activo;

  -- packs CATHERINE: «XS al M» + «M al XL» por color
  select id into t_xs from atributos where empresa_id = e and tipo = 'talle' and codigo = 'XSALM';
  select id into t_ml from atributos where empresa_id = e and tipo = 'talle' and codigo = 'MALXL';
  for x in select v.id, v.producto_id, v.color_id from variantes v join productos p on p.id = v.producto_id
           where p.empresa_id = e and p.codigo in ('100502', '100507') and v.activa and v.talle_id is null and v.color_id is not null loop
    if coalesce((select sum(cantidad) from stock where variante_id = x.id), 0) <> 0 then raise exception 'Un pack tiene stock: no sigo'; end if;
    update variantes set talle_id = t_xs where id = x.id;
    update variantes set sku = sku_variante(x.producto_id, t_xs, x.color_id) where id = x.id;
    insert into variantes (empresa_id, producto_id, talle_id, color_id, sku, activa) values (e, x.producto_id, t_ml, x.color_id, sku_variante(x.producto_id, t_ml, x.color_id), false) returning id into vid;
    update canal_items ci set variante_id = vid, cruce = 'manual' from maestro_opciones o
     where ci.conexion_id = cx and ci.variante_id = x.id and o.opcion_ext = ci.variante_ext and o.talle ilike 'M al XL%';
    if not exists (select 1 from canal_items where variante_id = vid) then raise exception 'No encontré la opción «M al XL» de un pack'; end if;
    update variantes set activa = true where id = vid;
    movidas := movidas || x.id || vid;
  end loop;
  update productos set tiene_variantes = true where empresa_id = e and codigo in ('100502', '100507');
  -- el nombre ya es el de la web: que no se intente renombrar nada allá
  update canal_items set renombrar = false, renombrar_talle = false, renombrar_color = false where variante_id = any(movidas) and renombrar;
  -- la web recibe el SKU nuevo de estas prendas
  update conexiones set config = jsonb_set(config, '{sku_piloto}', coalesce(config->'sku_piloto', '[]'::jsonb) || to_jsonb(nuevos || array['100502', '100507']))
   where id = cx;
  raise notice 'movidas %, prendas %', cardinality(movidas), nuevos;
end $$;
commit;
