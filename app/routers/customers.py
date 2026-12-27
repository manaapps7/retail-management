from typing import Literal
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Query, status

from app.auth import CurrentUser, get_current_user
from app.db import get_admin_client
from app.schemas import CustomerCreate, CustomerOut, CustomerPage, CustomerUpdate, InvoiceListItem, Message, Page
from app.utils import date_bounds_iso, friendly_db_error, normalize_phone, sanitize_search

router = APIRouter(prefix="/customers", tags=["Customers"])


def _t():
    return get_admin_client().table("customers")


@router.post("", response_model=CustomerOut, status_code=status.HTTP_201_CREATED, summary="Create a customer")
def create_customer(body: CustomerCreate, user: CurrentUser = Depends(get_current_user)):
    row = {**body.model_dump(mode="json"), "user_id": user.id}
    try:
        res = _t().insert(row).execute()
    except Exception as e:
        code, msg = friendly_db_error(e)
        raise HTTPException(code, "A customer with this phone number already exists" if code == 409 else msg)
    return res.data[0]


@router.get("", response_model=CustomerPage, summary="List customers with stats, filters & pagination")
def list_customers(
    q: str | None = Query(None, description="Search by name, phone or email"),
    filter_: Literal["all", "repeat", "email", "no_invoices"] = Query("all", alias="filter"),
    sort: Literal["recent", "name", "spent", "orders"] = "recent",
    limit: int = Query(25, ge=1, le=200),
    offset: int = Query(0, ge=0),
    user: CurrentUser = Depends(get_current_user),
):
    try:
        res = get_admin_client().rpc(
            "get_customers_page",
            {
                "p_user_id": user.id,
                "p_q": q.strip() if q else None,
                "p_filter": filter_,
                "p_sort": sort,
                "p_limit": limit,
                "p_offset": offset,
            },
        ).execute()
    except Exception as e:
        code, msg = friendly_db_error(e)
        raise HTTPException(code, msg)
    return res.data


@router.get("/by-phone/{phone}", response_model=CustomerOut, summary="Look up a customer by phone number")
def get_by_phone(phone: str, user: CurrentUser = Depends(get_current_user)):
    try:
        norm = normalize_phone(phone)
    except ValueError as e:
        raise HTTPException(status.HTTP_422_UNPROCESSABLE_ENTITY, str(e))
    res = _t().select("*").eq("user_id", user.id).eq("phone", norm).limit(1).execute()
    if not res.data:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Customer not found")
    return res.data[0]


@router.get("/{customer_id}", response_model=CustomerOut, summary="Get a customer with invoice totals")
def get_customer(customer_id: UUID, user: CurrentUser = Depends(get_current_user)):
    res = _t().select("*").eq("id", str(customer_id)).eq("user_id", user.id).limit(1).execute()
    if not res.data:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Customer not found")
    cust = res.data[0]
    inv_rows = (
        get_admin_client().table("invoices")
        .select("status, total, created_at")
        .eq("user_id", user.id)
        .eq("customer_id", str(customer_id))
        .execute()
        .data or []
    )
    invoice_count = 0
    total_spent = 0.0
    pending_due = 0.0
    last_invoice_at = None
    for r in inv_rows:
        if r["status"] == "cancelled":
            continue
        invoice_count += 1
        amt = float(r["total"])
        total_spent += amt
        if r["status"] == "issued":
            pending_due += amt
        if not last_invoice_at or (r["created_at"] and r["created_at"] > last_invoice_at):
            last_invoice_at = r["created_at"]
    return {
        **cust,
        "invoice_count": invoice_count,
        "total_spent": round(total_spent, 2),
        "pending_due": round(pending_due, 2),
        "last_invoice_at": last_invoice_at,
    }


@router.get("/{customer_id}/invoices", response_model=Page[InvoiceListItem], summary="A customer's invoice history")
def customer_invoices(
    customer_id: UUID,
    status_filter: str | None = Query(None, alias="status", pattern="^(issued|paid|cancelled)$"),
    payment_method: str | None = Query(None),
    q: str | None = Query(None, description="Search by invoice number"),
    date_from: str | None = Query(None),
    date_to: str | None = Query(None),
    sort: Literal["newest", "oldest", "highest", "lowest"] = "newest",
    limit: int = Query(25, ge=1, le=200),
    offset: int = Query(0, ge=0),
    user: CurrentUser = Depends(get_current_user),
):
    cust = get_customer(customer_id, user)
    query = (
        get_admin_client().table("invoices").select("*", count="exact")
        .eq("user_id", user.id).eq("customer_id", str(customer_id))
    )
    if status_filter:
        query = query.eq("status", status_filter)
    if payment_method:
        pm = payment_method.strip()
        if pm.lower() == "none":
            query = query.is_("payment_method", "null")
        else:
            query = query.eq("payment_method", pm)
    if q:
        safe = sanitize_search(q)
        if safe:
            query = query.ilike("invoice_number", f"%{safe}%")
    start_iso, end_iso = date_bounds_iso(date_from, date_to)
    if start_iso:
        query = query.gte("created_at", start_iso)
    if end_iso:
        query = query.lt("created_at", end_iso)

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
    items = [
        InvoiceListItem(**{**r, "customer_name": cust["name"], "customer_phone": cust["phone"]})
        for r in rows
    ]
    return Page[InvoiceListItem](
        items=items,
        total=total,
        limit=limit,
        offset=offset,
        has_more=(offset + len(items)) < total,
    )


@router.patch("/{customer_id}", response_model=CustomerOut, summary="Update a customer")
def update_customer(customer_id: UUID, body: CustomerUpdate, user: CurrentUser = Depends(get_current_user)):
    data = body.model_dump(mode="json", exclude_unset=True)
    if not data:
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "No fields to update")
    try:
        res = _t().update(data).eq("id", str(customer_id)).eq("user_id", user.id).execute()
    except Exception as e:
        code, msg = friendly_db_error(e)
        raise HTTPException(code, "A customer with this phone number already exists" if code == 409 else msg)
    if not res.data:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Customer not found")
    return res.data[0]


@router.delete("/{customer_id}", response_model=Message, summary="Delete a customer (only if they have no invoices)")
def delete_customer(customer_id: UUID, user: CurrentUser = Depends(get_current_user)):
    try:
        res = _t().delete().eq("id", str(customer_id)).eq("user_id", user.id).execute()
    except Exception as e:
        code, msg = friendly_db_error(e)
        raise HTTPException(code, "Customer has invoices and cannot be deleted" if code == 409 else msg)
    if not res.data:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Customer not found")
    return Message(message="Customer deleted")
