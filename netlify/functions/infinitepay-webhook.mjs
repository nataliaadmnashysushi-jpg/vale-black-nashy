// Aviso da InfinitePay de que um pagamento mudou.
// O aviso não tem assinatura, então ele só serve de gatilho: o vale só é gerado se a
// consulta direta à InfinitePay (payment_check) confirmar o pagamento, no valor do pedido.
import { rpc, parseNsu, verifyAndConfirm, json } from "../lib/pagamento-lib.mjs";

export default async (req) => {
  if (req.method !== "POST") return json({ erro: "METODO" }, 405);
  const raw = await req.text();
  if (raw.length > 20000) return json({ erro: "GRANDE_DEMAIS" }, 400);
  let b; try { b = JSON.parse(raw); } catch { return json({ erro: "JSON" }, 400); }

  const id = parseNsu(b.order_nsu);
  if (!id) return json({ ok: true, ignorado: "pedido desconhecido" });   // não é deste site

  if (!b.transaction_nsu || !b.invoice_slug) {
    await rpc("log_payment_event", { p_order: id, p_kind: "webhook_sem_dados", p_verified: false, p_payload: b }).catch(() => {});
    return json({ ok: true });
  }
  try {
    const r = await verifyAndConfirm(id, b.transaction_nsu, b.invoice_slug, b.receipt_url, "webhook");
    return json({ ok: true, resultado: r?.ok ?? false });
  } catch (e) {
    console.error("webhook", id, e.message);
    // falha temporária (InfinitePay ou banco fora): responde erro para a InfinitePay tentar de novo
    return json({ erro: "TENTAR_DE_NOVO" }, 503);
  }
};
