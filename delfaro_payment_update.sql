-- DELFARO payment methods + editable wallet top-ups
-- Run once in Supabase SQL Editor.

alter table public.wallet_transactions
  drop constraint if exists wallet_transactions_payment_method_check;
alter table public.wallet_transactions
  add constraint wallet_transactions_payment_method_check
  check (payment_method in ('cash','card','card_to_card','account','admin_adjustment'));

alter table public.sales
  add column if not exists card_to_card_received numeric(14,0) not null default 0;

create or replace function public.delfaro_wallet_topup(
  p_customer_id uuid, p_amount numeric, p_method text, p_note text default ''
) returns jsonb language plpgsql security definer set search_path=public as $$
declare v_id uuid;
begin
  if not public.delfaro_staff() then raise exception 'اجازه ثبت شارژ ندارید'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'مبلغ شارژ نامعتبر است'; end if;
  if p_method not in ('cash','card','card_to_card') then raise exception 'روش پرداخت نامعتبر است'; end if;
  perform 1 from public.customers where id=p_customer_id for update;
  if not found then raise exception 'مشتری پیدا نشد'; end if;
  update public.customers set balance=balance+p_amount where id=p_customer_id;
  insert into public.wallet_transactions(customer_id,type,amount,payment_method,description,created_by)
  values(p_customer_id,'topup',p_amount,p_method,coalesce(nullif(p_note,''),'شارژ حساب از صندوق'),auth.uid())
  returning id into v_id;
  return jsonb_build_object('transaction_id',v_id);
end; $$;

alter table public.wallet_transactions
  add column if not exists edited_at timestamptz,
  add column if not exists edited_by uuid references auth.users(id);

create or replace function public.delfaro_edit_topup(
  p_transaction_id uuid, p_amount numeric, p_method text, p_note text default ''
) returns jsonb language plpgsql security definer set search_path=public as $$
declare v_tx public.wallet_transactions%rowtype; v_delta numeric(14,0);
begin
  if not public.delfaro_staff() then raise exception 'فقط کارکنان مجاز می‌توانند شارژ را ویرایش کنند'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'مبلغ شارژ نامعتبر است'; end if;
  if p_method not in ('cash','card','card_to_card') then raise exception 'روش پرداخت نامعتبر است'; end if;
  select * into v_tx from public.wallet_transactions
    where id=p_transaction_id and type='topup'
      and coalesce(description,'') not ilike '%تسویه بدهی%'
    for update;
  if not found then raise exception 'شارژ قابل ویرایش پیدا نشد'; end if;
  perform 1 from public.customers where id=v_tx.customer_id for update;
  v_delta := p_amount-v_tx.amount;
  update public.customers set balance=balance+v_delta where id=v_tx.customer_id;
  update public.wallet_transactions
    set amount=p_amount, payment_method=p_method,
        description=coalesce(nullif(p_note,''),'شارژ حساب از صندوق'),
        edited_at=now(), edited_by=auth.uid()
    where id=p_transaction_id;
  return jsonb_build_object('transaction_id',p_transaction_id,'balance_change',v_delta);
end; $$;

create or replace function public.delfaro_create_sale(
  p_customer_id uuid, p_items jsonb, p_remainder_method text default 'cash'
) returns jsonb language plpgsql security definer set search_path=public as $$
declare
  v_sale uuid; v_total numeric(14,0):=0; v_line numeric(14,0); v_qty integer;
  v_item jsonb; v_product public.menu_items%rowtype; v_stock public.inventory%rowtype;
  v_balance numeric(14,0); v_wallet_used numeric(14,0); v_remaining numeric(14,0);
  v_debt_added numeric(14,0):=0; v_cash_received numeric(14,0):=0;
  v_card_received numeric(14,0):=0; v_transfer_received numeric(14,0):=0;
begin
  if not public.delfaro_staff() then raise exception 'اجازه ثبت فروش ندارید'; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items)=0 then raise exception 'سبد خرید خالی است'; end if;
  perform 1 from public.customers where id=p_customer_id for update;
  if not found then raise exception 'مشتری پیدا نشد'; end if;
  for v_item in select * from jsonb_array_elements(p_items) loop
    v_qty := (v_item->>'quantity')::integer;
    if v_qty <= 0 then raise exception 'تعداد کالا نامعتبر است'; end if;
    select * into v_product from public.menu_items where id=(v_item->>'product_id')::uuid and active=true;
    if not found then raise exception 'کالا موجود نیست یا غیرفعال است'; end if;
    v_line := v_product.price * v_qty; v_total := v_total + v_line;
  end loop;
  select least(greatest(balance,0),v_total) into v_wallet_used from public.customers where id=p_customer_id;
  v_remaining := v_total-v_wallet_used;
  if v_remaining>0 and p_remainder_method not in ('cash','card','card_to_card','account') then raise exception 'روش پرداخت باقی مبلغ را انتخاب کنید'; end if;
  if v_remaining>0 and p_remainder_method='account' then v_debt_added := v_remaining; end if;
  if v_remaining>0 and p_remainder_method='cash' then v_cash_received := v_remaining; end if;
  if v_remaining>0 and p_remainder_method='card' then v_card_received := v_remaining; end if;
  if v_remaining>0 and p_remainder_method='card_to_card' then v_transfer_received := v_remaining; end if;
  insert into public.sales(customer_id,total,created_by,debt_amount,cash_received,card_received,card_to_card_received)
    values(p_customer_id,v_total,auth.uid(),v_debt_added,v_cash_received,v_card_received,v_transfer_received) returning id into v_sale;
  for v_item in select * from jsonb_array_elements(p_items) loop
    v_qty := (v_item->>'quantity')::integer;
    select * into v_product from public.menu_items where id=(v_item->>'product_id')::uuid and active=true;
    select * into v_stock from public.inventory where product_id=v_product.id for update;
    if found then
      if v_stock.quantity < v_qty then raise exception 'موجودی % کافی نیست',v_product.name; end if;
      update public.inventory set quantity=quantity-v_qty,updated_at=now() where product_id=v_product.id;
    end if;
    v_line := v_product.price * v_qty;
    insert into public.sale_items(sale_id,product_id,product_name,unit_price,quantity,line_total)
      values(v_sale,v_product.id,v_product.name,v_product.price,v_qty,v_line);
  end loop;
  update public.customers set balance=balance-v_wallet_used-v_debt_added where id=p_customer_id returning balance into v_balance;
  if v_wallet_used>0 then
    insert into public.wallet_transactions(customer_id,type,amount,payment_method,description,created_by)
      values(p_customer_id,'sale',-v_wallet_used,'account','کسر از شارژ بابت خرید · فاکتور '||v_sale,auth.uid());
  end if;
  if v_debt_added>0 then
    insert into public.wallet_transactions(customer_id,type,amount,payment_method,description,created_by)
      values(p_customer_id,'sale',-v_debt_added,'account','بدهی خرید نسیه · فاکتور '||v_sale,auth.uid());
  end if;
  return jsonb_build_object('sale_id',v_sale,'total',v_total,'wallet_used',v_wallet_used,
    'remaining_paid',v_remaining,'remaining_method',case when v_remaining>0 then p_remainder_method else null end,
    'debt_added',v_debt_added,'balance',v_balance);
end; $$;

revoke all on function public.delfaro_wallet_topup(uuid,numeric,text,text) from public;
grant execute on function public.delfaro_wallet_topup(uuid,numeric,text,text) to authenticated;
revoke all on function public.delfaro_edit_topup(uuid,numeric,text,text) from public;
grant execute on function public.delfaro_edit_topup(uuid,numeric,text,text) to authenticated;
revoke all on function public.delfaro_create_sale(uuid,jsonb,text) from public;
grant execute on function public.delfaro_create_sale(uuid,jsonb,text) to authenticated;


-- Directly edit customer details and current balance (cashier/admin).
-- Balance changes are recorded in the wallet ledger as adjustment entries.
create or replace function public.delfaro_update_customer(
  p_customer_id uuid, p_name text, p_phone text, p_balance numeric
) returns jsonb language plpgsql security definer set search_path=public as $$
declare v_old_balance numeric(14,0); v_delta numeric(14,0); v_phone text;
begin
  if not public.delfaro_staff() then raise exception 'فقط کارکنان مجاز می‌توانند مشخصات مشتری را ویرایش کنند'; end if;
  if nullif(btrim(p_name),'') is null then raise exception 'نام مشتری نمی‌تواند خالی باشد'; end if;
  if p_balance is null then raise exception 'موجودی واردشده معتبر نیست'; end if;
  v_phone := nullif(btrim(coalesce(p_phone,'')),'');
  select balance into v_old_balance from public.customers where id=p_customer_id for update;
  if not found then raise exception 'مشتری پیدا نشد'; end if;
  v_delta := p_balance-v_old_balance;
  update public.customers set name=btrim(p_name), phone=v_phone, balance=p_balance where id=p_customer_id;
  if v_delta <> 0 then
    insert into public.wallet_transactions(customer_id,type,amount,payment_method,description,created_by)
    values(p_customer_id,'adjustment',v_delta,'admin_adjustment','اصلاح مستقیم موجودی توسط صندوق',auth.uid());
  end if;
  return jsonb_build_object('customer_id',p_customer_id,'old_balance',v_old_balance,'new_balance',p_balance,'balance_change',v_delta);
end; $$;
revoke all on function public.delfaro_update_customer(uuid,text,text,numeric) from public;
grant execute on function public.delfaro_update_customer(uuid,text,text,numeric) to authenticated;


-- Ensure cashiers and admins can read wallet ledger and consumed item details.
-- This does not grant access to inventory or manager sales reports.
drop policy if exists "staff read wallet ledger" on public.wallet_transactions;
create policy "staff read wallet ledger" on public.wallet_transactions
  for select to authenticated using (public.delfaro_staff());

drop policy if exists "staff read sales" on public.sales;
create policy "staff read sales" on public.sales
  for select to authenticated using (public.delfaro_staff());

drop policy if exists "staff read sale items" on public.sale_items;
create policy "staff read sale items" on public.sale_items
  for select to authenticated using (public.delfaro_staff());

grant select on public.wallet_transactions, public.sales, public.sale_items to authenticated;


-- مدیر می‌تواند یک ردیف گردش حساب را حذف کند؛ مانده مشتری هم به‌صورت اتمیک اصلاح می‌شود.
create or replace function public.delfaro_admin_delete_wallet_transaction(
  p_transaction_id uuid
) returns jsonb
language plpgsql
security definer
set search_path=public
as $$
declare
  v_tx public.wallet_transactions%rowtype;
  v_new_balance numeric(14,0);
begin
  if not public.is_delfaro_admin() then
    raise exception 'فقط مدیر اجازه حذف تراکنش را دارد';
  end if;

  select * into v_tx
  from public.wallet_transactions
  where id=p_transaction_id
  for update;

  if not found then raise exception 'تراکنش پیدا نشد'; end if;

  perform 1 from public.customers where id=v_tx.customer_id for update;
  if not found then raise exception 'مشتری پیدا نشد'; end if;

  update public.customers
    set balance=balance-v_tx.amount
    where id=v_tx.customer_id
    returning balance into v_new_balance;

  delete from public.wallet_transactions where id=p_transaction_id;

  return jsonb_build_object('transaction_id',p_transaction_id,'new_balance',v_new_balance);
end;
$$;

-- حذف دائمی مشتری و همه سوابق مالی/فروش او فقط برای مدیر.
create or replace function public.delfaro_admin_delete_customer(
  p_customer_id uuid
) returns jsonb
language plpgsql
security definer
set search_path=public
as $$
declare
  v_name text;
  v_sales_count integer;
  v_tx_count integer;
begin
  if not public.is_delfaro_admin() then
    raise exception 'فقط مدیر اجازه حذف دائمی مشتری را دارد';
  end if;

  select name into v_name
  from public.customers
  where id=p_customer_id
  for update;

  if not found then raise exception 'مشتری پیدا نشد'; end if;

  select count(*) into v_sales_count from public.sales where customer_id=p_customer_id;
  select count(*) into v_tx_count from public.wallet_transactions where customer_id=p_customer_id;

  delete from public.wallet_transactions where customer_id=p_customer_id;
  delete from public.sales where customer_id=p_customer_id;
  delete from public.customers where id=p_customer_id;

  return jsonb_build_object('customer_id',p_customer_id,'deleted_name',v_name,
    'deleted_sales',v_sales_count,'deleted_transactions',v_tx_count);
end;
$$;

revoke all on function public.delfaro_admin_delete_wallet_transaction(uuid) from public;
grant execute on function public.delfaro_admin_delete_wallet_transaction(uuid) to authenticated;
revoke all on function public.delfaro_admin_delete_customer(uuid) from public;
grant execute on function public.delfaro_admin_delete_customer(uuid) to authenticated;
