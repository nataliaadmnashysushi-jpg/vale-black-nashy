// Cliente preencheu os dados: cria o pedido no banco e o link de pagamento na InfinitePay.
// O valor é calculado no banco. O navegador só manda nome, telefone, unidade e quantidade.
import { isAdmin } from "../lib/copias-lib.mjs";
import { rpc, createCheckout, siteBase, json } from "../lib/pagamento-lib.mjs";

const FRIENDLY = {
  ACEITE_OBRIGATORIO: 400, NOME_INVALIDO: 400, TELEFONE_INVALIDO: 400, QUANTIDADE_INVALIDA: 400,
  UNIDADE_INVALIDA: 400, ANIVERSARIO_INVALIDO: 400, FORA_DO_PERIODO: 409, ESGOTADO_HOJE: 409,
  LIMITE_TELEFONE: 409, MUITAS_TENTATIVAS: 429, PARA_INVALIDO: 400,
};

export default async (req) => {
  if (req.method !== "POST") return json({ erro: "METODO" }, 405);
  // só aceita pedidos vindos do próprio site
  const origin = req.headers.get("origin");
  let sameOrigin = true;
  try {
    if (origin) { const h = new URL(origin).host;
      sameOrigin = h === new URL(req.url).host || h === new URL(siteBase()).host || /(^|--)vale-black-nashy\.netlify\.app$/.test(h); }
  } catch { sameOrigin = false; }
  if (!sameOrigin) return json({ erro: "ORIGEM" }, 403);
  const raw = await req.text();
  if (raw.length > 4000) return json({ erro: "GRANDE_DEMAIS" }, 413);
  let b; try { b = JSON.parse(raw); } catch { return json({ erro: "DADOS_INVALIDOS" }, 400); }

  const teste = b.teste === true;
  if (teste && !(await isAdmin(req).catch(() => false))) return json({ erro: "SEM_PERMISSAO" }, 403);

  let o;
  try {
    o = await rpc("create_online_order", {
      p_nome: String(b.nome || "").slice(0, 120), p_tel: String(b.tel || "").slice(0, 30),
      p_aniv: String(b.aniv || "").slice(0, 5), p_unid: String(b.unid || "").slice(0, 20),
      p_qty: teste ? 1 : Number.isInteger(b.qty) ? b.qty : 0, p_optin: b.optin === true, p_lgpd: b.lgpd === true, p_teste: teste,
      p_para: b.para === "presente" || b.para === "proprio" ? b.para : null,
    });
  } catch (e) {
    const key = String(e.message || "").split(":")[0];
    if (FRIENDLY[key]) return json({ erro: e.message }, FRIENDLY[key]);
    console.error("create_online_order", e.message);
    return json({ erro: "FALHA_BANCO" }, 500);
  }

  if (o.checkout_url) return json({ id: o.id, k: o.access_key, url: o.checkout_url, existente: true });

  const full = { ...o, nome: String(b.nome).trim(), telefone: String(b.tel).replace(/\D/g, "").replace(/^55(?=\d{10,11}$)/, ""), teste };
  let ck;
  try { ck = await createCheckout(full); }
  catch (e) { ck = { ok: false, status: 0, data: { erro: String(e.message || e) } }; }
  await rpc("log_payment_event", { p_order: o.id, p_kind: "criar_link", p_verified: ck.ok, p_payload: { status: ck.status, data: ck.data } }).catch(() => {});
  if (!ck.ok) {
    await rpc("flag_order", { p_id: o.id, p_text: `Não foi possível criar o link de pagamento (InfinitePay ${ck.status}).` }).catch(() => {});
    await rpc("drop_unpaid", { p_id: o.id }).catch(() => {});
    return json({ erro: "FALHA_PAGAMENTO" }, 502);
  }
  await rpc("set_checkout", { p_id: o.id, p_url: ck.url });
  return json({ id: o.id, k: o.access_key, url: ck.url, existente: false });
};
