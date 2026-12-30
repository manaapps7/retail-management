-- =====================================================================
-- Migration: Rich Dashboard v2 RPC (4 grouped KPI cards, period-synced
--            smooth area chart, sold/added stock values, repeat customers)
-- Idempotent & safe to run on an existing Supabase database.
-- =====================================================================

drop function if exists public.get_dashboard_summary(uuid, text, text);
drop function if exists public.get_dashboard_summary(uuid, text, text, text);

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

revoke execute on function public.get_dashboard_summary(uuid,text,text,text) from public, anon, authenticated;
grant execute on function public.get_dashboard_summary(uuid,text,text,text) to service_role;
