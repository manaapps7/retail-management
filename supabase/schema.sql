-- Retail Management System: Supabase schema
-- Run this in the Supabase SQL editor (once).
-- Model: one user = one business (1:1). Every row is scoped to the owner's auth.users id.

create extension if not exists "pgcrypto";

-- ---------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------

-- One business per user (user_id is the primary key => strict 1:1)
create table if not exists public.businesses (
    user_id        uuid primary key references auth.users(id) on delete cascade,
    name           text not null,
    owner_name     text,
    phone          text,
    email          text,
    address        text,
    gstin          text,
    currency       text not null default 'INR',
    invoice_prefix text not null default 'INV',
    next_invoice_no bigint not null default 1,
    created_at     timestamptz not null default now(),
    updated_at     timestamptz not null default now()
);

create table if not exists public.stock_items (
    id            uuid primary key default gen_random_uuid(),
    user_id       uuid not null references auth.users(id) on delete cascade,
    name          text not null,
    sku           text,
    description   text,
    unit          text not null default 'pcs',
    price         numeric(12,2) not null check (price >= 0),
    cost_price    numeric(12,2) check (cost_price >= 0),
    tax_percent   numeric(5,2) not null default 0 check (tax_percent >= 0 and tax_percent <= 100),
    quantity      numeric(12,3) not null default 0 check (quantity >= 0),
    low_stock_threshold numeric(12,3) not null default 0,
    is_active     boolean not null default true,
    created_at    timestamptz not null default now(),
    updated_at    timestamptz not null default now()
);
create unique index if not exists stock_items_user_sku_uq
    on public.stock_items (user_id, sku) where sku is not null;
create index if not exists stock_items_user_idx on public.stock_items (user_id);

-- Customers are identified by phone number (unique per business)
create table if not exists public.customers (
    id          uuid primary key default gen_random_uuid(),
    user_id     uuid not null references auth.users(id) on delete cascade,
    name        text not null,
    phone       text not null,            -- stored in E.164 (e.g. +919876543210)
    email       text,
    address     text,
    created_at  timestamptz not null default now(),
    updated_at  timestamptz not null default now(),
    unique (user_id, phone)
);
create index if not exists customers_user_idx on public.customers (user_id);

create table if not exists public.invoices (
    id             uuid primary key default gen_random_uuid(),
    user_id        uuid not null references auth.users(id) on delete cascade,
    customer_id    uuid not null references public.customers(id),
    invoice_number text not null,
    status         text not null default 'issued'
                   check (status in ('issued','paid','cancelled')),
    payment_method text,
    subtotal       numeric(12,2) not null default 0,
    discount       numeric(12,2) not null default 0,
    tax_total      numeric(12,2) not null default 0,
    total          numeric(12,2) not null default 0,
    notes          text,
    pdf_path       text,                  -- path inside the storage bucket
    whatsapp_status text not null default 'not_sent'
                   check (whatsapp_status in ('not_sent','sent','failed')),
    whatsapp_message_id text,
    whatsapp_error text,
    created_at     timestamptz not null default now(),
    updated_at     timestamptz not null default now(),
    unique (user_id, invoice_number)
);
create index if not exists invoices_user_idx on public.invoices (user_id, created_at desc);
create index if not exists invoices_customer_idx on public.invoices (customer_id);

create table if not exists public.invoice_items (
    id           uuid primary key default gen_random_uuid(),
    invoice_id   uuid not null references public.invoices(id) on delete cascade,
    user_id      uuid not null references auth.users(id) on delete cascade,
    stock_item_id uuid references public.stock_items(id) on delete set null,
    name         text not null,            -- snapshot of item name at sale time
    unit         text not null default 'pcs',
    quantity     numeric(12,3) not null check (quantity > 0),
    unit_price   numeric(12,2) not null check (unit_price >= 0),
    tax_percent  numeric(5,2) not null default 0,
    line_subtotal numeric(12,2) not null,
    line_tax     numeric(12,2) not null,
    line_total   numeric(12,2) not null
);
create index if not exists invoice_items_invoice_idx on public.invoice_items (invoice_id);

-- ---------------------------------------------------------------
-- updated_at trigger
-- ---------------------------------------------------------------
create or replace function public.set_updated_at() returns trigger
language plpgsql as $$
begin
    new.updated_at = now();
    return new;
end $$;

do $$
declare t text;
begin
    foreach t in array array['businesses','stock_items','customers','invoices'] loop
        execute format('drop trigger if exists trg_%1$s_updated on public.%1$s', t);
        execute format('create trigger trg_%1$s_updated before update on public.%1$s
                        for each row execute function public.set_updated_at()', t);
    end loop;
end $$;

-- ---------------------------------------------------------------
-- Atomic invoice creation
--   * upserts customer by phone
--   * locks stock rows, checks availability, decrements stock
--   * allocates the next invoice number
--   * inserts invoice + items with computed totals
-- p_items: [{"stock_item_id": "...", "quantity": 2, "unit_price": 10.5 (optional)}]
-- ---------------------------------------------------------------
create or replace function public.create_invoice(
    p_user_id        uuid,
    p_customer_name  text,
    p_customer_phone text,
    p_items          jsonb,
    p_discount       numeric default 0,
    p_payment_method text default null,
    p_notes          text default null
) returns uuid
language plpgsql
as $$
declare
    v_customer_id uuid;
    v_invoice_id  uuid := gen_random_uuid();
    v_prefix      text;
    v_no          bigint;
    v_item        jsonb;
    v_stock       public.stock_items%rowtype;
    v_qty         numeric;
    v_price       numeric;
    v_line_sub    numeric;
    v_line_tax    numeric;
    v_subtotal    numeric := 0;
    v_tax_total   numeric := 0;
    v_total       numeric;
begin
    if p_items is null or jsonb_array_length(p_items) = 0 then
        raise exception 'Invoice must contain at least one item' using errcode = 'P0001';
    end if;

    -- customer: find-or-create by phone, refresh name if provided
    insert into public.customers (user_id, name, phone)
    values (p_user_id, p_customer_name, p_customer_phone)
    on conflict (user_id, phone) do update set name = excluded.name
    returning id into v_customer_id;

    -- allocate invoice number (row lock on the business serialises concurrent calls)
    update public.businesses
       set next_invoice_no = next_invoice_no + 1
     where user_id = p_user_id
    returning invoice_prefix, next_invoice_no - 1 into v_prefix, v_no;

    if v_no is null then
        raise exception 'Business profile not found. Create your business first.' using errcode = 'P0002';
    end if;

    insert into public.invoices (id, user_id, customer_id, invoice_number, payment_method, notes)
    values (v_invoice_id, p_user_id, v_customer_id,
            v_prefix || '-' || lpad(v_no::text, 5, '0'), p_payment_method, p_notes);

    for v_item in select * from jsonb_array_elements(p_items) loop
        v_qty := (v_item->>'quantity')::numeric;
        if v_qty is null or v_qty <= 0 then
            raise exception 'Item quantity must be greater than zero' using errcode = 'P0001';
        end if;

        select * into v_stock
          from public.stock_items
         where id = (v_item->>'stock_item_id')::uuid
           and user_id = p_user_id
           and is_active
         for update;

        if not found then
            raise exception 'Stock item % not found', v_item->>'stock_item_id' using errcode = 'P0002';
        end if;
        if v_stock.quantity < v_qty then
            raise exception 'Insufficient stock for "%": available %, requested %',
                v_stock.name, v_stock.quantity, v_qty using errcode = 'P0003';
        end if;

        v_price    := coalesce((v_item->>'unit_price')::numeric, v_stock.price);
        v_line_sub := round(v_qty * v_price, 2);
        v_line_tax := round(v_line_sub * v_stock.tax_percent / 100, 2);

        update public.stock_items set quantity = quantity - v_qty where id = v_stock.id;

        insert into public.invoice_items
            (invoice_id, user_id, stock_item_id, name, unit, quantity, unit_price,
             tax_percent, line_subtotal, line_tax, line_total)
        values
            (v_invoice_id, p_user_id, v_stock.id, v_stock.name, v_stock.unit, v_qty, v_price,
             v_stock.tax_percent, v_line_sub, v_line_tax, v_line_sub + v_line_tax);

        v_subtotal  := v_subtotal + v_line_sub;
        v_tax_total := v_tax_total + v_line_tax;
    end loop;

    v_total := v_subtotal + v_tax_total - coalesce(p_discount, 0);
    if v_total < 0 then
        raise exception 'Discount cannot exceed the invoice total' using errcode = 'P0001';
    end if;

    update public.invoices
       set subtotal = v_subtotal, tax_total = v_tax_total,
           discount = coalesce(p_discount, 0), total = v_total
     where id = v_invoice_id;

    return v_invoice_id;
end $$;

-- ---------------------------------------------------------------
-- Cancel an invoice and put the stock back (atomic)
-- ---------------------------------------------------------------
create or replace function public.cancel_invoice(p_user_id uuid, p_invoice_id uuid)
returns void
language plpgsql
as $$
declare
    v_status text;
begin
    select status into v_status
      from public.invoices
     where id = p_invoice_id and user_id = p_user_id
     for update;

    if not found then
        raise exception 'Invoice not found' using errcode = 'P0002';
    end if;
    if v_status = 'cancelled' then
        return;
    end if;

    update public.stock_items s
       set quantity = s.quantity + i.quantity
      from public.invoice_items i
     where i.invoice_id = p_invoice_id
       and i.stock_item_id = s.id
       and s.user_id = p_user_id;

    update public.invoices set status = 'cancelled' where id = p_invoice_id;
end $$;

-- ---------------------------------------------------------------
-- Row Level Security
-- The API uses the service-role key and always filters by the verified user id,
-- but RLS is enabled as defence-in-depth so the tables are never open to the
-- public anon key.
-- ---------------------------------------------------------------
alter table public.businesses     enable row level security;
alter table public.stock_items    enable row level security;
alter table public.customers      enable row level security;
alter table public.invoices       enable row level security;
alter table public.invoice_items  enable row level security;

drop policy if exists "own business"      on public.businesses;
drop policy if exists "own stock"         on public.stock_items;
drop policy if exists "own customers"     on public.customers;
drop policy if exists "own invoices"      on public.invoices;
drop policy if exists "own invoice items" on public.invoice_items;

create policy "own business"      on public.businesses     for all using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "own stock"         on public.stock_items    for all using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "own customers"     on public.customers      for all using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "own invoices"      on public.invoices       for all using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "own invoice items" on public.invoice_items  for all using (user_id = auth.uid()) with check (user_id = auth.uid());

-- Lock the functions down so only the backend (service role) can call them.
revoke execute on function public.create_invoice(uuid,text,text,jsonb,numeric,text,text) from public, anon, authenticated;
revoke execute on function public.cancel_invoice(uuid,uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------
-- Storage: create a PRIVATE bucket named "receipts" (Dashboard -> Storage,
-- or run the statement below). PDFs are served to customers via signed URLs.
-- ---------------------------------------------------------------
insert into storage.buckets (id, name, public)
values ('receipts', 'receipts', false)
on conflict (id) do nothing;
