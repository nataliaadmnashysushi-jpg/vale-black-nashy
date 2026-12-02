// Painel: mostra se o pagamento online está configurado e permite conferir um pagamento à mão.
import { isAdmin } from "../lib/copias-lib.mjs";
import { HANDLE, hasApiKey, siteBase, verifyAndConfirm, json } from "../lib/pagamento-lib.mjs";

export default async (req) => {
  if (!(await isAdmin(req).catch(() => false))) return json({ erro: "SEM_PERMISSAO" }, 403);
  if (req.method === "POST") {                 // "Conferir pagamento" de um pedido
    let b; try { b = await req.json(); } catch { return json({ erro: "DADOS" }, 400); }
    try { return json(await verifyAndConfirm(Number(b.id), b.transaction_nsu, b.slug, b.receipt_url, "painel")); }
    catch (e) { return json({ erro: String(e.message || e) }, 502); }
  }
  return json({
    infinitetag: HANDLE,
    chave_banco: !!(process.env.SUPABASE_SECRET_KEY || process.env.SUPABASE_SERVICE_ROLE_KEY),
    chave_infinitepay: hasApiKey(),
    site: siteBase(),
  });
};
