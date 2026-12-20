-- DELFARO: prevent duplicate customer names (independent of phone number).
-- Run this migration in Supabase SQL Editor after reviewing any duplicate-name report.
create or replace function public.delfaro_normalize_customer_name(p_name text)
returns text
language sql
immutable
parallel safe
as $$
  select lower(
    btrim(
      regexp_replace(
        replace(replace(replace(coalesce(p_name, ''), 'ي', 'ی'), 'ك', 'ک'), chr(8204), ' '),
        '[[:space:]]+', ' ', 'g'
      )
    )
  );
$$;

do $$
declare
  duplicate_names text;
begin
  select string_agg(names, E'\n')
    into duplicate_names
  from (
    select string_agg(name, ' / ' order by name) as names
    from public.customers
    group by public.delfaro_normalize_customer_name(name)
    having count(*) > 1
  ) duplicates;

  if duplicate_names is not null then
    raise exception 'نام مشتری تکراری وجود دارد. ابتدا این موارد را دستی بررسی و اصلاح کنید: %', duplicate_names;
  end if;
end;
$$;

create unique index if not exists customers_name_normalized_unique
  on public.customers (public.delfaro_normalize_customer_name(name));
