-- =====================================================================
-- 10: Cartão Presente de Natal no formato "Pague R$ 200, use R$ 250" (02/12/2026)
--
-- 1) Cada Cartão de Natal nasce com R$ 250 de saldo (o cliente paga R$ 200).
--    Sem cortesia (drink ou sobremesa) e sem bônus para outra visita.
-- 2) Os vales da Black continuam exatamente como estão: R$ 200 + cortesia
--    + bônus de R$ 50 na próxima visita.
-- 3) Cada pedido guarda se o cartão é "presente" ou "uso próprio".
-- 4) Vendas de 03/12 a 25/12/2026; até 10 cartões por compra no site.
--
-- Cole tudo no SQL Editor do Supabase e clique em Run. Não apaga dados.
-- Pode rodar mais de uma vez sem problema.
-- =====================================================================

-- ---------- Novas colunas ----------
alter table settings add column if not exists credit_value numeric(10,2);          -- saldo de cada cartão (vazio = igual ao preço)
alter table settings add column if not exists perks        boolean not null default true;  -- cortesia + bônus
alter table orders   add column if not exists para         text;                    -- 'presente' ou 'proprio'
alter table orders   add column if not exists credit_each  numeric(10,2);           -- saldo prometido no momento da compra
alter table orders   add column if not exists perks        boolean;
alter table vouchers add column if not exists perks        boolean not null default true;

-- ---------- Regras do Natal ----------
update settings set campanha = 'natal', vale_value = 200, credit_value = 250, perks = false,
       sales_start = '2026-12-03', sales_end = '2026-12-25',
       daily_limit = greatest(daily_limit, 300), max_vales_tel_dia = greatest(max_vales_tel_dia, 10)
 where id = 1;

-- ---------- Status de venda (site) ----------
create or replace function sales_status() returns json
language plpgsql stable security definer set search_path = public as $$
declare s settings; used int; d date := today_br();
begin
  select * into s from settings where id = 1;
  used := lot_used(d);
  return json_build_object(
    'open', d between s.sales_start and s.sales_end and used < s.daily_limit,
    'before', d < s.sales_start, 'after', d > s.sales_end,
    'remaining', greatest(s.daily_limit - used, 0), 'limit', s.daily_limit,
    'start', s.sales_start, 'end', s.sales_end,
    'whatsapp', s.whatsapp, 'vale_value', s.vale_value, 'bonus_value', s.bonus_value,
    'credit_value', coalesce(s.credit_value, s.vale_value), 'perks', s.perks,
    'campanha', s.campanha, 'card_hold_hours', s.card_hold_hours);
end $$;

-- ---------- Pedido online: pergunta "presente ou uso próprio" e até 10 cartões ----------
drop function if exists create_online_order(text, text, text, text, int, boolean, boolean, boolean);
drop function if exists create_online_order(text, text, text, text, int, boolean, boolean, boolean, text);
create or replace function create_online_order(p_nome text, p_tel text, p_aniv text, p_unid text,
                                               p_qty int, p_optin boolean, p_lgpd boolean,
                                               p_teste boolean default false, p_para text default null)
returns json language plpgsql security definer set search_path = public as $$
declare s settings; used int; d date := today_br(); tel text; o orders; new_id bigint; k text; cents int; tries int;
begin
  if not coalesce(p_lgpd,false) then raise exception 'ACEITE_OBRIGATORIO'; end if;
  if length(trim(coalesce(p_nome,''))) < 3 or length(p_nome) > 120 then raise exception 'NOME_INVALIDO'; end if;
  tel := regexp_replace(coalesce(p_tel,''), '\D', '', 'g');
  if length(tel) not between 10 and 13 then raise exception 'TELEFONE_INVALIDO'; end if;
  if length(tel) in (12,13) and left(tel,2) = '55' then tel := substr(tel,3); end if;
  if length(tel) not in (10,11) then raise exception 'TELEFONE_INVALIDO'; end if;
  if p_qty is null or p_qty not between 1 and 10 then raise exception 'QUANTIDADE_INVALIDA'; end if;
  if p_unid not in ('Savassi','Lourdes','São Pedro','Contagem') then raise exception 'UNIDADE_INVALIDA'; end if;
  if coalesce(p_aniv,'') !~ '^\d{2}/\d{2}$' then raise exception 'ANIVERSARIO_INVALIDO'; end if;
  if p_para is not null and p_para not in ('presente','proprio') then raise exception 'PARA_INVALIDO'; end if;

  perform pg_advisory_xact_lock(4242);
  select * into s from settings where id = 1;

  if not coalesce(p_teste,false) then
    if d < s.sales_start or d > s.sales_end then raise exception 'FORA_DO_PERIODO'; end if;

    select count(*) into tries from orders where telefone = tel and sale_day = d and canal = 'online';
    if tries >= 10 then raise exception 'MUITAS_TENTATIVAS'; end if;

    select * into o from orders
     where telefone = tel and status = 'pendente' and canal = 'online' and not teste and sale_day = d
       and qty = p_qty and checkout_url is not null and not superseded
       and created_at > now() - make_interval(mins => s.online_hold_minutes)
     order by id desc limit 1;
    if found then
      update orders set para = coalesce(p_para, para) where id = o.id;
      return json_build_object('id', o.id, 'access_key', o.access_key, 'total_cents', o.total_cents,
                               'qty', o.qty, 'checkout_url', o.checkout_url, 'existente', true, 'campanha', o.campanha);
    end if;

    update orders set superseded = true
     where telefone = tel and status = 'pendente' and canal = 'online' and not teste and sale_day = d;

    select coalesce(sum(qty),0) into used from orders
     where telefone = tel and sale_day = d and not teste
       and (status = 'aprovado' or (status = 'pendente' and canal = 'online' and not superseded
            and created_at > now() - make_interval(mins => s.online_hold_minutes)));
    if used + p_qty > s.max_vales_tel_dia then
      raise exception 'LIMITE_TELEFONE:%', greatest(s.max_vales_tel_dia - used, 0);
    end if;

    used := lot_used(d);
    if used + p_qty > s.daily_limit then
      raise exception 'ESGOTADO_HOJE:%', greatest(s.daily_limit - used, 0);
    end if;
    cents := round(s.vale_value * 100)::int * p_qty;
  else
    cents := 100;
  end if;

  k := replace(gen_random_uuid()::text,'-','') || replace(gen_random_uuid()::text,'-','');
  insert into orders (sale_day, nome, telefone, aniversario, unidade_pref, qty, optin,
                      canal, campanha, teste, total_cents, access_key, note, para, credit_each, perks)
  values (d, trim(p_nome), tel, trim(p_aniv), p_unid, p_qty, coalesce(p_optin,false),
          'online', s.campanha, coalesce(p_teste,false), cents, k,
          case when coalesce(p_teste,false) then 'Compra de teste (R$ 1,00)' end,
          p_para, coalesce(s.credit_value, s.vale_value), s.perks)
  returning id into new_id;
  return json_build_object('id', new_id, 'access_key', k, 'total_cents', cents, 'qty', p_qty,
                           'existente', false, 'campanha', s.campanha);
end $$;

-- Pedido manual (WhatsApp/painel) também passa a guardar as regras do momento
create or replace function stamp_order_rules() returns trigger
language plpgsql security definer set search_path = public as $$
declare s settings;
begin
  if new.credit_each is null or new.perks is null then
    select * into s from settings where id = 1;
    new.credit_each := coalesce(new.credit_each, coalesce(s.credit_value, s.vale_value));
    new.perks := coalesce(new.perks, s.perks);
  end if;
  return new;
end $$;
drop trigger if exists stamp_order_rules on orders;
create trigger stamp_order_rules before insert on orders for each row execute function stamp_order_rules();

-- ---------- Geração do cartão: saldo e regras do pedido ----------
create or replace function confirm_payment(p_id bigint, p_nsu text, p_slug text, p_amount int, p_paid int,
                                           p_inst int, p_method text, p_receipt text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare o orders; s settings; i int; c text; t text; d date := today_br(); saldo numeric; libera timestamptz;
begin
  if coalesce(p_nsu,'') = '' then raise exception 'TRANSACAO_INVALIDA'; end if;
  select * into o from orders where id = p_id for update;
  if not found then raise exception 'PEDIDO_NAO_ENCONTRADO'; end if;
  select * into s from settings where id = 1;

  if o.transaction_nsu = p_nsu then return json_build_object('ok', true, 'repetido', true); end if;

  if exists (select 1 from orders where transaction_nsu = p_nsu and id <> p_id) then
    perform flag_order(p_id, 'Tentativa de usar um pagamento de outro pedido (' || p_nsu || '). Nenhum vale gerado.');
    return json_build_object('ok', false, 'motivo', 'TRANSACAO_DE_OUTRO_PEDIDO');
  end if;

  if o.status = 'aprovado' then
    perform flag_order(p_id, 'Pagamento repetido (' || p_nsu || ', ' || to_char(p_amount/100.0,'FM999G990D00') || '). Avaliar estorno na InfinitePay.');
    return json_build_object('ok', false, 'motivo', 'JA_APROVADO');
  end if;

  if o.status = 'cancelado' then
    perform flag_order(p_id, 'Pagamento recebido em pedido cancelado (' || p_nsu || '). Avaliar estorno na InfinitePay.');
    return json_build_object('ok', false, 'motivo', 'PEDIDO_CANCELADO');
  end if;

  if o.total_cents is null or p_amount is distinct from o.total_cents then
    perform flag_order(p_id, 'Valor do pagamento (' || coalesce(p_amount,0) || ' centavos) diferente do pedido ('
                       || coalesce(o.total_cents,0) || ' centavos). Nenhum vale gerado.');
    return json_build_object('ok', false, 'motivo', 'VALOR_DIFERENTE');
  end if;

  saldo := case when o.teste then round(o.total_cents / 100.0 / o.qty, 2)
                else coalesce(o.credit_each, s.credit_value, s.vale_value) end;
  libera := case when p_method = 'credit_card' and s.card_hold_hours > 0
                 then now() + make_interval(hours => s.card_hold_hours) end;
  for i in 1..o.qty loop
    c := new_code();
    t := replace(gen_random_uuid()::text,'-','') || replace(gen_random_uuid()::text,'-','');
    insert into vouchers (code, token, order_id, nome, telefone, expires_on, bonus_expires_on, saldo, campanha, usable_from, perks)
    values (c, t, o.id, o.nome, o.telefone, (d + interval '12 months')::date, (d + interval '12 months')::date,
            saldo, o.campanha, libera, coalesce(o.perks, s.perks));
  end loop;
  update orders set status = 'aprovado', decided_at = now(), paid_at = now(),
         pay_method = p_method, transaction_nsu = p_nsu, invoice_slug = p_slug, receipt_url = p_receipt,
         paid_cents = p_paid, installments = p_inst
   where id = p_id;

  begin
    perform net.http_post(
      url := 'https://ntfy.sh/nashy-vale-5217d3592b0a',
      body := jsonb_build_object('topic', 'nashy-vale-5217d3592b0a',
        'title', case when o.teste then 'Teste pago' else 'Cartão pago no site' end,
        'message', o.qty || ' cartão(ões) · R$ ' || to_char(o.total_cents/100.0, 'FM999G990') || ' · ' ||
                   case p_method when 'pix' then 'Pix' when 'credit_card' then 'cartão' else coalesce(p_method,'?') end ||
                   ' · ' || o.unidade_pref ||
                   case o.para when 'presente' then ' · presente' when 'proprio' then ' · uso próprio' else '' end,
        'tags', jsonb_build_array('moneybag')),
      headers := '{"Content-Type": "application/json"}'::jsonb);
  exception when others then null;
  end;
  return json_build_object('ok', true, 'repetido', false);
end $$;

create or replace function approve_order(p_id bigint, p_receipt text) returns json
language plpgsql security definer set search_path = public as $$
declare o orders; s settings; out json := '[]'::json; i int; c text; t text; d date := today_br();
begin
  if not is_admin() then raise exception 'SEM_PERMISSAO'; end if;
  if length(trim(coalesce(p_receipt,''))) = 0 then raise exception 'COMPROVANTE_OBRIGATORIO'; end if;
  select * into o from orders where id = p_id for update;
  if not found then raise exception 'PEDIDO_NAO_ENCONTRADO'; end if;
  if o.status not in ('pendente','recusado') then raise exception 'PEDIDO_JA_DECIDIDO'; end if;
  select * into s from settings where id = 1;
  for i in 1..o.qty loop
    c := new_code();
    t := replace(gen_random_uuid()::text,'-','') || replace(gen_random_uuid()::text,'-','');
    insert into vouchers (code, token, order_id, nome, telefone, expires_on, bonus_expires_on, saldo, campanha, perks)
    values (c, t, o.id, o.nome, o.telefone, (d + interval '12 months')::date, (d + interval '12 months')::date,
            case when o.teste then round(coalesce(o.total_cents,100) / 100.0 / o.qty, 2)
                 else coalesce(o.credit_each, s.credit_value, s.vale_value) end,
            o.campanha, coalesce(o.perks, s.perks));
  end loop;
  update orders set status = 'aprovado', decided_at = now(), receipt_path = p_receipt,
         pay_method = coalesce(pay_method, case when canal = 'online' then 'manual' else 'pix_manual' end)
   where id = p_id;
  select json_agg(json_build_object('code', code, 'token', token) order by code) into out
    from vouchers where order_id = p_id;
  return json_build_object('nome', o.nome, 'telefone', o.telefone, 'vales', out);
end $$;

-- ---------- Cartão do cliente e consulta das unidades mostram se tem cortesia/bônus ----------
create or replace function voucher_public(p_token text) returns json
language plpgsql stable security definer set search_path = public as $$
declare v vouchers;
begin
  select * into v from vouchers where token = p_token;
  if not found then return null; end if;
  return json_build_object(
    'code', v.code, 'nome', split_part(v.nome,' ',1), 'saldo', v.saldo, 'status', v.status,
    'expires_on', v.expires_on, 'bonus_expires_on', v.bonus_expires_on,
    'campanha', v.campanha, 'perks', v.perks,
    'inicial', coalesce((select o.credit_each from orders o where o.id = v.order_id and not o.teste), 200),
    'libera_em', case when v.usable_from > now() then v.usable_from end,
    'cortesia_usada', v.cortesia_day is not null, 'cortesia_item', v.cortesia_item,
    'bonus_usado', v.bonus_day is not null,
    'bonus_espera', v.perks and not exists (select 1 from redemptions r where r.voucher_id = v.id and r.day < today_br()
                                and r.valor > 0 and r.undone_at is null),
    'usos', (select coalesce(json_agg(json_build_object(
        'quando', to_char(r.created_at at time zone 'America/Sao_Paulo','DD/MM/YYYY HH24:MI'),
        'unidade', r.unit, 'comanda', r.comanda, 'valor', r.valor,
        'cortesia', r.cortesia_item, 'bonus', r.bonus) order by r.created_at desc), '[]')
      from redemptions r where r.voucher_id = v.id and r.undone_at is null));
end $$;

create or replace function find_voucher(p_code text) returns json
language plpgsql stable security definer set search_path = public as $$
declare v vouchers; d date := today_br();
begin
  if coalesce(my_role(),'') not in ('unit','admin') then raise exception 'SEM_PERMISSAO'; end if;
  select * into v from vouchers where code = upper(trim(p_code));
  if not found then return null; end if;
  return json_build_object(
    'code', v.code, 'nome', v.nome, 'saldo', v.saldo, 'status', v.status,
    'expires_on', v.expires_on, 'bonus_expires_on', v.bonus_expires_on,
    'vencido', d > v.expires_on, 'campanha', v.campanha, 'perks', v.perks,
    'cortesia_usada', v.cortesia_day is not null, 'cortesia_item', v.cortesia_item,
    'bonus_usado', v.bonus_day is not null,
    'bonus_bloqueio', case when not v.perks then 'Este cartão não tem bônus.' else bonus_block_reason(v, d) end,
    'vale_bloqueio', case
        when v.usable_from > now() then 'Vale pago no cartão: libera para uso em '
             || to_char(v.usable_from at time zone 'America/Sao_Paulo','DD/MM "às" HH24:MI') || '.'
        when v.perks and exists (select 1 from vouchers w where w.order_id = v.order_id and w.bonus_day = d)
             then 'Um bônus desta compra foi usado hoje. O vale fica para outra visita.' end,
    'historico', (select coalesce(json_agg(json_build_object(
        'id', r.id, 'pode_desfazer', r.unit = unit_name_now() and r.created_at > now() - interval '30 minutes',
        'quando', to_char(r.created_at at time zone 'America/Sao_Paulo','DD/MM HH24:MI'),
        'unidade', r.unit, 'atendente', r.atendente, 'comanda', r.comanda, 'valor', r.valor,
        'cortesia', r.cortesia_item, 'bonus', r.bonus) order by r.created_at desc), '[]')
      from redemptions r where r.voucher_id = v.id and r.undone_at is null));
end $$;

-- ---------- Uso nas unidades: cartão sem cortesia/bônus não aceita esses itens ----------
create or replace function redeem(p_code text, p_valor numeric, p_cort_tipo text, p_cort_item text,
                                  p_bonus boolean, p_comanda text, p_atendente text, p_conta numeric default null)
returns json language plpgsql security definer set search_path = public as $$
declare v vouchers; d date := today_br(); unit text; why text; valor numeric := round(coalesce(p_valor,0),2);
begin
  if coalesce(my_role(),'') not in ('unit','admin') then raise exception 'SEM_PERMISSAO'; end if;
  if length(trim(coalesce(p_cort_item,''))) < 2 then p_cort_item := null; end if;
  unit := coalesce(my_unit(), 'Admin');
  if length(trim(coalesce(p_atendente,''))) < 2 then raise exception 'ATENDENTE_OBRIGATORIO'; end if;
  if length(trim(coalesce(p_comanda,''))) < 1 then raise exception 'COMANDA_OBRIGATORIA'; end if;

  select * into v from vouchers where code = upper(trim(p_code)) for update;
  if not found then raise exception 'VALE_NAO_ENCONTRADO'; end if;
  if v.status <> 'ativo' then raise exception 'VALE_CANCELADO'; end if;
  if v.usable_from > now() then
    raise exception 'VALE_EM_LIBERACAO:%', to_char(v.usable_from at time zone 'America/Sao_Paulo','DD/MM "às" HH24:MI');
  end if;
  if not v.perks and coalesce(p_bonus,false) then raise exception 'SEM_BONUS'; end if;
  if not v.perks and p_cort_item is not null then raise exception 'SEM_CORTESIA'; end if;
  if exists (select 1 from redemptions x where x.voucher_id = v.id and x.comanda = trim(p_comanda)
             and x.valor = round(coalesce(p_valor,0),2) and x.bonus = coalesce(p_bonus,false) and x.undone_at is null
             and x.created_at > now() - interval '3 minutes') then
    raise exception 'USO_DUPLICADO';
  end if;

  if coalesce(p_bonus,false) then
    if valor > 0 or p_cort_item is not null then raise exception 'BONUS_JUNTO_COM_VALE'; end if;
    why := bonus_block_reason(v, d);
    if why is not null then raise exception 'BONUS_BLOQUEADO:%', why; end if;
    update vouchers set bonus_day = d where id = v.id;
  else
    if valor <= 0 and p_cort_item is null then raise exception 'NADA_SELECIONADO'; end if;
    if d > v.expires_on then raise exception 'VALE_VENCIDO'; end if;
    if v.perks and exists (select 1 from vouchers w where w.order_id = v.order_id and w.bonus_day = d) then raise exception 'BONUS_USADO_HOJE'; end if;
    if valor < 0 or valor > v.saldo then raise exception 'VALOR_ACIMA_DO_SALDO'; end if;
    if p_cort_item is not null then
      if v.cortesia_day is not null then raise exception 'CORTESIA_JA_USADA'; end if;
      if valor <= 0 then raise exception 'CORTESIA_SO_COM_VALE'; end if;
      if p_cort_tipo not in ('Drink','Sobremesa') then raise exception 'CORTESIA_INVALIDA'; end if;
    end if;
    update vouchers set
      saldo = saldo - valor,
      last_vale_day = case when valor > 0 then d else last_vale_day end,
      cortesia_tipo = coalesce(p_cort_tipo, cortesia_tipo),
      cortesia_item = coalesce(p_cort_item, cortesia_item),
      cortesia_day  = case when p_cort_item is not null then d else cortesia_day end
    where id = v.id;
  end if;

  insert into redemptions (voucher_id, day, unit, atendente, comanda, valor, cortesia_tipo, cortesia_item, bonus, conta)
  values (v.id, d, unit, trim(p_atendente), trim(p_comanda), valor,
          case when p_cort_item is not null then p_cort_tipo end, p_cort_item, coalesce(p_bonus,false),
          case when p_conta > 0 and p_conta < 100000 then round(p_conta,2) end);
  return find_voucher(v.code);
end $$;

-- ---------- Permissões ----------
revoke all on function create_online_order(text, text, text, text, int, boolean, boolean, boolean, text) from public, anon, authenticated;
grant execute on function create_online_order(text, text, text, text, int, boolean, boolean, boolean, text) to service_role;
grant execute on function sales_status, voucher_public to anon, authenticated;
revoke all on function redeem(text, numeric, text, text, boolean, text, text, numeric), find_voucher(text) from public, anon;
grant execute on function redeem(text, numeric, text, text, boolean, text, text, numeric), find_voucher(text) to authenticated;

select 'Atualização 10 aplicada: Natal R$ 200 → R$ 250, vendas de 03/12 a 25/12' as resultado;
