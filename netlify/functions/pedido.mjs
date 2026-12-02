// Página de obrigado: mostra a situação do pedido e, se já pago, os links dos vales.
// Exige a chave secreta do pedido (vem no link de volta da InfinitePay).
// Se o pedido ainda está pendente e a InfinitePay devolveu o número da transação,
// confere o pagamento direto na InfinitePay (não espera o aviso chegar).
import { rpc, verifyAndConfirm, json } from "../lib/pagamento-lib.mjs";

export default async (req) => {
  const q = new URL(req.url).searchParams;
  const id = Number(q.get("p")), k = String(q.get("k") || "");
  if (!Number.isInteger(id) || id <= 0 || !/^[0-9a-f]{64}$/.test(k)) return json({ erro: "PEDIDO_INVALIDO" }, 400);
  try {
    let o = await rpc("order_public", { p_id: id, p_key: k });
    if (!o) return json({ erro: "PEDIDO_NAO_ENCONTRADO" }, 404);
    const nsu = q.get("transaction_nsu"), slug = q.get("slug");
    if (o.status === "pendente" && nsu && slug) {
      try { await verifyAndConfirm(id, nsu, slug, q.get("receipt_url"), "retorno"); } catch (e) { console.error("retorno", id, e.message); }
      o = await rpc("order_public", { p_id: id, p_key: k });
    }
    delete o.transaction_nsu; delete o.invoice_slug;
    return json(o);
  } catch (e) {
    console.error("pedido", id, e.message);
    return json({ erro: "FALHA" }, 500);
  }
};
