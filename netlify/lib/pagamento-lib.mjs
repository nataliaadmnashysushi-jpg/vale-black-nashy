// Pagamento online pela InfinitePay (Checkout Integrado).
// Regra de ouro: o aviso (webhook) da InfinitePay não tem assinatura, então NUNCA
// é usado para liberar vale. O vale só sai depois que este servidor pergunta direto
// à InfinitePay (payment_check) e ela responde que o pagamento foi aprovado.
import { SB_URL, secret, adminHeaders } from "./copias-lib.mjs";

export const HANDLE = (process.env.INFINITEPAY_HANDLE || "ayumi-lrv").replace(/^\$/, "").trim();
const API = "https://api.checkout.infinitepay.io";
const apiKey = () => (process.env.INFINITEPAY_API_KEY || "").trim();
export const hasApiKey = () => apiKey().startsWith("inchk_");

export const orderNsu = id => `NSHPED${id}`;
export const parseNsu = s => { const m = /^NSHPED(\d{1,12})$/.exec(String(s || "")); return m ? Number(m[1]) : null; };

// Endereço do site em produção ou na prévia de teste da Netlify
export function siteBase() {
  const u = process.env.CONTEXT === "production" ? process.env.URL : (process.env.DEPLOY_PRIME_URL || process.env.URL);
  return String(u || "https://vale-black-nashy.netlify.app").replace(/\/$/, "");
}

// Só guarda link de comprovante que seja mesmo da InfinitePay
export function safeReceipt(u) {
  try { const x = new URL(String(u || "")); return x.protocol === "https:" && /(^|\.)infinitepay\.io$/.test(x.hostname) ? x.href : null; }
  catch { return null; }
}
const cleanId = s => (typeof s === "string" && /^[A-Za-z0-9_\-.:]{1,120}$/.test(s) ? s : null);
export const cleanNsu = cleanId, cleanSlug = cleanId;

// Chamada ao banco com a chave secreta (fica só na Netlify, nunca no navegador)
export async function rpc(name, args, f = fetch) {
  const r = await f(`${SB_URL}/rest/v1/rpc/${name}`, {
    method: "POST",
    headers: { ...adminHeaders(secret()), "Content-Type": "application/json" },
    body: JSON.stringify(args || {}),
  });
  const text = await r.text();
  const data = text ? JSON.parse(text) : null;
  if (!r.ok) { const e = new Error(data?.message || `Banco: ${r.status}`); e.status = r.status; throw e; }
  return data;
}

async function ipFetch(path, body, f = fetch) {
  const headers = { "Content-Type": "application/json" };
  if (hasApiKey()) headers["X-Api-Key"] = apiKey();
  const r = await f(`${API}${path}`, { method: "POST", headers, body: JSON.stringify(body), signal: AbortSignal.timeout(15000) });
  const text = await r.text();
  let data = null; try { data = text ? JSON.parse(text) : null; } catch { data = { raw: text.slice(0, 500) }; }
  return { ok: r.ok, status: r.status, data };
}

// Procura o link do checkout na resposta, qualquer que seja o nome do campo
export function findCheckoutUrl(d) {
  if (!d || typeof d !== "object") return null;
  for (const k of ["url", "checkout_url", "link", "payment_url"]) if (typeof d[k] === "string" && d[k].startsWith("https://")) return d[k];
  for (const v of Object.values(d)) {
    if (typeof v === "string" && /^https:\/\/[^\s]*infinitepay\.io\//.test(v)) return v;
    if (v && typeof v === "object") { const u = findCheckoutUrl(v); if (u) return u; }
  }
  return null;
}

export async function createCheckout(o, f = fetch) {
  const base = siteBase();
  const desc = o.teste ? "Teste do site de vales Nashy"
    : o.campanha === "natal" ? "Cartão Presente de Natal Nashy (paga R$ 200, usa R$ 250)" : "Vale Nashy (R$ 200)";
  const body = {
    handle: HANDLE,
    order_nsu: orderNsu(o.id),
    items: [{ description: desc, price: Math.round(o.total_cents / o.qty), quantity: o.qty }],
    redirect_url: `${base}/obrigado.html?p=${o.id}&k=${o.access_key}`,
    webhook_url: `${base}/.netlify/functions/infinitepay-webhook`,
    customer: { name: o.nome, phone_number: "+55" + o.telefone },
  };
  if (hasApiKey()) body.options = {
    single_payment: true,                                            // o link aceita um pagamento só
    valid_until: new Date(Date.now() + 60 * 60e3).toISOString(),     // e vence em 1 hora
    assured_installments: 1,                                         // parcelado: os juros ficam com o cliente
  };
  const r = await ipFetch("/links", body, f);
  const url = r.ok ? findCheckoutUrl(r.data) : null;
  return { ok: !!url, url, status: r.status, data: r.data };
}

// Pergunta à InfinitePay se o pagamento foi aprovado e, se foi, gera o vale
export async function verifyAndConfirm(orderId, nsu, slug, receipt, source, f = fetch) {
  nsu = cleanNsu(nsu); slug = cleanSlug(slug);
  if (!orderId || !nsu || !slug) return { ok: false, motivo: "DADOS_INCOMPLETOS" };
  const chk = await ipFetch("/payment_check", { handle: HANDLE, order_nsu: orderNsu(orderId), transaction_nsu: nsu, slug }, f);
  if (!chk.ok) {                                          // InfinitePay fora do ar: tenta de novo depois
    await rpc("log_payment_event", { p_order: orderId, p_kind: source + ":check_falhou", p_verified: false, p_payload: { status: chk.status, data: chk.data, nsu, slug } }, f).catch(() => {});
    const e = new Error("payment_check " + chk.status); e.retry = true; throw e;
  }
  const d = chk.data || {};
  const paid = d.success === true && d.paid === true;
  await rpc("log_payment_event", { p_order: orderId, p_kind: source, p_verified: paid, p_payload: { check: d, nsu, slug } }, f).catch(() => {});
  if (!paid) return { ok: false, motivo: "NAO_PAGO" };
  const method = ["pix", "credit_card"].includes(d.capture_method) ? d.capture_method : String(d.capture_method || "desconhecido").slice(0, 30);
  return rpc("confirm_payment", {
    p_id: orderId, p_nsu: nsu, p_slug: slug,
    p_amount: Number.isInteger(d.amount) ? d.amount : null,
    p_paid: Number.isInteger(d.paid_amount) ? d.paid_amount : null,
    p_inst: Number.isInteger(d.installments) ? d.installments : null,
    p_method: method, p_receipt: safeReceipt(receipt),
  }, f);
}

export const json = (data, status = 200) =>
  new Response(JSON.stringify(data), { status, headers: { "Content-Type": "application/json", "Cache-Control": "no-store" } });
