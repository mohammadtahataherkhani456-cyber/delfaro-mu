-- DELFARO: schema + Row Level Security
-- در Supabase > SQL Editor اجرا شود.
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  role text not null default 'customer' check (role in ('customer','admin')),
  created_at timestamptz not null default now()
);

create or replace function public.is_delfaro_admin()
returns boolean language sql stable security definer
set search_path = public
as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and role = 'admin'
  );
$$;

alter table public.profiles enable row level security;
drop policy if exists "profile read own" on public.profiles;
create policy "profile read own" on public.profiles
for select to authenticated using (id = auth.uid() or public.is_delfaro_admin());

create or replace function public.handle_new_delfaro_user()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  insert into public.profiles(id, role) values (new.id, 'customer')
  on conflict (id) do nothing;
  return new;
end;
$$;
drop trigger if exists on_auth_user_created_delfaro on auth.users;
create trigger on_auth_user_created_delfaro
after insert on auth.users
for each row execute procedure public.handle_new_delfaro_user();

create table if not exists public.menu_items (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  category text not null,
  price numeric(12,0) not null default 0 check (price >= 0),
  description text not null default '',
  image_url text,
  active boolean not null default true,
  sort_order integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.menu_items enable row level security;
drop policy if exists "public can read active menu" on public.menu_items;
create policy "public can read active menu" on public.menu_items
for select to anon, authenticated using (active = true);
drop policy if exists "admins can manage menu" on public.menu_items;
create policy "admins can manage menu" on public.menu_items
for all to authenticated using (public.is_delfaro_admin())
with check (public.is_delfaro_admin());

-- تصاویر: یک bucket عمومی برای مشاهده تصاویر، اما آپلود/حذف فقط مدیر
insert into storage.buckets (id, name, public)
values ('menu-images', 'menu-images', true)
on conflict (id) do update set public = true;
drop policy if exists "public read menu images" on storage.objects;
create policy "public read menu images" on storage.objects
for select to anon, authenticated using (bucket_id = 'menu-images');
drop policy if exists "admins upload menu images" on storage.objects;
create policy "admins upload menu images" on storage.objects
for insert to authenticated with check (bucket_id = 'menu-images' and public.is_delfaro_admin());
drop policy if exists "admins update menu images" on storage.objects;
create policy "admins update menu images" on storage.objects
for update to authenticated using (bucket_id = 'menu-images' and public.is_delfaro_admin())
with check (bucket_id = 'menu-images' and public.is_delfaro_admin());
drop policy if exists "admins delete menu images" on storage.objects;
create policy "admins delete menu images" on storage.objects
for delete to authenticated using (bucket_id = 'menu-images' and public.is_delfaro_admin());

-- پس از ساخت حساب مدیر در Authentication > Users، ایمیل را جایگزین کنید و این دستور را اجرا کنید:
-- update public.profiles
-- set role = 'admin'
-- where id = (select id from auth.users where email = 'YOUR_ADMIN_EMAIL');

-- ==================== DELFARO POS / CUSTOMER WALLET / INVENTORY ====================
-- Run this whole script in Supabase SQL Editor. Staff users must be created in
-- Authentication > Users, then assigned role 'cashier' or 'admin' below.

-- Extend the profile roles to include cashier.
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check
  check (role in ('customer','cashier','admin'));

create or replace function public.delfaro_staff()
returns boolean language sql stable security definer set search_path=public as $$
  select exists(select 1 from public.profiles where id=auth.uid() and role in ('cashier','admin'));
$$;

create table if not exists public.customers (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  phone text,
  balance numeric(14,0) not null default 0,
  created_by uuid references auth.users(id),
  created_at timestamptz not null default now()
);
create unique index if not exists customers_phone_unique on public.customers(phone) where phone is not null and phone <> '';
alter table public.customers enable row level security;
drop policy if exists "staff read customers" on public.customers;
create policy "staff read customers" on public.customers for select to authenticated using (public.delfaro_staff());
drop policy if exists "staff create customers" on public.customers;
create policy "staff create customers" on public.customers for insert to authenticated with check (public.delfaro_staff() and created_by=auth.uid());
drop policy if exists "admin update customers" on public.customers;
create policy "admin update customers" on public.customers for update to authenticated using (public.is_delfaro_admin()) with check (public.is_delfaro_admin());

create table if not exists public.inventory (
  id uuid primary key default gen_random_uuid(),
  product_id uuid not null unique references public.menu_items(id) on delete cascade,
  quantity integer not null default 0 check (quantity >= 0),
  cost_price numeric(14,0) not null default 0 check (cost_price >= 0),
  updated_at timestamptz not null default now()
);
alter table public.inventory enable row level security;
drop policy if exists "admin manage inventory" on public.inventory;
create policy "admin manage inventory" on public.inventory for all to authenticated
  using (public.is_delfaro_admin()) with check (public.is_delfaro_admin());

create table if not exists public.wallet_transactions (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid not null references public.customers(id),
  type text not null check (type in ('topup','sale','adjustment')),
  amount numeric(14,0) not null check (amount <> 0),
  payment_method text check (payment_method in ('cash','card','account','admin_adjustment')),
  description text not null default '',
  created_by uuid references auth.users(id),
  created_at timestamptz not null default now()
);
alter table public.wallet_transactions enable row level security;
drop policy if exists "staff read wallet ledger" on public.wallet_transactions;
create policy "staff read wallet ledger" on public.wallet_transactions for select to authenticated using (public.delfaro_staff());

create table if not exists public.sales (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid not null references public.customers(id),
  total numeric(14,0) not null check (total > 0),
  created_by uuid references auth.users(id),
  created_at timestamptz not null default now()
);
create table if not exists public.sale_items (
  id uuid primary key default gen_random_uuid(),
  sale_id uuid not null references public.sales(id) on delete cascade,
  product_id uuid not null references public.menu_items(id),
  product_name text not null,
  unit_price numeric(14,0) not null,
  quantity integer not null check (quantity > 0),
  line_total numeric(14,0) not null
);
alter table public.sales enable row level security;
alter table public.sale_items enable row level security;
drop policy if exists "staff read sales" on public.sales;
create policy "staff read sales" on public.sales for select to authenticated using (public.delfaro_staff());
drop policy if exists "staff read sale items" on public.sale_items;
create policy "staff read sale items" on public.sale_items for select to authenticated using (public.delfaro_staff());

-- Cashier records money received at the counter. Positive amount reduces debt or adds credit.
create or replace function public.delfaro_wallet_topup(
  p_customer_id uuid, p_amount numeric, p_method text, p_note text default ''
) returns jsonb language plpgsql security definer set search_path=public as $$
declare v_id uuid;
begin
  if not public.delfaro_staff() then raise exception 'اجازه ثبت شارژ ندارید'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'مبلغ شارژ نامعتبر است'; end if;
  if p_method not in ('cash','card') then raise exception 'روش پرداخت نامعتبر است'; end if;
  perform 1 from public.customers where id=p_customer_id for update;
  if not found then raise exception 'مشتری پیدا نشد'; end if;
  update public.customers set balance=balance+p_amount where id=p_customer_id;
  insert into public.wallet_transactions(customer_id,type,amount,payment_method,description,created_by)
  values(p_customer_id,'topup',p_amount,p_method,coalesce(nullif(p_note,''),'شارژ حساب از صندوق'),auth.uid()) returning id into v_id;
  return jsonb_build_object('transaction_id',v_id);
end; $$;

-- Cashier posts consumed items to the customer's account. A negative balance is debt.
-- If an inventory row exists, stock is checked and decremented atomically.
-- Keep the original wallet amount separate from deferred debt.
alter table public.sales
  add column if not exists debt_amount numeric(14,0) not null default 0,
  add column if not exists cash_received numeric(14,0) not null default 0,
  add column if not exists card_received numeric(14,0) not null default 0;

drop function if exists public.delfaro_create_sale(uuid,jsonb);
create or replace function public.delfaro_create_sale(
  p_customer_id uuid, p_items jsonb, p_remainder_method text default 'cash'
) returns jsonb language plpgsql security definer set search_path=public as $
declare
  v_sale uuid; v_total numeric(14,0):=0; v_line numeric(14,0); v_qty integer;
  v_item jsonb; v_product public.menu_items%rowtype; v_stock public.inventory%rowtype;
  v_balance numeric(14,0); v_wallet_used numeric(14,0); v_remaining numeric(14,0);
  v_debt_added numeric(14,0):=0; v_cash_received numeric(14,0):=0; v_card_received numeric(14,0):=0;
begin
  if not public.delfaro_staff() then raise exception 'اجازه ثبت فروش ندارید'; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items)=0 then
    raise exception 'سبد خرید خالی است';
  end if;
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
  if v_remaining>0 and p_remainder_method not in ('cash','card','account') then raise exception 'روش پرداخت باقی مبلغ را انتخاب کنید'; end if;
  if v_remaining>0 and p_remainder_method='account' then v_debt_added := v_remaining; end if;
  if v_remaining>0 and p_remainder_method='cash' then v_cash_received := v_remaining; end if;
  if v_remaining>0 and p_remainder_method='card' then v_card_received := v_remaining; end if;
  insert into public.sales(customer_id,total,created_by,debt_amount,cash_received,card_received)
    values(p_customer_id,v_total,auth.uid(),v_debt_added,v_cash_received,v_card_received) returning id into v_sale;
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
end; $;

revoke all on function public.delfaro_wallet_topup(uuid,numeric,text,text) from public;
grant execute on function public.delfaro_wallet_topup(uuid,numeric,text,text) to authenticated;
revoke all on function public.delfaro_create_sale(uuid,jsonb,text) from public;
grant execute on function public.delfaro_create_sale(uuid,jsonb,text) to authenticated;

-- After creating staff accounts under Authentication > Users, assign roles using their email:
-- UPDATE public.profiles SET role='admin' WHERE id=(SELECT id FROM auth.users WHERE email='MANAGER_EMAIL');
-- UPDATE public.profiles SET role='cashier' WHERE id=(SELECT id FROM auth.users WHERE email='CASHIER_EMAIL');
