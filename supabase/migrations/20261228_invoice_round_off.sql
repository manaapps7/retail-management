-- =====================================================================
-- Migration: Add invoice round_off column + update create_invoice()
-- Idempotent & safe to run on an existing Supabase database.
-- =====================================================================

-- 1) Add round_off column (existing rows default to 0)
alter table public.invoices
    add column if not exists round_off numeric(6,2) not null default 0;

-- 2) Update create_invoice() to round totals to nearest whole unit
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

-- 3) Permissions
revoke execute on function public.create_invoice(uuid,text,text,jsonb,numeric,text,text) from public, anon, authenticated;
grant execute on function public.create_invoice(uuid,text,text,jsonb,numeric,text,text) to service_role;

-- =====================================================================
-- EXISTING DATA QUERIES (run manually only if you want to backfill)
-- =====================================================================

-- A) Inspect existing invoices with decimal (unrounded) totals:
-- select id, invoice_number, subtotal, tax_total, discount, total,
--        round(subtotal + tax_total - discount) as new_total,
--        round(round(subtotal + tax_total - discount) - (subtotal + tax_total - discount), 2) as new_round_off
--   from public.invoices
--  where total <> round(total)
--  order by created_at desc;

-- B) Option 1: Round ALL existing invoices to nearest whole unit & populate round_off:
-- update public.invoices
--    set round_off = round(round(subtotal + tax_total - discount) - (subtotal + tax_total - discount), 2),
--        total     = round(subtotal + tax_total - discount)
--  where total <> round(total)
--     or round_off <> round(round(subtotal + tax_total - discount) - (subtotal + tax_total - discount), 2);

-- C) Option 2: Keep historical invoice totals untouched (leave existing round_off = 0):
--    No update needed — default 0 already preserves historical totals cleanly.
