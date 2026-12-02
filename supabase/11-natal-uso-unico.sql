-- =====================================================================
-- 11: Cartão Presente de Natal de USO ÚNICO (02/12/2026)
--
-- O Cartão de Natal (R$ 250) é usado inteiro numa única conta.
-- Se a conta der menos que o saldo, a diferença não fica guardada e não vira troco:
-- o cartão fica com saldo zero depois do uso. Fica registrado quanto foi perdido.
-- Os vales da Black continuam como estão (saldo guardado para outra visita).
--
-- Cole tudo no SQL Editor do Supabase e clique em Run. Não apaga dados.
-- =====================================================================

alter table redemptions add column if not exists perdido numeric(10,2) not null default 0;

create or replace function redeem(p_code text, p_valor numeric, p_cort_tipo text, p_cort_item text,
                                  p_bonus boolean, p_comanda text, p_atendente text, p_conta numeric default null)
returns json language plpgsql security definer set search_path = public as $$
declare v vouchers; d date := today_br(); unit text; why text; valor numeric := round(coalesce(p_valor,0),2); perdido numeric := 0;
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
    perdido := case when v.perks then 0 else greatest(v.saldo - valor, 0) end;
    update vouchers set
      saldo = case when v.perks then saldo - valor else 0 end,
      last_vale_day = case when valor > 0 then d else last_vale_day end,
      cortesia_tipo = coalesce(p_cort_tipo, cortesia_tipo),
      cortesia_item = coalesce(p_cort_item, cortesia_item),
      cortesia_day  = case when p_cort_item is not null then d else cortesia_day end
    where id = v.id;
  end if;

  insert into redemptions (voucher_id, day, unit, atendente, comanda, valor, perdido, cortesia_tipo, cortesia_item, bonus, conta)
  values (v.id, d, unit, trim(p_atendente), trim(p_comanda), valor, perdido,
          case when p_cort_item is not null then p_cort_tipo end, p_cort_item, coalesce(p_bonus,false),
          case when p_conta > 0 and p_conta < 100000 then round(p_conta,2) end);
  return find_voucher(v.code);
end $$;

-- Desfazer um uso devolve também o que tinha sido perdido (cartão volta ao saldo de antes)
create or replace function undo_redemption(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
declare r redemptions;
begin
  if coalesce(my_role(),'') not in ('unit','admin') then raise exception 'SEM_PERMISSAO'; end if;
  select * into r from redemptions where id = p_id and undone_at is null for update;
  if not found then raise exception 'USO_NAO_ENCONTRADO'; end if;
  if not is_admin() and (r.unit <> my_unit() or r.created_at < now() - interval '30 minutes') then
    raise exception 'DESFAZER_SO_ADMIN';
  end if;
  update vouchers set
    saldo = saldo + r.valor + coalesce(r.perdido, 0),
    bonus_day = case when r.bonus then null else bonus_day end,
    cortesia_day  = case when r.cortesia_item is not null then null else cortesia_day end,
    cortesia_tipo = case when r.cortesia_item is not null then null else cortesia_tipo end,
    cortesia_item = case when r.cortesia_item is not null then null else cortesia_item end,
    last_vale_day = case when r.valor > 0 then
      (select max(day) from redemptions x where x.voucher_id = r.voucher_id and x.id <> r.id and x.valor > 0 and x.undone_at is null)
      else last_vale_day end
  where id = r.voucher_id;
  update redemptions set undone_at = now() where id = p_id;
end $$;

revoke all on function redeem(text, numeric, text, text, boolean, text, text, numeric), undo_redemption(bigint) from public, anon;
grant execute on function redeem(text, numeric, text, text, boolean, text, text, numeric), undo_redemption(bigint) to authenticated;

select 'Atualização 11 aplicada: Cartão de Natal de uso único' as resultado;
