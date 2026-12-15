// Leer el catálogo de Tienda Nube y cruzarlo con Percha (13/11/2026: una sola lógica para el botón «Sincronizar» de
// Conexiones —tn-sync— y la lectura automática cada 30 min —tn-sincronizar—; antes eran dos copias y el botón usaba la vieja).
// Cruce: el SKU/MPN de Tienda Nube es el código del producto en Percha; dentro del producto, el talle y el color se
// emparejan por nombre (sin acentos, mayúsculas ni signos). Lo que no cruza queda marcado para resolver a mano.
// También: categorías de la web (sql/144) y las FOTOS de todas las publicaciones (la web manda, _shared/fotos.ts).
import { clienteTN, es, norm, talleClave, primeraImagen } from "./tn.ts";
import { fotosDesdeLaWeb } from "./fotos.ts";

// el nombre como conjunto de palabras (sin acentos, sin importar el orden; XXXL = 3XL): «LESS «ROUSE» REGULABLE ALGODÓN» es la
// misma prenda que «LESS «ROUSE» ALGODÓN REGULABLE» (16/11: por el orden distinto, ROUSE quedó atada al código general y la
// venta #84 del local no bajó la web)
const VACIAS = new Set(["de", "la", "el", "y", "con", "c"]);
export const nombreClave = (s: unknown) => [...new Set(String(s ?? "").split(/[^\p{L}\p{N}]+/u).map(norm).filter((w) => w && !VACIAS.has(w)))].sort().join(" ");

export async function sincronizarCatalogo(admin: any, cx: any, token: string, op: { simular?: boolean } = {}): Promise<any> {
  // ---- catálogo de Percha para cruzar ----
  const e = cx.empresa_id;
  const pag = async (tabla: string, sel: string, filtro: (q: any) => any) => { let desde = 0, todo: any[] = []; while (true) { const { data, error } = await filtro(admin.from(tabla).select(sel)).order("id").range(desde, desde + 999); if (error) throw error; todo = todo.concat(data || []); if (!data || data.length < 1000) break; desde += 1000; } return todo; };
  const productos = await pag("productos", "id,codigo,nombre,tiene_variantes,es_generico,activo", (q: any) => q.eq("empresa_id", e));
  // los modelos por nombre: para no cruzar con un código general (BOMBIS «VARIAS», MEDIAS VARIAS) lo que ya existe como modelo
  const porNombre = new Map<string, any>();   // si dos prendas tienen las mismas palabras, ninguna (no se adivina)
  for (const p of productos.filter((p: any) => !p.es_generico && p.activo)) { const k = nombreClave(p.nombre); porNombre.set(k, porNombre.has(k) ? null : p); }
  const porNombreDe = (nombre: string) => porNombre.get(nombreClave(nombre)) || (colorDelNombre(nombre) ? porNombre.get(nombreClave(nombre.slice(0, nombre.lastIndexOf(colorDelNombre(nombre))))) : null) || null;
  const variantes = await pag("variantes", "id,producto_id,sku,ean,talle_id,color_id", (q: any) => q.eq("empresa_id", e).eq("activa", true));
  const atributos = await pag("atributos", "id,tipo,codigo,nombre", (q: any) => q.eq("empresa_id", e));
  const porCodigo = new Map(productos.map((p: any) => [norm(p.codigo), p]));
  // 172 (15/12): el SKU de la web es el del talle·color de Percha (100373-SAL) y el MPN el código del modelo (100373): se busca la
  // prenda por el SKU como código, por el SKU de un talle·color y por el MPN, en ese orden
  const porSkuVar = new Map<string, any>();
  const deCodigo = (v: any) => { if (!v) return undefined; const s = norm(v.sku || ""), m = norm(v.mpn || ""); return (s && (porCodigo.get(s) || porSkuVar.get(s))) || (m && porCodigo.get(m)) || undefined; };
  const attr = new Map(atributos.map((a: any) => [a.id, a]));
  const varsPorProducto = new Map<string, any[]>(); variantes.forEach((v: any) => { const l = varsPorProducto.get(v.producto_id) || []; l.push(v); varsPorProducto.set(v.producto_id, l); });
  const porEan = new Map(variantes.filter((v: any) => v.ean).map((v: any) => [norm(v.ean), v]));
  const prodPorId = new Map(productos.map((p: any) => [p.id, p]));
  variantes.forEach((v: any) => { const p: any = prodPorId.get(v.producto_id), k = norm(v.sku || ""); if (p && !p.es_generico && k && k !== norm(p.codigo) && !porSkuVar.has(k)) porSkuVar.set(k, p); });
  // puntaje de coincidencia entre un valor del canal y un atributo de Percha: exacto > exacto por código > contiene
  const puntaje = (a: any, valor: string) => {
    if (!a) return 0; const v = norm(valor); if (!v) return 0;
    const n = norm(a.nombre), c = norm(a.codigo);
    if (n === v || c === v) return 3;
    const sinParen = norm(String(valor).replace(/\(.*?\)/g, "")); if (sinParen && (n === sinParen || c === sinParen)) return 2;
    if (n.length >= 2 && (n.includes(v) || v.includes(n))) return 1;
    return 0;
  };
  const colorDelNombre = (nombre: string) => { const m = /»\s*(.+)$/.exec(nombre || ""); return m ? m[1].trim() : ""; };
  // Un BOX/COMBO/PACK del canal nunca se cruza solo con un producto suelto de Percha (comparten SKU pero no son lo mismo)
  const esCombo = (nombre: string) => /\b(box|combo|pack|kit|set)\b/i.test(nombre || "");
  // (el nombre NO se compara: en el canal los nombres son comerciales y cambian; manda el SKU, y lo que no corresponda se corrige a mano)
  const nombresProd = new Map(productos.map((p: any) => [p.id, p.nombre]));

  // ---- traer todo el catálogo del canal ----
  const lecturaInicio = new Date().toISOString();
  const { headers, base } = clienteTN(cx.externo_id, token);
  const crudos: any[] = [];   // lo leído de la web (para las fotos)
  const items: any[] = []; let page = 1, totalCanal = 0;
  const catsDe = new Map<string, { pub: boolean; ids: number[] }>();   // categorías de cada publicación (sql/144)
  while (page <= 50) {
    const r = await fetch(`${base}/products?per_page=200&page=${page}&fields=id,name,handle,published,attributes,variants,images,canonical_url,categories`, { headers });
    if (r.status === 404) break;
    // solo un acceso rechazado (401: la app se desconectó) apaga la conexión (21/11: el 403 es pasajero); un error pasajero (429, 5xx) no frena el stock, los pedidos ni los precios
    if (!r.ok) { const t = await r.text(); await admin.from("conexiones").update({ ultimo_error: `Tienda Nube ${r.status}: ${t.slice(0, 200)}`, ...(r.status === 401 ? { estado: "error" } : {}) }).eq("id", cx.id); return { error: `Tienda Nube respondió ${r.status}`, status: 502 }; }
    const prods = await r.json(); if (!Array.isArray(prods) || !prods.length) break;
    totalCanal += prods.length; crudos.push(...prods.map((p: any) => ({ id: p.id, published: p.published, images: p.images, variants: (p.variants || []).map((v: any) => ({ id: v.id, image_id: v.image_id })) })));
    for (const p of prods) {
      catsDe.set(String(p.id), { pub: !!p.published, ids: (p.categories || []).map((c: any) => Number(c.id)) });
      const attrs: string[] = (p.attributes || []).map((a: any) => es(a));
      const img = primeraImagen(p);   // la primera según el orden de la web
      const prodPercha = deCodigo(p.variants?.[0]);
      for (const v of p.variants || []) {
        const vals: string[] = (v.values || []).map((x: any) => es(x));
        const valoresPorAttr: Record<string, string> = {}; attrs.forEach((a, i) => { valoresPorAttr[norm(a)] = vals[i] || ""; });
        const talleTN = valoresPorAttr["talle"] ?? valoresPorAttr["talla"] ?? valoresPorAttr["tamano"] ?? "";
        const colorTN = valoresPorAttr["color"] ?? valoresPorAttr["estampa"] ?? "";
        // cruce
        let variante_id: string | null = null, cruce = "ninguno";
        let prodV = deCodigo(v) || prodPercha;
        // el SKU es el de un código general (Emi carga muchos modelos con el mismo código): si el modelo existe en Percha
        // con el mismo nombre, se cruza con el modelo; si no, queda en el código general (y al venderse pide elegir el modelo)
        if (prodV && prodV.es_generico) prodV = porNombreDe(es(p.name)) || prodV;
        if (!prodV) prodV = porNombreDe(es(p.name));   // código que Percha no conoce: por el nombre
        if (prodV && esCombo(es(p.name)) !== esCombo(nombresProd.get(prodV.id) || "")) prodV = null;
        if (v.barcode && porEan.has(norm(v.barcode))) { variante_id = porEan.get(norm(v.barcode)).id; cruce = "barcode"; }
        else if (prodV) {
          const vs = varsPorProducto.get(prodV.id) || [];
          if (vs.length === 1 && !vs[0].talle_id && !vs[0].color_id) { variante_id = vs[0].id; cruce = "sku"; }
          else {
            // en Tienda Nube el color suele ir en el nombre del producto ("CONJUNTO «ALEXA» LAVANDA"), no en la variante
            const colorBuscado = colorTN || colorDelNombre(es(p.name));
            const puntuados = vs.map((x: any) => {
              const t = x.talle_id ? attr.get(x.talle_id) : null, c = x.color_id ? attr.get(x.color_id) : null;
              // «Único» solo = sin talle; «Único (S al 2XL)» es un talle (antes «Único…» nunca cruzaba solo)
              const pt = talleClave(talleTN) ? (t && talleClave(t.nombre) === talleClave(talleTN) ? 3 : puntaje(t, talleTN)) : (!t || !talleClave(t.nombre) ? 3 : 0);   // «Único» en la web = sin talle o el talle «Único» de Percha
              const pc = colorBuscado ? puntaje(c, colorBuscado) : (c ? 0 : 3);
              return { x, p: pt && pc ? pt + pc : 0 };
            }).filter((s) => s.p > 0).sort((a, b) => b.p - a.p);
            if (puntuados.length && (puntuados.length === 1 || puntuados[0].p > puntuados[1].p)) { variante_id = puntuados[0].x.id; cruce = "sku"; }
          }
        }
        items.push({ empresa_id: e, conexion_id: cx.id, producto_ext: String(p.id), variante_ext: String(v.id), nombre: es(p.name), valores: vals.join(" / "), sku: v.sku || null, barcode: v.barcode || null, mpn: v.mpn || null,
          talle_canal: talleTN || null, color_canal: colorTN || colorDelNombre(es(p.name)) || null,
          precio: v.price != null ? +v.price : null, precio_promo: v.promotional_price != null ? +v.promotional_price : null, stock: v.stock_management === false ? null : (v.stock != null ? +v.stock : null),
          publicado: !!p.published, url: p.canonical_url || null, imagen: img, variante_id, cruce, actualizado: new Date().toISOString() });
      }
    }
    if (prods.length < 200) break; page++;
  }
  // 21/11 · CONEXIONES FIJAS: una opción que ya está conectada (a mano o sola) no cambia sola. Si el cruce automático de hoy
  // encuentra otra prenda, queda como PROPUESTA (sugerida_variante_id) para aceptarla en Revisión. Antes se recalculaba cada
  // 30 min y un cambio de nombre en la web o en Percha podía mover una opción a otro talle sin que nadie se enterara.
  // Las desconectadas a mano (manual sin prenda) también quedan así.
  const inicioSync = new Date(Date.now() - 60000).toISOString();
  const previos = await pag("canal_items", "id,variante_ext,variante_id,cruce,nombre,valores,sku,barcode,mpn,talle_canal,color_canal,precio,precio_promo,stock,publicado,url,imagen,actualizado,sugerida_variante_id", (q: any) => q.eq("conexion_id", cx.id));   // de a 1000
  const prev = new Map((previos || []).map((m: any) => [String(m.variante_ext), m]));
  items.forEach((it) => {
    const ex: any = prev.get(String(it.variante_ext)); it.sugerida_variante_id = null;
    // 01/12 (sql/159): las conexiones NUEVAS las hace solo tn_a_percha (reglas de Diego, con alertas). Acá una opción nueva o sin
    // conectar queda sin conectar; lo que el cruce automático encontraría queda como propuesta.
    if (!ex || (!ex.variante_id && ex.cruce !== "manual")) { if (it.variante_id) it.sugerida_variante_id = it.variante_id; it.variante_id = null; it.cruce = "ninguno"; return; }
    const hoy = it.variante_id;
    it.variante_id = ex.variante_id; it.cruce = ex.cruce;
    if (ex.variante_id && hoy && hoy !== ex.variante_id) it.sugerida_variante_id = hoy;
  });
  // simular: qué conexiones cambiarían, sin escribir nada
  if (op.simular) {
    const hoy = await pag("canal_items", "variante_ext,variante_id,publicado,stock", (q: any) => q.eq("conexion_id", cx.id));
    const antesDe = new Map(hoy.map((h: any) => [String(h.variante_ext), h.variante_id]));
    const nomVar = new Map<string, string>(); const vIds = new Set<string>();
    items.forEach((it) => { const a = antesDe.get(String(it.variante_ext)); if ((a || null) !== (it.variante_id || null)) { if (a) vIds.add(a); if (it.variante_id) vIds.add(it.variante_id); } });
    const ids = [...vIds];
    for (let i = 0; i < ids.length; i += 200) { const { data } = await admin.from("v_variantes").select("id,producto_nombre,color_nombre,talle_nombre,stock").in("id", ids.slice(i, i + 200)); (data || []).forEach((v: any) => nomVar.set(v.id, [v.producto_nombre, v.color_nombre, v.talle_nombre].filter(Boolean).join(" ") + " (Percha " + (+v.stock || 0) + ")")); }
    const cambios = items.filter((it) => (antesDe.get(String(it.variante_ext)) || null) !== (it.variante_id || null))
      .map((it) => ({ web: it.nombre + " [" + it.valores + "]" + (it.publicado ? "" : " (oculta)") + " web " + (it.stock ?? "-"), antes: nomVar.get(antesDe.get(String(it.variante_ext))) || "sin conectar", despues: nomVar.get(it.variante_id) || "sin conectar" }));
    return { ok: true, simular: true, productos: totalCanal, variantes: items.length, cambios, propuestas: items.filter((it) => it.sugerida_variante_id).length };
  }
  // las que estaban ocultas y ahora se ven: que reciban el stock de Percha (antes se perdía si esta lectura llegaba primero)
  const antes = await pag("canal_items", "variante_ext,publicado", (q: any) => q.eq("conexion_id", cx.id).eq("publicado", false));
  const ocultasAntes = new Set(antes.map((a: any) => String(a.variante_ext)));
  const aMostrar = items.filter((it) => it.publicado && it.variante_id && ocultasAntes.has(String(it.variante_ext)));
  // guardar SOLO lo que cambió (21/11: antes se reescribían las 4.340 filas cada 30 min) y nunca lo que se tocó mientras se
  // leía la web (un renombre o un envío de stock recién hecho: lo leído ya es viejo)
  const CAMPOS = ["nombre", "valores", "sku", "barcode", "mpn", "talle_canal", "color_canal", "precio", "precio_promo", "stock", "publicado", "url", "imagen", "variante_id", "cruce", "sugerida_variante_id"];
  const igual = (a: any, b: any) => (a == null && b == null) || (typeof a === "number" || typeof b === "number" ? +a === +b : String(a) === String(b));
  const aGuardar = items.filter((it) => { const ex: any = prev.get(String(it.variante_ext)); if (!ex) return true; if (ex.actualizado && new Date(ex.actualizado).getTime() >= new Date(lecturaInicio).getTime()) return false; return CAMPOS.some((k) => !igual(it[k], ex[k])); });
  for (let i = 0; i < aGuardar.length; i += 500) {
    const { error } = await admin.from("canal_items").upsert(aGuardar.slice(i, i + 500), { onConflict: "conexion_id,variante_ext" });
    if (error) return { error: "No se pudo guardar: " + error.message, status: 500 };
  }
  // borrar lo que ya no está en el canal
  const vivos = items.map((i) => i.variante_ext);
  // todas (no solo las primeras 1000) y solo las que no se tocaron durante esta lectura (las recién publicadas no se borran)
  if (vivos.length) { const setVivos = new Set(vivos); const todos = await pag("canal_items", "id,variante_ext,actualizado", (q: any) => q.eq("conexion_id", cx.id).order("id")); const muertos = todos.filter((t: any) => !setVivos.has(t.variante_ext) && (!t.actualizado || t.actualizado < inicioSync)).map((t: any) => t.id); for (let i = 0; i < muertos.length; i += 300) await admin.from("canal_items").delete().in("id", muertos.slice(i, i + 300)); }
  // ---- categorías de la web (sql/144): el árbol de la tienda y las de cada prenda ----
  let categorias_actualizadas = 0;
  try {
    const arbol: any[] = [];
    for (let pg = 1; pg <= 5; pg++) { const r = await fetch(`${base}/categories?fields=id,name,parent&per_page=200&page=${pg}`, { headers }); if (!r.ok) break; const l = await r.json(); if (!Array.isArray(l) || !l.length) break; arbol.push(...l); if (l.length < 200) break; }
    if (arbol.length) {
      const porId = new Map(arbol.map((c: any) => [Number(c.id), c]));
      const ruta = (c: any): string => { const p = c.parent ? porId.get(Number(c.parent)) : null; return (p ? ruta(p) + " › " : "") + es(c.name).trim(); };
      await admin.from("canal_categorias").upsert(arbol.map((c: any, i: number) => ({ conexion_id: cx.id, empresa_id: e, ext_id: Number(c.id), nombre: es(c.name).trim(), padre: c.parent ? Number(c.parent) : null, orden: i, ruta: ruta(c), actualizado: new Date().toISOString() })), { onConflict: "conexion_id,ext_id" });
      const ids = arbol.map((c: any) => Number(c.id));
      await admin.from("canal_categorias").delete().eq("conexion_id", cx.id).not("ext_id", "in", `(${ids.join(",")})`);
      // «Nuevos Ingresos» la maneja Percha sola (30 días): no es una categoría de la prenda
      const nuevos = new Set(arbol.filter((c: any) => /nuevos ingresos/i.test(es(c.name))).map((c: any) => Number(c.id)));
      const prodDeVar = new Map(variantes.map((v: any) => [v.id, v.producto_id]));
      const genericos = new Set(productos.filter((p: any) => p.es_generico).map((p: any) => p.id));
      const pubsDe = new Map<string, Set<string>>();
      items.forEach((it) => { const pid = it.variante_id && prodDeVar.get(it.variante_id); if (!pid || genericos.has(pid)) return; if (!pubsDe.has(pid)) pubsDe.set(pid, new Set()); pubsDe.get(pid)!.add(it.producto_ext); });
      const lote: any[] = [];
      for (const [pid, pes] of pubsDe) {
        const info = [...pes].map((pe) => catsDe.get(pe)).filter(Boolean) as { pub: boolean; ids: number[] }[];
        const usar = info.some((x) => x.pub) ? info.filter((x) => x.pub) : info;   // las visibles mandan (las ocultas viejas no)
        const cats = [...new Set(usar.flatMap((x) => x.ids).filter((id) => !nuevos.has(id)))].sort((a, b) => a - b);
        lote.push({ producto_id: pid, cats });
      }
      for (let i = 0; i < lote.length; i += 300) { const { data } = await admin.rpc("canal_categorias_a_percha", { p: lote.slice(i, i + 300) }); categorias_actualizadas += Number(data) || 0; }
    }
  } catch (_) { /* las categorías no frenan la sincronización */ }
  for (const it of aMostrar) await admin.rpc("encolar_canal", { e, v: it.variante_id });
  // lo que está en una publicación visible SÍ está en la web: «En la web: Sí» (16/11: ROUSE y 61 más estaban «solo local»
  // estando en la web; así un color nuevo de esa prenda no iba a la web)
  { const prodDeV = new Map(variantes.map((v: any) => [v.id, v.producto_id])); const genericos = new Set(productos.filter((p: any) => p.es_generico).map((p: any) => p.id));
    const enWeb = [...new Set(items.filter((it) => it.publicado && it.variante_id).map((it) => prodDeV.get(it.variante_id)).filter((pid: any) => pid && !genericos.has(pid)))];
    for (let i = 0; i < enWeb.length; i += 200) await admin.from("productos").update({ publicar_web: true }).in("id", enWeb.slice(i, i + 200)).eq("publicar_web", false); }
  // ---- fotos: la web manda (todas las publicaciones: también limpia lo que ya no corresponde) ----
  let fotos: any = null;
  try { fotos = await fotosDesdeLaWeb(admin, cx, crudos, { completo: true, visibilidad: false }); await admin.from("conexiones").update({ ultima_sync_fotos: new Date().toISOString() }).eq("id", cx.id); }
  catch (err) { fotos = { error: String((err as Error)?.message || err).slice(0, 200) }; }
  await admin.from("conexiones").update({ ultima_sync: new Date().toISOString(), ultimo_error: null, estado: "activa" }).eq("id", cx.id);
  const cruzados = items.filter((i) => i.variante_id).length;
  return { ok: true, productos: totalCanal, variantes: items.length, guardadas: aGuardar.length, cruzados, sin_cruzar: items.length - cruzados, propuestas: items.filter((it) => it.sugerida_variante_id).length, mostradas: aMostrar.length, categorias_actualizadas, fotos };
}
