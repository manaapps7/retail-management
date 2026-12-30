from decimal import Decimal
from typing import Literal
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Query, Response, status

from app.auth import CurrentUser, get_current_user
from app.db import get_admin_client
from app.schemas import InvoiceCreate, InvoiceListItem, InvoiceOut, InvoicePage, InvoiceSummary, InvoiceUpdate
from app.utils import date_bounds_iso, friendly_db_error, sanitize_search

router = APIRouter(prefix="/invoices", tags=["Invoices"])


def _load_invoice(user_id: str, invoice_id: str) -> dict:
    """Return the invoice row with nested customer and items, or raise 404."""
    admin = get_admin_client()
    inv = admin.table("invoices").select("*").eq("id", invoice_id).eq("user_id", user_id).limit(1).execute()
    if not inv.data:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Invoice not found")
    row = inv.data[0]
    cust = admin.table("customers").select("*").eq("id", row["customer_id"]).limit(1).execute()
    items = admin.table("invoice_items").select("*").eq("invoice_id", invoice_id).execute()
    row["customer"] = cust.data[0] if cust.data else None
    row["items"] = items.data
    return row


def _business(user_id: str) -> dict:
    res = get_admin_client().table("businesses").select("*").eq("user_id", user_id).limit(1).execute()
    if not res.data:
        raise HTTPException(status.HTTP_409_CONFLICT, "Create your business profile first (POST /business)")
    return res.data[0]


def _invoice_summary(user_id: str) -> InvoiceSummary:
    res = get_admin_client().rpc(
        "get_dashboard_summary",
        {"p_user_id": user_id, "p_range": "7d", "p_tz": "Asia/Kolkata", "p_period": "total"},
    ).execute()
    k = (res.data or {}).get("kpis") or {}
    return InvoiceSummary(
        total_count=k.get("total_invoices", 0),
        live_count=k.get("live_count", 0),
        paid_count=k.get("paid_count", 0),
        issued_count=k.get("issued_count", 0),
        cancelled_count=k.get("cancelled_count", 0),
        billed_total=k.get("billed_total", 0),
        paid_total=k.get("paid_total", 0),
        due_total=k.get("due_total", 0),
    )


def _filtered_invoice_summary(
    user_id: str,
    *,
    customer_id: UUID | None = None,
    payment_method: str | None = None,
    safe_q: str | None = None,
    cust_ids: list[str] | None = None,
    start_iso: str | None = None,
    end_iso: str | None = None,
) -> InvoiceSummary:
    if not any([customer_id, payment_method, safe_q, start_iso, end_iso]):
        return _invoice_summary(user_id)

    admin = get_admin_client()
    total_count = 0
    paid_count = 0
    issued_count = 0
    cancelled_count = 0
    billed_total = Decimal("0")
    paid_total = Decimal("0")
    due_total = Decimal("0")

    chunk = 1000
    start = 0
    while True:
        sq = admin.table("invoices").select("status, total").eq("user_id", user_id)
        if customer_id:
            sq = sq.eq("customer_id", str(customer_id))
        if payment_method:
            pm = payment_method.strip()
            if pm.lower() == "none":
                sq = sq.is_("payment_method", "null")
            else:
                sq = sq.eq("payment_method", pm)
        if start_iso:
            sq = sq.gte("created_at", start_iso)
        if end_iso:
            sq = sq.lt("created_at", end_iso)
        if safe_q:
            if cust_ids:
                sq = sq.or_(f"invoice_number.ilike.%{safe_q}%,customer_id.in.({','.join(cust_ids)})")
            else:
                sq = sq.ilike("invoice_number", f"%{safe_q}%")

        rows = sq.range(start, start + chunk - 1).execute().data or []
        for r in rows:
            st = r.get("status")
            amt = Decimal(str(r.get("total") or 0))
            total_count += 1
            if st == "cancelled":
                cancelled_count += 1
            elif st == "paid":
                paid_count += 1
                paid_total += amt
                billed_total += amt
            elif st == "issued":
                issued_count += 1
                due_total += amt
                billed_total += amt
            else:
                billed_total += amt
        if len(rows) < chunk:
            break
        start += chunk

    return InvoiceSummary(
        total_count=total_count,
        live_count=total_count - cancelled_count,
        paid_count=paid_count,
        issued_count=issued_count,
        cancelled_count=cancelled_count,
        billed_total=round(billed_total, 2),
        paid_total=round(paid_total, 2),
        due_total=round(due_total, 2),
    )


@router.post("", response_model=InvoiceOut, status_code=status.HTTP_201_CREATED,
             summary="Generate an invoice (auto-saves the customer by phone, deducts stock)")
def create_invoice(body: InvoiceCreate, user: CurrentUser = Depends(get_current_user)):
    _business(user.id)
    admin = get_admin_client()

    # Merge duplicate lines of the same item so stock is checked against the total.
    merged: dict[str, dict] = {}
    for it in body.items:
        key = f"{it.stock_item_id}:{it.unit_price}"
        if key in merged:
            merged[key]["quantity"] += float(it.quantity)
        else:
            merged[key] = {
                "stock_item_id": str(it.stock_item_id),
                "quantity": float(it.quantity),
                **({"unit_price": float(it.unit_price)} if it.unit_price is not None else {}),
            }

    try:
        res = admin.rpc("create_invoice", {
            "p_user_id": user.id,
            "p_customer_name": body.customer_name,
            "p_customer_phone": body.customer_phone,
            "p_items": list(merged.values()),
            "p_discount": float(body.discount),
            "p_payment_method": body.payment_method,
            "p_notes": body.notes,
        }).execute()
    except Exception as e:
        code, msg = friendly_db_error(e)
        raise HTTPException(code, msg)

    invoice_id = res.data
    return _load_invoice(user.id, invoice_id)


@router.get("", response_model=InvoicePage, summary="List invoices with filters, summary & pagination")
def list_invoices(
    status_filter: str | None = Query(None, alias="status", pattern="^(issued|paid|cancelled)$"),
    customer_id: UUID | None = None,
    payment_method: str | None = Query(None, description="Exact payment method, or 'none' for unspecified"),
    q: str | None = Query(None, description="Search invoice number, customer name, or phone"),
    date_from: str | None = Query(None, description="YYYY-MM-DD"),
    date_to: str | None = Query(None, description="YYYY-MM-DD"),
    sort: Literal["newest", "oldest", "highest", "lowest"] = "newest",
    limit: int = Query(25, ge=1, le=200),
    offset: int = Query(0, ge=0),
    user: CurrentUser = Depends(get_current_user),
):
    admin = get_admin_client()
    query = admin.table("invoices").select("*, customers(name, phone)", count="exact").eq("user_id", user.id)

    if status_filter:
        query = query.eq("status", status_filter)
    if customer_id:
        query = query.eq("customer_id", str(customer_id))
    if payment_method:
        pm = payment_method.strip()
        if pm.lower() == "none":
            query = query.is_("payment_method", "null")
        else:
            query = query.eq("payment_method", pm)

    start_iso, end_iso = date_bounds_iso(date_from, date_to)
    if start_iso:
        query = query.gte("created_at", start_iso)
    if end_iso:
        query = query.lt("created_at", end_iso)

    safe_q = sanitize_search(q) if q else None
    cust_ids: list[str] = []
    if safe_q:
        cust_res = (
            admin.table("customers")
            .select("id")
            .eq("user_id", user.id)
            .or_(f"name.ilike.%{safe_q}%,phone.ilike.%{safe_q}%")
            .limit(200)
            .execute()
        )
        cust_ids = [c["id"] for c in (cust_res.data or [])]
        if cust_ids:
            query = query.or_(f"invoice_number.ilike.%{safe_q}%,customer_id.in.({','.join(cust_ids)})")
        else:
            query = query.ilike("invoice_number", f"%{safe_q}%")

    order_map = {
        "newest": ("created_at", True),
        "oldest": ("created_at", False),
        "highest": ("total", True),
        "lowest": ("total", False),
    }
    col, desc = order_map[sort]
    res = query.order(col, desc=desc).range(offset, offset + limit - 1).execute()
    rows = res.data or []
    total = res.count if res.count is not None else len(rows)

    out = []
    for r in rows:
        c = r.pop("customers", None) or {}
        out.append({**r, "customer_name": c.get("name"), "customer_phone": c.get("phone")})

    return InvoicePage(
        items=[InvoiceListItem(**row) for row in out],
        total=total,
        limit=limit,
        offset=offset,
        has_more=(offset + len(out)) < total,
        summary=_filtered_invoice_summary(
            user.id,
            customer_id=customer_id,
            payment_method=payment_method,
            safe_q=safe_q,
            cust_ids=cust_ids,
            start_iso=start_iso,
            end_iso=end_iso,
        ),
    )


@router.get("/{invoice_id}", response_model=InvoiceOut, summary="Get an invoice with items")
def get_invoice(invoice_id: UUID, user: CurrentUser = Depends(get_current_user)):
    return _load_invoice(user.id, str(invoice_id))


@router.patch("/{invoice_id}", response_model=InvoiceOut,
              summary="Update status (issued/paid), payment method or notes")
def update_invoice(invoice_id: UUID, body: InvoiceUpdate, user: CurrentUser = Depends(get_current_user)):
    data = body.model_dump(exclude_unset=True)
    if not data:
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "No fields to update")
    current = _load_invoice(user.id, str(invoice_id))
    if current["status"] == "cancelled":
        raise HTTPException(status.HTTP_409_CONFLICT, "Cancelled invoices cannot be edited")

    if data.get("status") == "paid":
        final_method = data.get("payment_method") if "payment_method" in data else current.get("payment_method")
        if not (final_method and str(final_method).strip()):
            raise HTTPException(
                status.HTTP_422_UNPROCESSABLE_ENTITY,
                "Please select a payment method when marking an invoice as paid.",
            )

    get_admin_client().table("invoices").update(data).eq("id", str(invoice_id)).eq("user_id", user.id).execute()
    return _load_invoice(user.id, str(invoice_id))


@router.post("/{invoice_id}/cancel", response_model=InvoiceOut, summary="Cancel an invoice and restore its stock")
def cancel_invoice(invoice_id: UUID, user: CurrentUser = Depends(get_current_user)):
    _load_invoice(user.id, str(invoice_id))  # 404 if not ours
    try:
        get_admin_client().rpc("cancel_invoice", {"p_user_id": user.id, "p_invoice_id": str(invoice_id)}).execute()
    except Exception as e:
        code, msg = friendly_db_error(e)
        raise HTTPException(code, msg)
    return _load_invoice(user.id, str(invoice_id))


@router.delete("/{invoice_id}", status_code=status.HTTP_204_NO_CONTENT,
               summary="Delete a CANCELLED invoice permanently")
def delete_invoice(invoice_id: UUID, user: CurrentUser = Depends(get_current_user)):
    """Only cancelled invoices can be deleted so that stock and sales records stay consistent."""
    inv = _load_invoice(user.id, str(invoice_id))
    if inv["status"] != "cancelled":
        raise HTTPException(status.HTTP_409_CONFLICT, "Cancel the invoice first; only cancelled invoices can be deleted")
    get_admin_client().table("invoices").delete().eq("id", str(invoice_id)).eq("user_id", user.id).execute()
    return Response(status_code=status.HTTP_204_NO_CONTENT)
