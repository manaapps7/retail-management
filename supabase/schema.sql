-- Retail Management System: Supabase schema
-- Run this in the Supabase SQL editor (once) for a fresh database.
-- For existing databases, run supabase/migrations/20261227_stock_history_dashboard_filters.sql instead.
-- Model: one user = one business (1:1). Every row is scoped to the owner's auth.users id.

create extension if not exists "pgcrypto";

-- ---------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------

-- One business per user (user_id is the primary key => strict 1:1)
create table if not exists public.businesses (
    user_id        uuid primary key references auth.users(id) on delete cascade,
    name           text not null,
    slogan         text check (char_length(slogan) <= 120),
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
    cost_price    numeric(12,2) not null check (cost_price >= 0),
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
    round_off      numeric(6,2) not null default 0,
    total          numeric(12,2) not null default 0,
    notes          text,
    created_at     timestamptz not null default now(),
    updated_at     timestamptz not null default now(),
    unique (user_id, invoice_number)
);
create index if not exists invoices_user_idx on public.invoices (user_id, created_at desc);
create index if not exists invoices_user_status_created_idx on public.invoices (user_id, status, created_at desc);
create index if not exists invoices_user_payment_idx on public.invoices (user_id, payment_method) where payment_method is not null;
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

-- Stock movement ledger: tracks initial stock, manual additions/decreases with comments,
-- and invoice debits/restores (single entry per invoice + stock item).
create table if not exists public.stock_history (
    id              uuid primary key default gen_random_uuid(),
    user_id         uuid not null references auth.users(id) on delete cascade,
    stock_item_id   uuid references public.stock_items(id) on delete set null,
    item_name       text not null,         -- snapshot so history survives item deletion
    unit            text not null default 'pcs',
    change_type     text not null
                    check (change_type in ('initial','added','decreased','invoice_debit','invoice_restore')),
    quantity_change numeric(12,3) not null, -- signed (+ added/restored, - decreased/debited)
    quantity_before numeric(12,3) not null,
    quantity_after  numeric(12,3) not null,
    invoice_id      uuid references public.invoices(id) on delete set null,
    invoice_number  text,                   -- snapshot so history survives cancelled invoice deletion
    comment         text,
    created_at      timestamptz not null default now()
);
create index if not exists stock_history_user_created_idx
    on public.stock_history (user_id, created_at desc);
create index if not exists stock_history_user_item_idx
    on public.stock_history (user_id, stock_item_id, created_at desc);
create index if not exists stock_history_invoice_idx
    on public.stock_history (invoice_id) where invoice_id is not null;
create unique index if not exists stock_history_inv_item_type_uq
    on public.stock_history (invoice_id, stock_item_id, change_type)
    where invoice_id is not null and stock_item_id is not null;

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
--   * logs a single stock_history debit entry per (invoice, stock_item)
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
    v_invoice_no  text;
    v_item        jsonb;
    v_stock       public.stock_items%rowtype;
    v_qty         numeric;
    v_new_qty     numeric;
    v_price       numeric;
    v_line_sub    numeric;
    v_line_tax    numeric;
    v_subtotal    numeric := 0;
    v_tax_total   numeric := 0;
    v_raw_total   numeric;
    v_round_off   numeric;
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

    v_invoice_no := v_prefix || '-' || lpad(v_no::text, 5, '0');

    insert into public.invoices (id, user_id, customer_id, invoice_number, payment_method, notes)
    values (v_invoice_id, p_user_id, v_customer_id, v_invoice_no, p_payment_method, p_notes);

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
        v_new_qty  := v_stock.quantity - v_qty;

        update public.stock_items set quantity = v_new_qty where id = v_stock.id;

        -- Single consolidated stock_history entry per (invoice, stock_item)
        insert into public.stock_history
            (user_id, stock_item_id, item_name, unit, change_type,
             quantity_change, quantity_before, quantity_after,
             invoice_id, invoice_number, comment)
        values
            (p_user_id, v_stock.id, v_stock.name, v_stock.unit, 'invoice_debit',
             -v_qty, v_stock.quantity, v_new_qty,
             v_invoice_id, v_invoice_no, 'Debited by invoice ' || v_invoice_no)
        on conflict (invoice_id, stock_item_id, change_type)
            where invoice_id is not null and stock_item_id is not null
        do update set
            quantity_change = public.stock_history.quantity_change - v_qty,
            quantity_after  = excluded.quantity_after;

        insert into public.invoice_items
            (invoice_id, user_id, stock_item_id, name, unit, quantity, unit_price,
             tax_percent, line_subtotal, line_tax, line_total)
        values
            (v_invoice_id, p_user_id, v_stock.id, v_stock.name, v_stock.unit, v_qty, v_price,
             v_stock.tax_percent, v_line_sub, v_line_tax, v_line_sub + v_line_tax);

        v_subtotal  := v_subtotal + v_line_sub;
        v_tax_total := v_tax_total + v_line_tax;
    end loop;

    v_raw_total := v_subtotal + v_tax_total - coalesce(p_discount, 0);
    if v_raw_total < 0 then
        raise exception 'Discount cannot exceed the invoice total' using errcode = 'P0001';
    end if;
    v_total     := round(v_raw_total);
    v_round_off := round(v_total - v_raw_total, 2);

    update public.invoices
       set subtotal = v_subtotal, tax_total = v_tax_total,
           discount = coalesce(p_discount, 0),
           round_off = v_round_off,
           total = v_total
     where id = v_invoice_id;

    return v_invoice_id;
end $$;

-- ---------------------------------------------------------------
-- Cancel an invoice and put the stock back (atomic + logs history)
-- ---------------------------------------------------------------
create or replace function public.cancel_invoice(p_user_id uuid, p_invoice_id uuid)
returns void
language plpgsql
as $$
declare
    v_status     text;
    v_invoice_no text;
    v_rec        record;
    v_stock      public.stock_items%rowtype;
    v_new_qty    numeric;
begin
    select status, invoice_number into v_status, v_invoice_no
      from public.invoices
     where id = p_invoice_id and user_id = p_user_id
     for update;

    if not found then
        raise exception 'Invoice not found' using errcode = 'P0002';
    end if;
    if v_status = 'cancelled' then
        return;
    end if;

    for v_rec in
        select i.stock_item_id, sum(i.quantity) as total_qty
          from public.invoice_items i
         where i.invoice_id = p_invoice_id
           and i.stock_item_id is not null
         group by i.stock_item_id
    loop
        select * into v_stock
          from public.stock_items
         where id = v_rec.stock_item_id and user_id = p_user_id
         for update;

        if found then
            v_new_qty := v_stock.quantity + v_rec.total_qty;
            update public.stock_items set quantity = v_new_qty where id = v_stock.id;

            insert into public.stock_history
                (user_id, stock_item_id, item_name, unit, change_type,
                 quantity_change, quantity_before, quantity_after,
                 invoice_id, invoice_number, comment)
            values
                (p_user_id, v_stock.id, v_stock.name, v_stock.unit, 'invoice_restore',
                 v_rec.total_qty, v_stock.quantity, v_new_qty,
                 p_invoice_id, v_invoice_no, 'Restored from cancelled invoice ' || v_invoice_no)
            on conflict (invoice_id, stock_item_id, change_type)
                where invoice_id is not null and stock_item_id is not null
            do update set
                quantity_change = public.stock_history.quantity_change + v_rec.total_qty,
                quantity_after  = excluded.quantity_after;
        end if;
    end loop;

    update public.invoices set status = 'cancelled' where id = p_invoice_id;
end $$;

-- ---------------------------------------------------------------
-- Fast, pre-aggregated dashboard summary (single DB round-trip)
-- ---------------------------------------------------------------
drop function if exists public.get_dashboard_summary(uuid, text, text);

create or replace function public.get_dashboard_summary(
    p_user_id uuid,
    p_range   text default '7d',
    p_tz      text default 'Asia/Kolkata',
    p_period  text default 'total'
) returns jsonb
language plpgsql
stable
as $$
declare
    v_tz           text := coalesce(nullif(btrim(p_tz), ''), 'Asia/Kolkata');
    v_period       text := lower(coalesce(nullif(btrim(p_period), ''), 'total'));
    v_today        date;
    v_start_date   date := null;
    v_end_date     date := null;
    v_period_label text;
    v_kpis         jsonb;
    v_chart        jsonb;
    v_methods      jsonb;
    v_recent       jsonb;
    v_low          jsonb;
begin
    -- Safely validate timezone string
    if not exists (select 1 from pg_timezone_names where name = v_tz) then
        v_tz := 'Asia/Kolkata';
    end if;
    v_today := (now() at time zone v_tz)::date;

    if v_period = 'today' then
        v_start_date   := v_today;
        v_end_date     := v_today;
        v_period_label := to_char(v_today, 'FMMon DD, YYYY');
    elsif v_period = 'yesterday' then
        v_start_date   := v_today - 1;
        v_end_date     := v_today - 1;
        v_period_label := to_char(v_today - 1, 'FMMon DD, YYYY');
    elsif v_period = 'last_week' then
        v_start_date   := v_today - 6;
        v_end_date     := v_today;
        v_period_label := to_char(v_start_date, 'FMMon DD') || ' - ' || to_char(v_end_date, 'FMMon DD, YYYY');
    elsif v_period = 'last_month' then
        v_start_date   := v_today - 29;
        v_end_date     := v_today;
        v_period_label := to_char(v_start_date, 'FMMon DD') || ' - ' || to_char(v_end_date, 'FMMon DD, YYYY');
    else
        v_period       := 'total';
        v_start_date   := null;
        v_end_date     := null;
        v_period_label := 'All Time';
    end if;

    with inv_period as (
        select
            count(*)::int as total_invoices,
            count(*) filter (where status <> 'cancelled')::int as live_count,
            count(*) filter (where status = 'paid')::int as paid_count,
            count(*) filter (where status = 'issued')::int as issued_count,
            count(*) filter (where status = 'cancelled')::int as cancelled_count,
            coalesce(sum(total) filter (where status <> 'cancelled'), 0) as billed_total,
            coalesce(sum(total) filter (where status = 'paid'), 0) as paid_total,
            coalesce(sum(total) filter (where status = 'issued'), 0) as due_total
        from public.invoices
        where user_id = p_user_id
          and (v_start_date is null or (created_at at time zone v_tz)::date between v_start_date and v_end_date)
    ),
    inv_today as (
        select
            coalesce(sum(total) filter (where status <> 'cancelled'), 0) as today_billed,
            count(*) filter (where status <> 'cancelled')::int as today_count
        from public.invoices
        where user_id = p_user_id
          and (created_at at time zone v_tz)::date = v_today
    ),
    sold_agg as (
        select
            coalesce(sum(ii.quantity), 0) as stock_sold_qty,
            coalesce(sum(ii.line_total), 0) as stock_sold_value
        from public.invoice_items ii
        join public.invoices i on i.id = ii.invoice_id
        where i.user_id = p_user_id
          and i.status <> 'cancelled'
          and (v_start_date is null or (i.created_at at time zone v_tz)::date between v_start_date and v_end_date)
    ),
    cust_agg as (
        select
            count(*)::int as customer_count,
            count(*) filter (
                where v_start_date is null or (created_at at time zone v_tz)::date between v_start_date and v_end_date
            )::int as new_customers_count
        from public.customers
        where user_id = p_user_id
    ),
    repeat_agg as (
        select count(*)::int as repeat_customers_count
        from (
            select customer_id
            from public.invoices
            where user_id = p_user_id and status <> 'cancelled'
            group by customer_id
            having count(*) >= 2
        ) r
    ),
    stock_added_agg as (
        select
            coalesce(sum(h.quantity_change), 0) as stock_added_qty,
            coalesce(sum(h.quantity_change * coalesce(si.price, 0)), 0) as stock_added_value,
            count(*)::int as stock_added_entries,
            count(distinct h.stock_item_id)::int as stock_added_items
        from public.stock_history h
        left join public.stock_items si on si.id = h.stock_item_id
        where h.user_id = p_user_id
          and h.change_type in ('initial', 'added')
          and (v_start_date is null or (h.created_at at time zone v_tz)::date between v_start_date and v_end_date)
    ),
    stock_agg as (
        select
            count(*)::int as stock_count,
            count(*) filter (where quantity <= 0)::int as out_of_stock_count,
            count(*) filter (
                where quantity > 0 and low_stock_threshold > 0 and quantity <= low_stock_threshold
            )::int as low_stock_count,
            coalesce(sum(quantity * price), 0) as stock_value
        from public.stock_items
        where user_id = p_user_id and is_active
    )
    select jsonb_build_object(
        'total_invoices', i.total_invoices,
        'live_count', i.live_count,
        'paid_count', i.paid_count,
        'issued_count', i.issued_count,
        'cancelled_count', i.cancelled_count,
        'billed_total', i.billed_total,
        'paid_total', i.paid_total,
        'due_total', i.due_total,
        'collection_rate', case when i.billed_total > 0 then round((i.paid_total / i.billed_total) * 100)::int else 0 end,
        'today_billed', t.today_billed,
        'today_count', t.today_count,
        'customer_count', c.customer_count,
        'new_customers_count', c.new_customers_count,
        'repeat_customers_count', rep.repeat_customers_count,
        'stock_sold_qty', sld.stock_sold_qty,
        'stock_sold_value', round(sld.stock_sold_value, 2),
        'stock_added_qty', sa.stock_added_qty,
        'stock_added_value', round(sa.stock_added_value, 2),
        'stock_added_entries', sa.stock_added_entries,
        'stock_added_items', sa.stock_added_items,
        'stock_count', s.stock_count,
        'out_of_stock_count', s.out_of_stock_count,
        'low_stock_count', s.low_stock_count,
        'stock_alert_count', s.out_of_stock_count + s.low_stock_count,
        'stock_value', round(s.stock_value, 2)
    ) into v_kpis
    from inv_period i
    cross join inv_today t
    cross join sold_agg sld
    cross join cust_agg c
    cross join repeat_agg rep
    cross join stock_added_agg sa
    cross join stock_agg s;

    -- Period-matched smooth trend chart points
    if v_period in ('today', 'yesterday') then
        with hours as (
            select g * 3 as hr
            from generate_series(0, 7) as g
        ),
        agg as (
            select
                (floor(extract(hour from (created_at at time zone v_tz)) / 3) * 3)::int as hr,
                coalesce(sum(total), 0) as billed,
                coalesce(sum(total) filter (where status = 'paid'), 0) as paid,
                count(*)::int as cnt
            from public.invoices
            where user_id = p_user_id
              and status <> 'cancelled'
              and (created_at at time zone v_tz)::date = v_start_date
            group by 1
        )
        select coalesce(jsonb_agg(
            jsonb_build_object(
                'key', to_char(v_start_date, 'YYYY-MM-DD') || '-' || lpad(h.hr::text, 2, '0'),
                'label', lpad(
                    case when h.hr % 12 = 0 then 12 else h.hr % 12 end::text, 1, '0'
                ) || case when h.hr < 12 then 'a' else 'p' end,
                'title', to_char(v_start_date, 'FMMon DD, YYYY') || ' · ' ||
                         (case when h.hr % 12 = 0 then 12 else h.hr % 12 end)::text ||
                         case when h.hr < 12 then ' AM' else ' PM' end,
                'billed', coalesce(a.billed, 0),
                'paid', coalesce(a.paid, 0),
                'count', coalesce(a.cnt, 0)
            ) order by h.hr
        ), '[]'::jsonb) into v_chart
        from hours h
        left join agg a on a.hr = h.hr;
    elsif v_period = 'last_week' then
        with days as (
            select (v_today - g) as d_day
            from generate_series(6, 0, -1) as g
        ),
        agg as (
            select
                (created_at at time zone v_tz)::date as d_day,
                coalesce(sum(total), 0) as billed,
                coalesce(sum(total) filter (where status = 'paid'), 0) as paid,
                count(*)::int as cnt
            from public.invoices
            where user_id = p_user_id
              and status <> 'cancelled'
              and (created_at at time zone v_tz)::date between v_start_date and v_end_date
            group by 1
        )
        select coalesce(jsonb_agg(
            jsonb_build_object(
                'key', to_char(d.d_day, 'YYYY-MM-DD'),
                'label', to_char(d.d_day, 'FMMon DD'),
                'title', to_char(d.d_day, 'FMMon DD, YYYY'),
                'billed', coalesce(a.billed, 0),
                'paid', coalesce(a.paid, 0),
                'count', coalesce(a.cnt, 0)
            ) order by d.d_day
        ), '[]'::jsonb) into v_chart
        from days d
        left join agg a on a.d_day = d.d_day;
    elsif v_period = 'last_month' then
        with days as (
            select (v_today - g) as d_day
            from generate_series(29, 0, -1) as g
        ),
        agg as (
            select
                (created_at at time zone v_tz)::date as d_day,
                coalesce(sum(total), 0) as billed,
                coalesce(sum(total) filter (where status = 'paid'), 0) as paid,
                count(*)::int as cnt
            from public.invoices
            where user_id = p_user_id
              and status <> 'cancelled'
              and (created_at at time zone v_tz)::date between v_start_date and v_end_date
            group by 1
        )
        select coalesce(jsonb_agg(
            jsonb_build_object(
                'key', to_char(d.d_day, 'YYYY-MM-DD'),
                'label', to_char(d.d_day, 'FMMon DD'),
                'title', to_char(d.d_day, 'FMMon DD, YYYY'),
                'billed', coalesce(a.billed, 0),
                'paid', coalesce(a.paid, 0),
                'count', coalesce(a.cnt, 0)
            ) order by d.d_day
        ), '[]'::jsonb) into v_chart
        from days d
        left join agg a on a.d_day = d.d_day;
    else
        -- Total: 6-month trend
        with months as (
            select (date_trunc('month', v_today) - (interval '1 month' * g))::date as m_start
            from generate_series(5, 0, -1) as g
        ),
        agg as (
            select
                date_trunc('month', (created_at at time zone v_tz))::date as m_start,
                coalesce(sum(total), 0) as billed,
                coalesce(sum(total) filter (where status = 'paid'), 0) as paid,
                count(*)::int as cnt
            from public.invoices
            where user_id = p_user_id
              and status <> 'cancelled'
              and (created_at at time zone v_tz)::date >= (date_trunc('month', v_today) - interval '5 months')::date
            group by 1
        )
        select coalesce(jsonb_agg(
            jsonb_build_object(
                'key', to_char(m.m_start, 'YYYY-MM'),
                'label', to_char(m.m_start, 'FMMon'),
                'title', btrim(to_char(m.m_start, 'FMMonth YYYY')),
                'billed', coalesce(a.billed, 0),
                'paid', coalesce(a.paid, 0),
                'count', coalesce(a.cnt, 0)
            ) order by m.m_start
        ), '[]'::jsonb) into v_chart
        from months m
        left join agg a on a.m_start = m.m_start;
    end if;

    if exists (
        select 1 from public.invoices
        where user_id = p_user_id and status <> 'cancelled'
          and (v_start_date is null or (created_at at time zone v_tz)::date between v_start_date and v_end_date)
          and nullif(btrim(payment_method), '') is not null
    ) then
        select coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb) into v_methods
        from (
            select
                coalesce(nullif(btrim(payment_method), ''), 'Not specified') as method,
                coalesce(sum(total), 0) as total,
                count(*)::int as count
            from public.invoices
            where user_id = p_user_id and status <> 'cancelled'
              and (v_start_date is null or (created_at at time zone v_tz)::date between v_start_date and v_end_date)
            group by 1
            order by sum(total) desc
            limit 6
        ) t;
    else
        v_methods := '[]'::jsonb;
    end if;

    select coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb) into v_recent
    from (
        select
            i.id, i.invoice_number, i.status, i.payment_method, i.total, i.created_at,
            c.name as customer_name, c.phone as customer_phone
        from public.invoices i
        left join public.customers c on c.id = i.customer_id
        where i.user_id = p_user_id
        order by i.created_at desc
        limit 5
    ) t;

    select coalesce(jsonb_agg(row_to_json(t)), '[]'::jsonb) into v_low
    from (
        select id, name, sku, unit, quantity, low_stock_threshold
        from public.stock_items
        where user_id = p_user_id
          and is_active
          and (quantity <= 0 or (low_stock_threshold > 0 and quantity <= low_stock_threshold))
        order by quantity asc, name asc
        limit 5
    ) t;

    return jsonb_build_object(
        'range', case when p_range = '6m' then '6m' else '7d' end,
        'period', v_period,
        'period_label', v_period_label,
        'kpis', v_kpis,
        'chart', v_chart,
        'payment_methods', v_methods,
        'recent_invoices', v_recent,
        'low_stock_items', v_low
    );
end $$;

-- ---------------------------------------------------------------
-- Paginated & filterable customers list with invoice statistics
-- ---------------------------------------------------------------
create or replace function public.get_customers_page(
    p_user_id uuid,
    p_q       text default null,
    p_filter  text default 'all',
    p_sort    text default 'recent',
    p_limit   int default 25,
    p_offset  int default 0
) returns jsonb
language plpgsql
stable
as $$
declare
    v_q       text := nullif(btrim(p_q), '');
    v_limit   int  := greatest(1, least(coalesce(p_limit, 25), 200));
    v_offset  int  := greatest(0, coalesce(p_offset, 0));
    v_summary jsonb;
    v_total   int;
    v_items   jsonb;
begin
    with stats as (
        select
            c.id, c.name, c.phone, c.email, c.address, c.created_at, c.updated_at,
            count(i.id) filter (where i.status <> 'cancelled')::int as invoice_count,
            coalesce(sum(i.total) filter (where i.status <> 'cancelled'), 0) as total_spent,
            coalesce(sum(i.total) filter (where i.status = 'issued'), 0) as pending_due,
            max(i.created_at) filter (where i.status <> 'cancelled') as last_invoice_at
        from public.customers c
        left join public.invoices i on i.customer_id = c.id and i.user_id = p_user_id
        where c.user_id = p_user_id
        group by c.id
    ),
    summary_cte as (
        select jsonb_build_object(
            'total', count(*)::int,
            'repeat', count(*) filter (where invoice_count >= 2)::int,
            'with_email', count(*) filter (where nullif(btrim(email), '') is not null)::int,
            'no_invoices', count(*) filter (where invoice_count = 0)::int,
            'total_revenue', coalesce(sum(total_spent), 0)
        ) as s
        from stats
    ),
    filtered as (
        select *
        from stats
        where (
            v_q is null
            or name ilike '%' || v_q || '%'
            or phone ilike '%' || v_q || '%'
            or coalesce(email, '') ilike '%' || v_q || '%'
        )
        and (
            coalesce(p_filter, 'all') = 'all'
            or (p_filter = 'repeat' and invoice_count >= 2)
            or (p_filter = 'email' and nullif(btrim(email), '') is not null)
            or (p_filter = 'no_invoices' and invoice_count = 0)
        )
    )
    select
        (select s from summary_cte),
        (select count(*)::int from filtered),
        coalesce((
            select jsonb_agg(row_to_json(p))
            from (
                select id, name, phone, email, address, created_at, updated_at,
                       invoice_count, total_spent, pending_due, last_invoice_at
                from filtered
                order by
                    case when p_sort = 'name' then lower(name) end asc nulls last,
                    case when p_sort = 'spent' then total_spent end desc nulls last,
                    case when p_sort = 'orders' then invoice_count end desc nulls last,
                    case when coalesce(p_sort, 'recent') = 'recent' then last_invoice_at end desc nulls last,
                    created_at desc
                limit v_limit offset v_offset
            ) p
        ), '[]'::jsonb)
    into v_summary, v_total, v_items;

    return jsonb_build_object(
        'items', v_items,
        'total', v_total,
        'limit', v_limit,
        'offset', v_offset,
        'has_more', (v_offset + jsonb_array_length(v_items)) < v_total,
        'summary', v_summary
    );
end $$;

-- ---------------------------------------------------------------
-- Row Level Security
-- The API uses the service-role key and always filters by the verified user id,
-- but RLS is enabled as defence-in-depth so the tables are never open to the
-- public anon key.
-- ---------------------------------------------------------------
alter table public.businesses     enable row level security;
alter table public.stock_items    enable row level security;
alter table public.stock_history  enable row level security;
alter table public.customers      enable row level security;
alter table public.invoices       enable row level security;
alter table public.invoice_items  enable row level security;

drop policy if exists "own business"      on public.businesses;
drop policy if exists "own stock"         on public.stock_items;
drop policy if exists "own stock history" on public.stock_history;
drop policy if exists "own customers"     on public.customers;
drop policy if exists "own invoices"      on public.invoices;
drop policy if exists "own invoice items" on public.invoice_items;

create policy "own business"      on public.businesses     for all using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "own stock"         on public.stock_items    for all using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "own stock history" on public.stock_history  for all using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "own customers"     on public.customers      for all using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "own invoices"      on public.invoices       for all using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "own invoice items" on public.invoice_items  for all using (user_id = auth.uid()) with check (user_id = auth.uid());

-- Lock the functions down so only the backend (service role) can call them.
revoke execute on function public.create_invoice(uuid,text,text,jsonb,numeric,text,text) from public, anon, authenticated;
revoke execute on function public.cancel_invoice(uuid,uuid) from public, anon, authenticated;
revoke execute on function public.get_dashboard_summary(uuid,text,text,text) from public, anon, authenticated;
revoke execute on function public.get_customers_page(uuid,text,text,text,int,int) from public, anon, authenticated;

grant execute on function public.create_invoice(uuid,text,text,jsonb,numeric,text,text) to service_role;
grant execute on function public.cancel_invoice(uuid,uuid) to service_role;
grant execute on function public.get_dashboard_summary(uuid,text,text,text) to service_role;
grant execute on function public.get_customers_page(uuid,text,text,text,int,int) to service_role;
