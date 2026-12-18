// tn-push · empuja a Tienda Nube el stock de Percha de lo que quedó en la cola (canal_cola).
// Lo llama el navegador después de vender/ajustar (fire-and-forget) y el cron cada minuto.
// Auth: sesión de un miembro de la empresa  o  header x-cron-key = secreto CRON_KEY.
// Kits (box/pack): cada opción del pack en la web recibe lo que se puede armar con sus componentes. Regla (21/11, Diego):
//   el pack se arma con prendas del MISMO TALLE y colores mezclados; si la opción de la web nombra un color que la prenda
//   tiene, se usa ese color. Los filtros cuentan todo lo que cumple el filtro.
// Prendas con falla (variantes.fallas): son solo del local, no se mandan a la web (stock web = stock − fallas).
// Sin doble descuento: Tienda Nube descuenta solo cuando entra un pedido. Mientras ese pedido no esté en Percha
//   (sin pagar, o pagado pero todavía no importado), sus unidades se restan de lo que se manda; si no, el envío
//   le devolvería a la web la unidad que ya descontó. Si no se pudieron leer los pedidos, esa vuelta NO manda nada.
// 21/11 (auditoría): nunca se borra nada en la web. 01/12 (sql/157): Tienda Nube manda el catálogo; tn-push SOLO manda
//   números de stock (un talle·color o una prenda apagada en Percha queda en 0; no se oculta ni se muestra nada). Una corrida por vez (candado) y la cola
//   se TOMA (estado «procesando»): lo que entra mientras se manda queda en otra fila y no se pierde. Cada hora, después de
//   releer la web, canal_reconciliar encola lo que no coincide. Cada corrida queda anotada en fn_corridas.
// body.solo_productos = ["500123", …]: empuja solo esos productos (y sus kits), aunque la conexión tenga el empuje apagado.
// Conexión nueva con stock distinto (canal_items.stock_a_decidir): no se manda nada de esa prenda hasta que administración
//   decida en «Cruce de productos › A decidir» si vale la web o Percha (sql/117). Si mientras tanto quedan iguales, se destraba sola.
// body.simular = true: no escribe nada; compara con el stock que tiene hoy la web. Con body.todo = true revisa todo lo cruzado.
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";
import { UA, talleClave, norm } from "../_shared/tn.ts";
const SB_URL = Deno.env.get("SUPABASE_URL")!, ANON = Deno.env.get("SUPABASE_ANON_KEY")!, SERVICE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, CRON_KEY = Deno.env.get("CRON_KEY") || "";
const cors = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-cron-key", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { ...cors, "Content-Type": "application/json" } });
const cancelado = (o: any) => o.status === "cancelled" || o.payment_status === "refunded" || o.payment_status === "voided";
// talle para emparejar el pack con su prenda: «XL/2XL» = «XL al 2XL», «Único (XS al XL)» = «Único (XS al XL)», «Único» = sin talle
const tk = (s: unknown) => talleClave(s).replace(/al/g, "");

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const admin = createClient(SB_URL, SERVICE);
  const body = await req.json().catch(() => ({}));
  let filtroEmpresa: string | null = null;
  const { data: ck } = await admin.from("app_config").select("valor").eq("clave", "cron_key").maybeSingle();
  const claveCron = CRON_KEY || ck?.valor || "";
  const esCron = req.headers.get("x-cron-key") && claveCron && req.headers.get("x-cron-key") === claveCron;
  if (!esCron) {
    const comoUsuario = createClient(SB_URL, ANON, { global: { headers: { Authorization: req.headers.get("Authorization") || "" } } });
    const { data: { user } } = await comoUsuario.auth.getUser();
    if (!user) return json({ error: "Sesión inválida" }, 401);
    if (!body.empresa_id) return json({ error: "Falta empresa_id" }, 400);
    const { data: ok } = await comoUsuario.rpc("es_miembro", { e: body.empresa_id });
    if (!ok) return json({ error: "No pertenecés a esta empresa" }, 403);
    filtroEmpresa = body.empresa_id;
  }
  const simular = !!body.simular;
  const soloProductos: string[] = Array.isArray(body.solo_productos) ? body.solo_productos.map(String) : [];
  let qc = admin.from("conexiones").select("id,empresa_id,externo_id,canal,empujar_stock,ultima_sync_pedidos,creada,ultimo_refresco_web,incluir_ocultos").eq("estado", "activa");
  if (!soloProductos.length && !simular) qc = qc.eq("empujar_stock", true);
  if (filtroEmpresa) qc = qc.eq("empresa_id", filtroEmpresa);
  const { data: conexiones } = await qc;
  const resumen: Record<string, unknown>[] = [];
  const pag = async (q: () => any) => { let todo: any[] = []; for (let d = 0; ; d += 1000) { const { data } = await q().order("id").range(d, d + 999); todo = todo.concat(data || []); if (!data || data.length < 1000) break; } return todo; };
  for (const cx of conexiones || []) {
    if (cx.canal !== "tiendanube") continue;
    const { data: sec } = await admin.from("conexion_secretos").select("access_token").eq("conexion_id", cx.id).maybeSingle();
    if (!sec) continue;
    // una corrida por vez por tienda (el cron cada minuto y el navegador después de cada venta)
    const clave = "tn-push:" + cx.id, inicio = new Date().toISOString();
    if (!simular) { const { data: tomado } = await admin.rpc("candado_tomar", { p_clave: clave, p_segundos: 170 }); if (!tomado) { resumen.push({ conexion: cx.id, ocupado: true }); continue; } }
    let filas: any[] = [];
    const cerradas = new Set<number>();
    try {
      const out = await empujar(cx, sec.access_token, (f: any[]) => { filas = f; }, cerradas);
      if (!simular) { try { out.skus = await escribirSkus(cx, sec.access_token); } catch (err) { out.skus = { error: String((err as Error)?.message || err).slice(0, 200) }; } }
      resumen.push(out);
      if (!simular) await admin.from("fn_corridas").insert({ funcion: "tn-push", conexion_id: cx.id, inicio, ok: !out.errores && !out.error, errores: +out.errores || (out.error ? 1 : 0), resumen: { actualizadas: out.actualizadas, errores: out.errores, error: out.error, frenado: out.frenado, reconciliar: out.reconciliar, cambios: (out.cambios || []).slice(0, 20), skus: out.skus } });
    } catch (err) {
      const msg = String((err as Error)?.message || err).slice(0, 300);
      resumen.push({ conexion: cx.id, error: msg });
      if (!simular) await admin.from("fn_corridas").insert({ funcion: "tn-push", conexion_id: cx.id, inicio, ok: false, errores: 1, resumen: { error: msg } });
    } finally {
      if (!simular) {
        // lo tomado que no se llegó a cerrar (la web pidió esperar, o hubo un error) vuelve a la cola
        const quedan = filas.map((f: any) => f.id).filter((id: number) => !cerradas.has(id));
        for (let i = 0; i < quedan.length; i += 200) await admin.from("canal_cola").update({ estado: "pendiente", tomado: null }).in("id", quedan.slice(i, i + 200)).eq("estado", "procesando");
        await admin.rpc("candado_soltar", { p_clave: clave });
      }
    }
  }
  return json({ ok: true, resumen });

  // 15/12 (sql/166): las prendas dadas de alta desde la web llevan un SKU por talle·color (MODELO-COLOR-TALLE). Se escribe en la web
  // SOLO el campo SKU (y el MPN = código del modelo) de cada opción; nada de stock, precio ni nombre. Hasta 40 por vuelta.
  async function escribirSkus(cx: any, token: string): Promise<any> {
    const headers = { Authentication: `bearer ${token}`, "User-Agent": UA, "Content-Type": "application/json" };
    const base = `https://api.tiendanube.com/2025-03/${cx.externo_id}`;
    const { data: pend, error } = await admin.rpc("canal_sku_pendientes", { p_conexion: cx.id, p_limite: 40 });
    if (error) return { error: error.message };
    let ok = 0; const errores: string[] = [];
    for (const p of pend || []) {
      const r = await fetch(`${base}/products/${p.producto_ext}/variants/${p.variante_ext}`, { method: "PUT", headers, body: JSON.stringify({ sku: p.sku, mpn: p.codigo }) });
      if (r.ok) { await admin.from("canal_items").update({ sku: p.sku, mpn: p.codigo }).eq("id", p.id); ok++; }
      else { errores.push(`${p.sku}: ${r.status}`); if (r.status === 429) break; }
    }
    return { escritos: ok, errores };
  }

  async function empujar(cx: any, token: string, tomar: (f: any[]) => void, cerradas: Set<number>): Promise<any> {
    const headers = { Authentication: `bearer ${token}`, "User-Agent": UA, "Content-Type": "application/json" };
    const base = `https://api.tiendanube.com/2025-03/${cx.externo_id}`;
    let reconciliar: any = null;

    // ---- cada hora (17/12, por pulso; 06/12 era cada 10 minutos): qué está visible en la web y con cuánto stock. Es la red de
    // seguridad: lo de cada momento llega por la cola (ventas, remitos, ajustes) y por los avisos de Tienda Nube (product/updated).
    // El cron solo despierta a tn-push si hay trabajo (tn_push_cron, sql/175), y uno de los trabajos es este control vencido. ----
    if (!simular && (body.refrescar || !cx.ultimo_refresco_web || Date.now() - new Date(cx.ultimo_refresco_web).getTime() > 60 * 60 * 1000)) {
      const web = new Map<string, { pub: boolean; stock: number | null }>(); let completo = true;
      for (let page = 1; page <= 50; page++) {
        const r = await fetch(`${base}/products?per_page=200&page=${page}&fields=id,published,variants`, { headers });
        if (r.status === 404) break; if (!r.ok) { completo = false; break; }
        const lote = await r.json(); if (!Array.isArray(lote) || !lote.length) break;
        for (const pr of lote) for (const v of pr.variants || []) web.set(String(v.id), { pub: pr.published !== false, stock: v.stock_management === false ? null : (v.stock != null ? +v.stock : null) });
        if (lote.length < 200) break;
      }
      if (completo && web.size) {
        const cache = await pag(() => admin.from("canal_items").select("id,empresa_id,variante_id,variante_ext,stock,publicado").eq("conexion_id", cx.id));
        for (const c of cache) {
          const w = web.get(String(c.variante_ext)); if (!w) continue;
          const st = w.stock == null ? null : w.stock;
          if (c.publicado === w.pub && (c.stock == null ? null : +c.stock) === st) continue;
          await admin.from("canal_items").update({ publicado: w.pub, stock: st, actualizado: new Date().toISOString() }).eq("id", c.id);
          if (w.pub && c.publicado === false && c.variante_id) await admin.rpc("encolar_canal", { e: c.empresa_id, v: c.variante_id });   // la volvieron a mostrar: que reciba el stock de Percha
        }
        await admin.from("conexiones").update({ ultimo_refresco_web: new Date().toISOString() }).eq("id", cx.id);
        // el control de cada hora: lo que no coincide se encola (no se espera a que pase algo)
        const { data: rc } = await admin.rpc("canal_reconciliar", { p_conexion: cx.id }); reconciliar = rc;
      }
    }

    // ---- qué variantes de Percha hay que mandar ----
    let variantes: string[] = []; let filas: any[] = [];
    if (soloProductos.length) {
      const { data: prods } = await admin.from("productos").select("id,tipo").eq("empresa_id", cx.empresa_id).in("codigo", soloProductos);
      const pids = (prods || []).map((p: any) => p.id);
      // también los kits que usan esos productos
      const { data: kits } = await admin.from("producto_componentes").select("producto_id").in("componente_producto_id", pids);
      const todos = [...new Set([...pids, ...(kits || []).map((k: any) => k.producto_id)])];
      const { data: vs } = await admin.from("variantes").select("id").in("producto_id", todos);
      variantes = (vs || []).map((v: any) => v.id);
    } else if (simular && body.todo) {
      const cruzados = await pag(() => admin.from("canal_items").select("variante_id").eq("conexion_id", cx.id).not("variante_id", "is", null));
      variantes = [...new Set(cruzados.map((c: any) => c.variante_id))];
    } else if (!simular) {
      // se TOMA la cola: lo que entre mientras tanto queda en filas nuevas
      const { data: cola, error: eC } = await admin.rpc("canal_cola_tomar", { p_conexion: cx.id, p_n: 200 });
      if (eC) throw new Error("No se pudo tomar la cola: " + eC.message);
      filas = cola || []; tomar(filas); variantes = [...new Set(filas.map((c: any) => c.variante_id))];
    }
    if (!variantes.length) return { conexion: cx.id, actualizadas: 0, errores: 0, reconciliar };
    // cerrar SOLO las filas tomadas de esa variante (nunca las que entraron después)
    const idsDe = (vid: string) => filas.filter((f: any) => f.variante_id === vid).map((f: any) => f.id);
    const cerrar = async (vid: string, cambios: Record<string, unknown>) => {
      const ids = idsDe(vid); if (!ids.length || simular) return;
      await admin.from("canal_cola").update({ estado: "hecho", hecho: new Date().toISOString(), tomado: null, ...cambios }).in("id", ids);
      ids.forEach((i: number) => cerradas.add(i));
    };
    const fallar = async (vid: string, error: string) => {
      if (simular) return;
      for (const f of filas.filter((x: any) => x.variante_id === vid)) {
        const n = (f.intentos || 0) + 1;
        await admin.from("canal_cola").update({ intentos: n, error, tomado: null, estado: n >= 5 ? "error" : "pendiente" }).eq("id", f.id);
        cerradas.add(f.id);
      }
    };

    // ---- unidades que la web ya descontó y Percha todavía no (pedidos que no están en Percha) ----
    const reservado = new Map<string, number>();   // variante del canal → unidades
    // 06/12: opciones que aparecen en un pedido reciente de la web (pagado, sin pagar o cancelado). Su stock en la web puede
    // haber cambiado por ese pedido y no a mano: nunca se toman solas de la web (si no coinciden, se pregunta)
    const enPedidoReciente = new Set<string>();
    const pedidosVistos = new Set<string>(); const pedidosReservando: string[] = [];
    const reservar = (pedido: string, numero: string, productos: any[]) => {
      if (pedidosVistos.has(pedido)) return; pedidosVistos.add(pedido);
      let algo = false;
      for (const pr of productos || []) { const k = String(pr.variant_id); reservado.set(k, (reservado.get(k) || 0) + (+pr.quantity || 0)); algo = true; }
      if (algo) pedidosReservando.push(numero);
    };
    // 1) los recientes, leídos de la web en este momento (puede haber pedidos que el importador todavía no vio)
    const enPercha = new Map<string, any>();
    // 17/12 (cuota de tráfico): el detalle (datos) solo de los que pueden reservar (sin venta y sin cancelar); antes se bajaba
    // el detalle de todos los pedidos en cada vuelta. Si no se puede leer, la vuelta no manda nada (como cuando falla la web).
    const cps = await pag(() => admin.from("canal_pedidos").select("pedido_ext,numero_ext,venta_id,estado_ext,pago_ext").eq("conexion_id", cx.id));
    const reservan = cps.filter((p: any) => !p.venta_id && p.estado_ext !== "cancelled" && p.pago_ext !== "refunded" && p.pago_ext !== "voided").map((p: any) => String(p.pedido_ext));
    for (let i = 0; i < reservan.length; i += 100) {
      const { data, error } = await admin.from("canal_pedidos").select("pedido_ext,datos").eq("conexion_id", cx.id).in("pedido_ext", reservan.slice(i, i + 100));
      if (error) throw new Error("No se pudieron leer los pedidos guardados: " + error.message);
      for (const d of data || []) for (const p of cps) if (String(p.pedido_ext) === String(d.pedido_ext)) p.datos = d.datos;
    }
    for (const p of cps) enPercha.set(String(p.pedido_ext), p);
    const desde = new Date(new Date(cx.ultima_sync_pedidos || cx.creada).getTime() - 30 * 60 * 1000).toISOString();
    let pedidosOk = true;
    try {
      for (let page = 1; page <= 5; page++) {
        const r = await fetch(`${base}/orders?per_page=100&page=${page}&updated_at_min=${encodeURIComponent(desde)}&fields=id,number,status,payment_status,products`, { headers });
        if (r.status === 404) break;
        if (!r.ok) { pedidosOk = false; break; }
        const lote = await r.json(); if (!Array.isArray(lote) || !lote.length) break;
        for (const o of lote) {
          const ya = enPercha.get(String(o.id));
          for (const pr of o.products || []) enPedidoReciente.add(String(pr.variant_id));
          if (cancelado(o)) { pedidosVistos.add(String(o.id)); continue; }
          if (ya?.venta_id) { pedidosVistos.add(String(o.id)); continue; }
          reservar(String(o.id), String(o.number), o.products);
        }
        if (lote.length < 100) break;
      }
    } catch (_) { pedidosOk = false; }
    // sin saber qué pedidos hay, mandar stock podría devolverle a la web unidades ya vendidas: esta vuelta no manda nada
    if (!pedidosOk && !simular) return { conexion: cx.id, actualizadas: 0, errores: 1, error: "No se pudieron leer los pedidos de la web: se reintenta en la próxima vuelta", reconciliar };
    // 2) los guardados sin venta (sin pagar) que siguen abiertos
    for (const p of cps) {
      if (p.venta_id || p.estado_ext === "cancelled" || p.pago_ext === "refunded" || p.pago_ext === "voided") continue;
      reservar(String(p.pedido_ext), String(p.numero_ext), p.datos?.products || []);
    }

    const items: any[] = [];   // de a tandas: una lista larga de ids no entra en la dirección de la consulta
    for (let i = 0; i < variantes.length; i += 300) items.push(...await pag(() => admin.from("canal_items").select("id,variante_id,producto_ext,variante_ext,stock,stock_acordado,web_cambio_visto,web_cambio_valor,talle_canal,color_canal,publicado,stock_a_decidir,de_percha,oculta_por_percha").eq("conexion_id", cx.id).in("variante_id", variantes.slice(i, i + 300))));
    const stocks: any[] = [];
    for (let i = 0; i < variantes.length; i += 300) { const { data } = await admin.from("v_variantes").select("id,producto_id,producto_tipo,sku,stock,fallas,producto_nombre,talle_nombre,color_nombre,activa").in("id", variantes.slice(i, i + 300)); stocks.push(...(data || [])); }
    const infoVar = new Map(stocks.map((s: any) => [s.id, s]));
    // la prenda: si está prendida y su cupo de PREVENTA (sql/153: la web vende hasta «cupo» unidades por talle·color sin stock)
    const cupoPreventa = new Map<string, number>(); const prodApagado = new Set<string>();
    { const pids = [...new Set(stocks.map((s: any) => s.producto_id).filter(Boolean))];
      for (let i = 0; i < pids.length; i += 300) { const { data } = await admin.from("productos").select("id,preventa_cupo,activo").in("id", pids.slice(i, i + 300)); (data || []).forEach((x: any) => { if (+x.preventa_cupo > 0) cupoPreventa.set(x.id, +x.preventa_cupo); if (x.activo === false) prodApagado.add(x.id); }); } }
    // un pack se calcula con sus prendas: su propia variante puede estar apagada a propósito (BOX MÁ); cuenta solo la prenda entera
    // 01/12 (sql/157): Tienda Nube decide qué se ve; Percha manda el STOCK REAL siempre, esté la prenda prendida o no en Percha
    // (antes, apagada = 0: una prenda de temporada oculta en la web quedaba en 0 y al volver a publicarla salía sin stock)
    const apagada = (v: any) => !v;
    // kits: componentes y variantes de los productos componentes (para resolver talle/color)
    const kitsIds = [...new Set(stocks.filter((s: any) => s.producto_tipo === "kit").map((s: any) => s.producto_id))];
    const comps = new Map<string, any[]>(); const varsDe = new Map<string, any[]>();
    if (kitsIds.length) {
      const { data: cs } = await admin.from("v_componentes").select("producto_id,variante_id,comp_producto_id,filtro,cantidad,stock").in("producto_id", kitsIds);
      for (const c of cs || []) { if (!comps.has(c.producto_id)) comps.set(c.producto_id, []); comps.get(c.producto_id)!.push(c); }
      const compProds = [...new Set((cs || []).filter((c: any) => c.comp_producto_id && !c.variante_id && !c.filtro).map((c: any) => c.comp_producto_id))];
      if (compProds.length) {
        const { data: cv } = await admin.from("v_variantes").select("id,producto_id,talle_nombre,color_nombre,stock,fallas,activa").in("producto_id", compProds).eq("activa", true);
        for (const v of cv || []) { if (!varsDe.has(v.producto_id)) varsDe.set(v.producto_id, []); varsDe.get(v.producto_id)!.push(v); }
      }
    }
    // stock que corresponde a un ítem del canal (antes de restar lo reservado)
    const stockPara = (d: any): number => {
      const v = infoVar.get(d.variante_id); if (apagada(v)) return 0;   // apagado en Percha (talle·color o la prenda): en la web, 0
      if (v.producto_tipo !== "kit") return Math.max(0, Math.floor((+v.stock || 0) - (+v.fallas || 0) + (cupoPreventa.get(v.producto_id) || 0)));   // las prendas con falla son solo del local; en preventa, + el cupo
      const talle = tk(d.talle_canal), color = norm(d.color_canal);
      let minimo = Infinity;
      for (const c of comps.get(v.producto_id) || []) {
        let disp = 0;
        if (c.variante_id || c.filtro) disp = +c.stock || 0;
        else {
          // mismo talle, colores mezclados; si la opción nombra un color que la prenda tiene, ese color
          const cands = varsDe.get(c.comp_producto_id) || [];
          let pool = cands.filter((x: any) => tk(x.talle_nombre) === talle);
          if (!pool.length && !talle && new Set(cands.map((x: any) => tk(x.talle_nombre))).size === 1) pool = cands;   // la opción no dice talle y la prenda tiene uno solo
          if (color && pool.some((x: any) => norm(x.color_nombre) === color)) pool = pool.filter((x: any) => norm(x.color_nombre) === color);
          disp = pool.reduce((s: number, x: any) => s + Math.max(0, (+x.stock || 0) - (+x.fallas || 0)), 0);
        }
        minimo = Math.min(minimo, Math.floor(disp / (+c.cantidad || 1)));
      }
      return minimo === Infinity ? 0 : Math.max(0, minimo);
    };

    // simulación: stock que tiene hoy la web, producto por producto
    const enWeb = new Map<string, number | null>(); const visible = new Map<string, boolean>();
    if (simular) {
      const prods = [...new Set(items.map((d: any) => String(d.producto_ext)))];
      if (body.todo) {
        for (let page = 1; page <= 50; page++) {
          const r = await fetch(`${base}/products?per_page=200&page=${page}&fields=id,published,variants`, { headers });
          if (!r.ok) break; const lote = await r.json(); if (!Array.isArray(lote) || !lote.length) break;
          for (const p of lote) for (const v of p.variants || []) { enWeb.set(String(v.id), v.stock == null ? null : +v.stock); visible.set(String(v.id), p.published !== false); }
          if (lote.length < 200) break;
        }
      } else {
        for (const pid of prods) { const r = await fetch(`${base}/products/${pid}?fields=id,variants`, { headers }); if (r.ok) { const p = await r.json(); for (const v of p.variants || []) enWeb.set(String(v.id), v.stock == null ? null : +v.stock); } }
      }
    }

    // genéricos ("Bombis varias", bolsas sin definir): en la web son publicaciones sueltas que la web maneja sola; no se pisan
    const genericos = new Set<string>();
    const pidsVar = [...new Set(stocks.map((s: any) => s.producto_id))];
    for (let i = 0; i < pidsVar.length; i += 300) { const { data } = await admin.from("productos").select("id").eq("es_generico", true).in("id", pidsVar.slice(i, i + 300)); for (const p of data || []) genericos.add(p.id); }
    // un kit armado con genéricos ("Pack x3 bombis varias") tampoco: Percha no sabe cuántos se pueden armar
    const compsIds = [...new Set([...comps.values()].flat().map((c: any) => c.comp_producto_id).filter(Boolean))];
    const compGen = new Set<string>();
    if (compsIds.length) { const { data } = await admin.from("productos").select("id").eq("es_generico", true).in("id", compsIds); for (const p of data || []) compGen.add(p.id); }
    for (const [kit, cs] of comps) if (cs.some((c: any) => compGen.has(c.comp_producto_id))) genericos.add(kit);

    const vivoWeb = new Map<string, Map<string, number | null>>();   // publicación → stock de cada opción leído en esta vuelta
    let ok = 0, err = 0, frenado = false; const detalle: string[] = []; const diferencias: any[] = []; const sinTocar: any[] = [];
    const porVariante = new Map<string, any[]>();
    for (const d of items) { if (!porVariante.has(d.variante_id)) porVariante.set(d.variante_id, []); porVariante.get(d.variante_id)!.push(d); }
    const webDe = (d: any) => simular ? (enWeb.has(String(d.variante_ext)) ? enWeb.get(String(d.variante_ext)) : undefined) : (d.stock == null ? null : +d.stock);
    const ponerVariante = async (d: any, cuerpo: Record<string, unknown>) => {
      const r = await fetch(`${base}/products/${d.producto_ext}/variants/${d.variante_ext}`, { method: "PUT", headers, body: JSON.stringify(cuerpo) });
      if (r.status === 429) { frenado = true; return "429"; }
      if (r.status === 404) { await admin.from("canal_items").delete().eq("id", d.id); detalle.push(`${d.producto_ext}/${d.variante_ext}: ya no está en la web`); return "404"; }
      if (!r.ok) return `${r.status} ${(await r.text()).slice(0, 200)}`;
      return null;
    };
    for (const vid of variantes) {
      if (frenado) break;
      const todos = porVariante.get(vid) || [];
      if (!todos.length) { await cerrar(vid, { error: "sin opción en la web" }); continue; }
      const v = infoVar.get(vid); const esKit = v?.producto_tipo === "kit";
      if (!v || genericos.has(v.producto_id) || /-SD$/i.test(v.sku || "")) { if (simular) sinTocar.push({ producto: v?.producto_nombre, por: "genérico: la web lo maneja sola" }); else await cerrar(vid, { error: "genérico: no se manda" }); continue; }
      // APAGADO EN PERCHA: en la web queda con stock 0. 01/12 (sql/157, «Tienda Nube manda el catálogo»): Percha ya no oculta
      // ni muestra opciones de la web (eso lo decide Tienda Nube); solo manda el número de stock.
      if (apagada(v)) {
        if (simular) { if (todos.some((d: any) => d.stock != null && +(webDe(d) ?? 0) > 0)) sinTocar.push({ producto: v.producto_nombre, por: "apagado en Percha: en la web queda en 0" }); continue; }
        let fallo: string | null = null;
        for (const d of todos) {
          if (d.stock == null || +d.stock === 0) continue;   // sin límite en la web, o ya en 0
          const f = await ponerVariante(d, { stock: 0 });
          if (f === "429") break; if (f === "404") continue;
          if (f) { fallo = f; continue; }
          await admin.from("canal_items").update({ stock: 0, actualizado: new Date().toISOString() }).eq("id", d.id);
          detalle.push(`${d.producto_ext}/${d.variante_ext} ${d.talle_canal || ""} ${d.color_canal || ""}: ${d.stock} → 0 (apagada en Percha)`);
        }
        if (frenado) break;
        if (fallo) { err++; await fallar(vid, fallo); } else { ok++; await cerrar(vid, { error: "apagada en Percha: en 0 en la web" }); }
        continue;
      }
      const vivos = todos.filter((d: any) => !d._borrada);
      // lo que está oculto en la web no se toca (publicaciones viejas o pausadas), salvo que la conexión diga tener en cuenta los ocultos
      // o que la publicación la haya creado Percha (prenda nueva, oculta hasta que tenga fotos: el stock tiene que estar, 12/11)
      const oculto = (d: any) => !cx.incluir_ocultos && !d.de_percha && (simular && body.todo ? visible.get(String(d.variante_ext)) === false : d.publicado === false);
      const ocultos = vivos.filter(oculto);
      if (ocultos.length === vivos.length) { if (simular) sinTocar.push({ producto: v.producto_nombre, por: "oculto en la web" }); else await cerrar(vid, { error: "oculto en la web: no se manda" }); continue; }
      // conexión nueva con stock distinto: se espera la decisión (si ya coinciden, se destraba sola)
      const aDecidir = vivos.filter((d: any) => d.stock_a_decidir && !oculto(d));
      if (aDecidir.length) {
        const webTot = vivos.filter((d: any) => !oculto(d) && webDe(d) != null).reduce((a: number, d: any) => a + (+(webDe(d) ?? 0) || 0), 0), perTot = stockPara(aDecidir[0]);   // la web puede repartirla en varias publicaciones: el total
        if (webTot === perTot) { if (!simular) await admin.from("canal_items").update({ stock_a_decidir: false }).in("id", aDecidir.map((d: any) => d.id)); aDecidir.forEach((d: any) => d.stock_a_decidir = false); }
        else {
          if (simular) sinTocar.push({ producto: v.producto_nombre, por: `a decidir: web ${webTot}, Percha ${perTot}` });
          else await cerrar(vid, { error: `a decidir: web ${webTot}, Percha ${perTot}` });
          continue;
        }
      }
      // las publicaciones sin límite de stock (gift cards, cajas sorpresa) no se tocan
      let destinos = vivos.filter((d: any) => !oculto(d) && webDe(d) !== null);
      if (!destinos.length) { if (simular) sinTocar.push({ producto: v.producto_nombre, por: "sin límite de stock en la web" }); else await cerrar(vid, { error: "sin límite en la web: no se manda" }); continue; }
      // varias publicaciones de la web para una sola prenda de Percha (la web separa talles que Percha tiene juntos):
      // el total de la web tiene que ser el de Percha; se respeta cómo lo reparte la web y solo se corrige la diferencia
      const bolsa = !esKit && destinos.length > 1;
      if (bolsa && !simular) {
        const r = await fetch(`${base}/products/${destinos[0].producto_ext}?fields=id,variants`, { headers });   // lo de la web ahora, no lo último que se mandó
        if (r.status === 429) { frenado = true; break; }
        if (r.ok) { const p = await r.json(); const vivo = new Map((p.variants || []).map((x: any) => [String(x.id), x.stock == null ? null : +x.stock])); destinos = destinos.map((d: any) => vivo.has(String(d.variante_ext)) ? { ...d, stock: vivo.get(String(d.variante_ext)) } : d).filter((d: any) => d.stock !== null); }
        if (!destinos.length) { await cerrar(vid, { error: "sin límite en la web: no se manda" }); continue; }
      }
      const valores = new Map<number, number>();
      if (bolsa) {
        const res = destinos.reduce((s: number, d: any) => s + (reservado.get(String(d.variante_ext)) || 0), 0);
        const meta = Math.max(0, stockPara(destinos[0]) - res);
        const act = destinos.map((d: any) => Math.max(0, Math.floor(+(webDe(d) ?? 0) || 0)));
        let dif = meta - act.reduce((s: number, x: number) => s + x, 0);
        while (dif < 0) { const i = act.indexOf(Math.max(...act)); if (act[i] <= 0) break; act[i]--; dif++; }   // falta: se saca de donde la web tiene más
        if (dif > 0) { const i = act.indexOf(Math.max(...act)); act[i] += dif; }                                   // sobra: va a donde la web tiene más
        act.forEach((x: number, i: number) => valores.set(i, x));
      } else destinos.forEach((d: any, i: number) => valores.set(i, Math.max(0, stockPara(d) - (reservado.get(String(d.variante_ext)) || 0))));
      // ---- 06/12 · STOCK EN LOS DOS SENTIDOS (Diego: «debería sincronizar el stock de ambos lados, siempre se corrige, de un lado
      // o de otro»). stock_acordado = el último número en el que la web y Percha coincidieron. Con lo que tiene la web AHORA:
      //   · web = Percha → nada que hacer (se anota el acuerdo)
      //   · cambió solo Percha (la web sigue en lo acordado) → se manda a la web (como siempre)
      //   · cambió solo la web (Percha sigue en lo acordado) → lo corrigieron en Tienda Nube: Percha lo toma (ajuste anotado)
      //   · cambiaron las dos → no se pisa nada: aviso «stock distinto» para elegir
      //   · la opción está en un pedido reciente de la web y no coincide → se espera (el pedido todavía se está cargando o cancelando)
      // Los packs no tienen stock propio (se calculan con sus prendas): ahí manda Percha.
      if (!simular && !esKit) {
        const vivos2 = new Map<string, number | null>();
        let leido = true;
        for (const pe of [...new Set(destinos.map((d: any) => String(d.producto_ext)))]) {
          if (vivoWeb.has(pe)) { for (const [k, x] of vivoWeb.get(pe)!) vivos2.set(k, x); continue; }
          const r = await fetch(`${base}/products/${pe}?fields=id,variants`, { headers });
          if (r.status === 429) { frenado = true; leido = false; break; }
          if (!r.ok) { leido = false; break; }
          const p = await r.json(); const m = new Map<string, number | null>((p.variants || []).map((x: any) => [String(x.id), x.stock_management === false || x.stock == null ? null : +x.stock]));
          vivoWeb.set(pe, m); for (const [k, x] of m) vivos2.set(k, x);
        }
        if (frenado) break;
        const ahora = destinos.map((d: any) => vivos2.get(String(d.variante_ext)));
        if (leido && ahora.every((x: any) => typeof x === "number")) {
          const webTot = ahora.reduce((a: number, x: any) => a + x, 0);
          const perTot = destinos.reduce((a: number, _d: any, i: number) => a + (valores.get(i) || 0), 0);
          const acordTot = destinos.every((d: any) => d.stock_acordado != null) ? destinos.reduce((a: number, d: any) => a + +d.stock_acordado, 0) : null;
          const anotar = async (vals: number[]) => { for (let i = 0; i < destinos.length; i++) await admin.from("canal_items").update({ stock: vals[i], stock_acordado: vals[i], web_cambio_visto: null, web_cambio_valor: null, actualizado: new Date().toISOString() }).eq("id", destinos[i].id); };
          const etiqueta = `${v.producto_nombre} ${[v.talle_nombre, v.color_nombre].filter(Boolean).join(" ")}`;
          if (webTot === perTot) { await anotar(ahora as number[]); ok++; await cerrar(vid, { error: null, stock_anterior: webTot, stock_enviado: webTot }); continue; }
          const cambioWeb = acordTot !== null && webTot !== acordTot, cambioPercha = acordTot === null || perTot !== acordTot;
          const tocadoPorPedido = destinos.some((d: any) => enPedidoReciente.has(String(d.variante_ext)));
          // un pedido de la web en camino (se está cargando o cancelando): se espera; el control de cada 10 minutos lo vuelve a mirar
          if (cambioWeb && tocadoPorPedido) { await cerrar(vid, { error: "esperando un pedido de la web" }); continue; }
          if (cambioWeb && !cambioPercha) {
            // 15/12 (sql/164): NO se toma en el momento. Tienda Nube descuenta el stock un segundo ANTES de crear el pedido
            // (pedido #2444, 9/12): el aviso llega antes que el pedido y parecía una corrección a mano → descuento doble.
            // Se anota cuándo se vio y se confirma a los 15 minutos, mirando todos los pedidos de la web desde 2 h antes.
            const visto = destinos[0].web_cambio_visto ? new Date(destinos[0].web_cambio_visto).getTime() : 0;
            if (!visto || +destinos[0].web_cambio_valor !== webTot) {
              for (const d of destinos) await admin.from("canal_items").update({ web_cambio_visto: new Date().toISOString(), web_cambio_valor: webTot }).eq("id", d.id);
              await cerrar(vid, { error: `la web cambió de ${acordTot} a ${webTot}: se confirma en 15 minutos (puede ser un pedido)` }); continue;
            }
            if (Date.now() - visto < 15 * 60 * 1000) { await cerrar(vid, { error: `la web cambió de ${acordTot} a ${webTot}: se confirma en 15 minutos (puede ser un pedido)` }); continue; }
            let hayPedido = false, pedidosLeidos = true;
            try {
              const desdeP = new Date(visto - 2 * 3600 * 1000).toISOString();
              for (let page = 1; page <= 5 && !hayPedido; page++) {
                const r = await fetch(`${base}/orders?status=any&per_page=200&page=${page}&created_at_min=${encodeURIComponent(desdeP)}&fields=id,products`, { headers });
                if (r.status === 404) break; if (!r.ok) { pedidosLeidos = false; break; }
                const lote = await r.json(); if (!Array.isArray(lote) || !lote.length) break;
                if (lote.some((o: any) => (o.products || []).some((pr: any) => destinos.some((d: any) => String(d.variante_ext) === String(pr.variant_id))))) hayPedido = true;
                if (lote.length < 200) break;
              }
            } catch (_) { pedidosLeidos = false; }
            if (!pedidosLeidos) { await cerrar(vid, { error: "no se pudieron leer los pedidos de la web: se confirma en la próxima vuelta" }); continue; }
            if (hayPedido) { await cerrar(vid, { error: "esperando un pedido de la web" }); continue; }
            // lo corrigieron en Tienda Nube (se confirmó: sigue igual y no hay pedido): Percha toma el número de la web
            const { data: dep } = await admin.from("depositos").select("id").eq("empresa_id", cx.empresa_id).eq("principal", true).limit(1).maybeSingle();
            const { error: eM } = await admin.from("stock_movimientos").insert({ empresa_id: cx.empresa_id, variante_id: vid, deposito_id: dep?.id ?? null, cantidad: webTot - perTot, tipo: "ajuste", motivo: "Recuento", nota: `Corregido en Tienda Nube: la web pasó de ${acordTot} a ${webTot}` });
            if (eM) { err++; await fallar(vid, "no se pudo tomar el stock de la web: " + eM.message); continue; }
            await anotar(ahora as number[]);
            detalle.push(`web → Percha · ${etiqueta}: ${acordTot} → ${webTot} (corregido en Tienda Nube)`);
            ok++; await cerrar(vid, { error: "tomado de la web", stock_anterior: acordTot, stock_enviado: webTot }); continue;
          }
          if (cambioWeb) {
            // cambiaron las dos: no se adivina, se pregunta
            for (const d of destinos) await admin.from("canal_items").update({ stock_a_decidir: true, stock: vivos2.get(String(d.variante_ext)), actualizado: new Date().toISOString() }).eq("id", d.id);
            await admin.from("web_alertas").upsert({ empresa_id: cx.empresa_id, tipo: "stock_a_decidir", clave: String(destinos[0].variante_ext), prioridad: 1, variante_id: vid, opcion_ext: String(destinos[0].variante_ext),
              titulo: etiqueta, detalle: `El stock cambió en los dos lados: la web dice ${webTot} y Percha ${perTot} (antes coincidían en ${acordTot}). No se pisa ninguno hasta que elijas cuál vale.`,
              datos: { web: webTot, percha: perTot, acordado: acordTot }, estado: "abierta", vista: new Date().toISOString() }, { onConflict: "empresa_id,tipo,clave" });
            detalle.push(`a decidir · ${etiqueta}: web ${webTot}, Percha ${perTot} (antes ${acordTot})`);
            await cerrar(vid, { error: `a decidir: web ${webTot}, Percha ${perTot}` }); continue;
          }
          // cambió solo Percha: se manda, comparando con lo que la web tiene ahora
          destinos = destinos.map((d: any, i: number) => ({ ...d, stock: ahora[i] }));
        }
      }
      let fallo: string | null = null; const anterior = +destinos[0].stock;
      let enviado = 0;
      for (let k = 0; k < destinos.length; k++) {
        const d = destinos[k];
        const valor = valores.get(k)!; const res = reservado.get(String(d.variante_ext)) || 0;
        if (k === 0) enviado = valor;
        if (simular) {
          const web = webDe(d);
          if (web === undefined || web !== valor) diferencias.push({ producto: v.producto_nombre, talle: d.talle_canal || v.talle_nombre, color: d.color_canal || v.color_nombre, web: web === undefined ? "no está en la web" : web, percha: stockPara(d), reservado: res, mandaria: valor, bolsa });
          continue;
        }
        if (+d.stock === valor) { if (+d.stock_acordado !== valor) await admin.from("canal_items").update({ stock_acordado: valor }).eq("id", d.id); continue; }
        const f = await ponerVariante(d, { stock: valor });
        if (f === "429") break; if (f === "404") continue;
        if (f) { fallo = f; break; }
        await admin.from("canal_items").update({ stock: valor, stock_acordado: valor, web_cambio_visto: null, web_cambio_valor: null, actualizado: new Date().toISOString() }).eq("id", d.id);
        detalle.push(`${d.producto_ext}/${d.variante_ext} ${d.talle_canal || ""} ${d.color_canal || ""}: ${d.stock} → ${valor}${res ? ` (−${res} de pedidos sin cargar)` : ""}`);
      }
      if (simular) continue;
      if (frenado) break;   // la web pide esperar: lo tomado vuelve a la cola, sin contar intento
      if (fallo) { err++; await fallar(vid, fallo); }
      else { ok++; await cerrar(vid, filas.length ? { error: null, stock_anterior: anterior, stock_enviado: enviado } : { error: "enviado a pedido" }); }
    }
    if (simular) return { conexion: cx.id, revisadas: variantes.length, items_canal: items.length, en_web: enWeb.size, pedidos_sin_cargar: pedidosReservando, diferencias, sin_tocar: sinTocar };
    return { conexion: cx.id, actualizadas: ok, errores: err, frenado, cambios: detalle, pedidos_sin_cargar: pedidosReservando, reconciliar };
  }
});
