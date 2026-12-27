-- =====================================================================
-- Migration: Stock History + Dashboard Summary RPC + Filters/Pagination
-- Safe to run on an EXISTING Supabase database (idempotent).
-- Run this in Supabase SQL Editor.
-- =====================================================================

-- 1) Extra indexes for fast filters & scroll pagination on invoices
create index if not exists invoices_user_status_created_idx
    on public.invoices (user_id, status, created_at desc);
create index if not exists invoices_user_payment_idx
    on public.invoices (user_id, payment_method) where payment_method is not null;

-- 2) Stock history table
create table if not exists public.stock_history (
    id              uuid primary key default gen_random_uuid(),
    user_id         uuid not null references auth.users(id) on delete cascade,
    stock_item_id   uuid references public.stock_items(id) on delete set null,
    item_name       text not null,
    unit            text not null default 'pcs',
    change_type     text not null
                    check (change_type in ('initial','added','decreased','invoice_debit','invoice_restore')),
    quantity_change numeric(12,3) not null,
    quantity_before numeric(12,3) not null,
    quantity_after  numeric(12,3) not null,
    invoice_id      uuid references public.invoices(id) on delete set null,
    invoice_number  text,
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

alter table public.stock_history enable row level security;
drop policy if exists "own stock history" on public.stock_history;
create policy "own stock history" on public.stock_history
    for all using (user_id = auth.uid()) with check (user_id = auth.uid());

-- 3) Update create_invoice() to log a SINGLE invoice_debit entry per (invoice, stock_item)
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
    v_total       numeric;
begin
    if p_items is null or jsonb_array_length(p_items) = 0 then
        raise exception 'Invoice must contain at least one item' using errcode = 'P0001';
    end if;

    insert into public.customers (user_id, name, phone)
    values (p_user_id, p_customer_name, p_customer_phone)
    on conflict (user_id, phone) do update set name = excluded.name
    returning id into v_customer_id;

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

-- 4) Update cancel_invoice() to log a SINGLE invoice_restore entry per (invoice, stock_item)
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

-- 5) Separate fast Dashboard summary RPC (single DB call)
create or replace function public.get_dashboard_summary(
    p_user_id uuid,
    p_range   text default '7d',
    p_tz      text default 'Asia/Kolkata'
) returns jsonb
language plpgsql
stable
as $$
declare
    v_tz      text := coalesce(nullif(btrim(p_tz), ''), 'Asia/Kolkata');
    v_today   date;
    v_kpis    jsonb;
    v_chart   jsonb;
    v_methods jsonb;
    v_recent  jsonb;
    v_low     jsonb;
begin
    if not exists (select 1 from pg_timezone_names where name = v_tz) then
        v_tz := 'Asia/Kolkata';
    end if;
    v_today := (now() at time zone v_tz)::date;

    with inv_agg as (
        select
            count(*)::int as total_invoices,
            count(*) filter (where status <> 'cancelled')::int as live_count,
            count(*) filter (where status = 'paid')::int as paid_count,
            count(*) filter (where status = 'issued')::int as issued_count,
            count(*) filter (where status = 'cancelled')::int as cancelled_count,
            coalesce(sum(total) filter (where status <> 'cancelled'), 0) as billed_total,
            coalesce(sum(total) filter (where status = 'paid'), 0) as paid_total,
            coalesce(sum(total) filter (where status = 'issued'), 0) as due_total,
            coalesce(sum(total) filter (
                where status <> 'cancelled' and (created_at at time zone v_tz)::date = v_today
            ), 0) as today_billed,
            count(*) filter (
                where status <> 'cancelled' and (created_at at time zone v_tz)::date = v_today
            )::int as today_count
        from public.invoices
        where user_id = p_user_id
    ),
    cust_agg as (
        select count(*)::int as customer_count
        from public.customers
        where user_id = p_user_id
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
        'today_billed', i.today_billed,
        'today_count', i.today_count,
        'customer_count', c.customer_count,
        'stock_count', s.stock_count,
        'out_of_stock_count', s.out_of_stock_count,
        'low_stock_count', s.low_stock_count,
        'stock_alert_count', s.out_of_stock_count + s.low_stock_count,
        'stock_value', s.stock_value
    ) into v_kpis
    from inv_agg i cross join cust_agg c cross join stock_agg s;

    if p_range = '6m' then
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
                'label', to_char(m.m_start, 'Mon'),
                'title', btrim(to_char(m.m_start, 'FMMonth YYYY')),
                'billed', coalesce(a.billed, 0),
                'paid', coalesce(a.paid, 0),
                'count', coalesce(a.cnt, 0)
            ) order by m.m_start
        ), '[]'::jsonb) into v_chart
        from months m
        left join agg a on a.m_start = m.m_start;
    else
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
              and (created_at at time zone v_tz)::date >= v_today - 6
            group by 1
        )
        select coalesce(jsonb_agg(
            jsonb_build_object(
                'key', to_char(d.d_day, 'YYYY-MM-DD'),
                'label', to_char(d.d_day, 'Dy'),
                'title', to_char(d.d_day, 'DD Mon'),
                'billed', coalesce(a.billed, 0),
                'paid', coalesce(a.paid, 0),
                'count', coalesce(a.cnt, 0)
            ) order by d.d_day
        ), '[]'::jsonb) into v_chart
        from days d
        left join agg a on a.d_day = d.d_day;
    end if;

    if exists (
        select 1 from public.invoices
        where user_id = p_user_id and status <> 'cancelled'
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
        'kpis', v_kpis,
        'chart', v_chart,
        'payment_methods', v_methods,
        'recent_invoices', v_recent,
        'low_stock_items', v_low
    );
end $$;

-- 6) Paginated & filterable customers list with invoice statistics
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

-- 7) Lock down RPCs to service role only
revoke execute on function public.create_invoice(uuid,text,text,jsonb,numeric,text,text) from public, anon, authenticated;
revoke execute on function public.cancel_invoice(uuid,uuid) from public, anon, authenticated;
revoke execute on function public.get_dashboard_summary(uuid,text,text) from public, anon, authenticated;
revoke execute on function public.get_customers_page(uuid,text,text,text,int,int) from public, anon, authenticated;

grant execute on function public.create_invoice(uuid,text,text,jsonb,numeric,text,text) to service_role;
grant execute on function public.cancel_invoice(uuid,uuid) to service_role;
grant execute on function public.get_dashboard_summary(uuid,text,text) to service_role;
grant execute on function public.get_customers_page(uuid,text,text,text,int,int) to service_role;

-- =====================================================================
-- BACKFILL EXISTING DATA (safe to run once after creating stock_history)
-- =====================================================================

-- A) Backfill stock_history from existing invoices (single entry per invoice + item)
--    Calculates historical before/after quantities backwards from current stock_items.quantity.
with inv_events as (
    select
        ii.user_id,
        ii.stock_item_id,
        max(ii.name) as item_name,
        max(ii.unit) as unit,
        'invoice_debit'::text as change_type,
        -sum(ii.quantity) as quantity_change,
        inv.id as invoice_id,
        inv.invoice_number,
        'Debited by invoice ' || inv.invoice_number || ' (backfilled)' as comment,
        inv.created_at as event_at,
        1 as sort_ord
    from public.invoice_items ii
    join public.invoices inv on inv.id = ii.invoice_id
    where ii.stock_item_id is not null
    group by ii.user_id, ii.stock_item_id, inv.id, inv.invoice_number, inv.created_at

    union all

    select
        ii.user_id,
        ii.stock_item_id,
        max(ii.name) as item_name,
        max(ii.unit) as unit,
        'invoice_restore'::text as change_type,
        sum(ii.quantity) as quantity_change,
        inv.id as invoice_id,
        inv.invoice_number,
        'Restored from cancelled invoice ' || inv.invoice_number || ' (backfilled)' as comment,
        coalesce(inv.updated_at, inv.created_at) as event_at,
        2 as sort_ord
    from public.invoice_items ii
    join public.invoices inv on inv.id = ii.invoice_id
    where ii.stock_item_id is not null
      and inv.status = 'cancelled'
    group by ii.user_id, ii.stock_item_id, inv.id, inv.invoice_number, inv.updated_at, inv.created_at
),
calc as (
    select
        e.*,
        s.quantity as current_qty,
        coalesce(
            sum(e.quantity_change) over (
                partition by e.stock_item_id
                order by e.event_at asc, e.sort_ord asc, e.invoice_id asc
                rows between 1 following and unbounded following
            ),
            0
        ) as following_delta
    from inv_events e
    join public.stock_items s on s.id = e.stock_item_id
)
insert into public.stock_history
    (user_id, stock_item_id, item_name, unit, change_type,
     quantity_change, quantity_before, quantity_after,
     invoice_id, invoice_number, comment, created_at)
select
    c.user_id,
    c.stock_item_id,
    c.item_name,
    c.unit,
    c.change_type,
    c.quantity_change,
    (c.current_qty - c.following_delta) - c.quantity_change as quantity_before,
    (c.current_qty - c.following_delta) as quantity_after,
    c.invoice_id,
    c.invoice_number,
    c.comment,
    c.event_at
from calc c
where not exists (
    select 1 from public.stock_history h
    where h.invoice_id = c.invoice_id
      and h.stock_item_id = c.stock_item_id
      and h.change_type = c.change_type
);

-- B) Backfill an opening balance ('initial') entry for existing stock items
--    that have no 'initial' entry yet.
insert into public.stock_history
    (user_id, stock_item_id, item_name, unit, change_type,
     quantity_change, quantity_before, quantity_after, comment, created_at)
select
    s.user_id,
    s.id,
    s.name,
    s.unit,
    'initial',
    greatest(0, s.quantity - coalesce((
        select sum(h.quantity_change)
        from public.stock_history h
        where h.stock_item_id = s.id
    ), 0)),
    0,
    greatest(0, s.quantity - coalesce((
        select sum(h.quantity_change)
        from public.stock_history h
        where h.stock_item_id = s.id
    ), 0)),
    'Opening balance (backfilled)',
    s.created_at
from public.stock_items s
where not exists (
    select 1 from public.stock_history h
    where h.stock_item_id = s.id and h.change_type = 'initial'
)
and greatest(0, s.quantity - coalesce((
    select sum(h.quantity_change)
    from public.stock_history h
    where h.stock_item_id = s.id
), 0)) > 0;

-- C) Optional: Check & backfill existing PAID invoices that have no payment_method set
-- Run the SELECT first to inspect:
--   select id, invoice_number, status, payment_method, total, created_at
--     from public.invoices
--    where status = 'paid' and (payment_method is null or btrim(payment_method) = '');
--
-- If you want to default them to 'Cash' (or 'UPI', etc.), uncomment and run:
--   update public.invoices
--      set payment_method = 'Cash'
--    where status = 'paid' and (payment_method is null or btrim(payment_method) = '');
