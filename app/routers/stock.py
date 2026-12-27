from decimal import Decimal
from typing import Literal
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Query, status

from app.auth import CurrentUser, get_current_user
from app.db import get_admin_client
from app.schemas import (
    Message,
    Page,
    StockAdjust,
    StockCreate,
    StockHistoryOut,
    StockOut,
    StockPage,
    StockSummary,
    StockUpdate,
)
from app.utils import date_bounds_iso, friendly_db_error, sanitize_search

router = APIRouter(prefix="/stock", tags=["Stock"])


def _t():
    return get_admin_client().table("stock_items")


def _ht():
    return get_admin_client().table("stock_history")


def _log_history(
    user_id: str,
    item: dict,
    change_type: str,
    delta: float,
    qty_before: float,
    qty_after: float,
    comment: str | None = None,
):
    if delta == 0:
        return
    try:
        _ht().insert({
            "user_id": user_id,
            "stock_item_id": item["id"],
            "item_name": item["name"],
            "unit": item.get("unit") or "pcs",
            "change_type": change_type,
            "quantity_change": round(delta, 3),
            "quantity_before": round(qty_before, 3),
            "quantity_after": round(qty_after, 3),
            "comment": comment.strip() if comment and comment.strip() else None,
        }).execute()
    except Exception:
        # Don't fail the stock mutation if history insert races during migration rollout
        pass


def _stock_summary(user_id: str) -> StockSummary:
    res = _t().select("quantity, price, low_stock_threshold").eq("user_id", user_id).eq("is_active", True).execute()
    rows = res.data or []
    low_count = 0
    out_count = 0
    stock_value = Decimal("0")
    for r in rows:
        q = Decimal(str(r["quantity"]))
        p = Decimal(str(r["price"]))
        th = Decimal(str(r["low_stock_threshold"]))
        stock_value += q * p
        if q <= 0:
            out_count += 1
        elif th > 0 and q <= th:
            low_count += 1
    return StockSummary(total=len(rows), stock_value=round(stock_value, 2), low_count=low_count, out_count=out_count)


@router.post("", response_model=StockOut, status_code=status.HTTP_201_CREATED, summary="Add a stock item")
def create_item(body: StockCreate, user: CurrentUser = Depends(get_current_user)):
    row = {**body.model_dump(mode="json"), "user_id": user.id}
    try:
        res = _t().insert(row).execute()
    except Exception as e:
        code, msg = friendly_db_error(e)
        raise HTTPException(code, "SKU already used by another item" if code == 409 else msg)
    item = res.data[0]
    init_qty = float(item["quantity"])
    if init_qty > 0:
        _log_history(user.id, item, "initial", init_qty, 0.0, init_qty, "Initial stock added")
    return item


@router.get("/history", response_model=Page[StockHistoryOut], summary="Paginated stock movement history")
def list_history(
    stock_item_id: UUID | None = None,
    change_type: Literal["initial", "added", "decreased", "invoice_debit", "invoice_restore"] | None = None,
    q: str | None = Query(None, description="Search by item name, invoice number, or comment"),
    date_from: str | None = Query(None, description="YYYY-MM-DD"),
    date_to: str | None = Query(None, description="YYYY-MM-DD"),
    limit: int = Query(25, ge=1, le=200),
    offset: int = Query(0, ge=0),
    user: CurrentUser = Depends(get_current_user),
):
    query = _ht().select("*", count="exact").eq("user_id", user.id)
    if stock_item_id:
        query = query.eq("stock_item_id", str(stock_item_id))
    if change_type:
        query = query.eq("change_type", change_type)
    if q:
        safe = sanitize_search(q)
        if safe:
            query = query.or_(f"item_name.ilike.%{safe}%,invoice_number.ilike.%{safe}%,comment.ilike.%{safe}%")
    start_iso, end_iso = date_bounds_iso(date_from, date_to)
    if start_iso:
        query = query.gte("created_at", start_iso)
    if end_iso:
        query = query.lt("created_at", end_iso)

    res = query.order("created_at", desc=True).range(offset, offset + limit - 1).execute()
    items = res.data or []
    total = res.count if res.count is not None else len(items)
    return Page[StockHistoryOut](
        items=items,
        total=total,
        limit=limit,
        offset=offset,
        has_more=(offset + len(items)) < total,
    )


@router.get("", response_model=StockPage, summary="List stock items with filters, summary & pagination")
def list_items(
    q: str | None = Query(None, description="Search by name or SKU"),
    low_stock: bool = Query(False, description="Only items needing restock"),
    stock_status: Literal["all", "in_stock", "low_stock", "out_of_stock", "alert"] = Query("all"),
    include_inactive: bool = False,
    sort: Literal["name_asc", "name_desc", "qty_asc", "qty_desc", "price_asc", "price_desc", "recent"] = "name_asc",
    limit: int = Query(25, ge=1, le=200),
    offset: int = Query(0, ge=0),
    user: CurrentUser = Depends(get_current_user),
):
    effective_status = "alert" if (low_stock and stock_status == "all") else stock_status
    summary = _stock_summary(user.id)

    order_map = {
        "name_asc": ("name", False),
        "name_desc": ("name", True),
        "qty_asc": ("quantity", False),
        "qty_desc": ("quantity", True),
        "price_asc": ("price", False),
        "price_desc": ("price", True),
        "recent": ("updated_at", True),
    }
    col, desc = order_map[sort]

    # For column-to-column comparisons (quantity vs low_stock_threshold), filter accurately in Python
    if effective_status in ("in_stock", "low_stock", "alert"):
        query = _t().select("*").eq("user_id", user.id)
        if not include_inactive:
            query = query.eq("is_active", True)
        if q:
            safe = sanitize_search(q)
            if safe:
                query = query.or_(f"name.ilike.%{safe}%,sku.ilike.%{safe}%")
        rows = query.order(col, desc=desc).execute().data or []

        def matches(r: dict) -> bool:
            qv = float(r["quantity"])
            th = float(r["low_stock_threshold"])
            if effective_status == "low_stock":
                return qv > 0 and th > 0 and qv <= th
            if effective_status == "alert":
                return qv <= 0 or (th > 0 and qv <= th)
            # in_stock
            return qv > 0 and not (th > 0 and qv <= th)

        filtered = [r for r in rows if matches(r)]
        total = len(filtered)
        page_items = filtered[offset : offset + limit]
    else:
        query = _t().select("*", count="exact").eq("user_id", user.id)
        if not include_inactive:
            query = query.eq("is_active", True)
        if q:
            safe = sanitize_search(q)
            if safe:
                query = query.or_(f"name.ilike.%{safe}%,sku.ilike.%{safe}%")
        if effective_status == "out_of_stock":
            query = query.lte("quantity", 0)
        res = query.order(col, desc=desc).range(offset, offset + limit - 1).execute()
        page_items = res.data or []
        total = res.count if res.count is not None else len(page_items)

    return StockPage(
        items=page_items,
        total=total,
        limit=limit,
        offset=offset,
        has_more=(offset + len(page_items)) < total,
        summary=summary,
    )


@router.get("/{item_id}", response_model=StockOut, summary="Get a stock item")
def get_item(item_id: UUID, user: CurrentUser = Depends(get_current_user)):
    res = _t().select("*").eq("id", str(item_id)).eq("user_id", user.id).limit(1).execute()
    if not res.data:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Stock item not found")
    return res.data[0]


@router.get("/{item_id}/history", response_model=Page[StockHistoryOut], summary="Movement history for one stock item")
def item_history(
    item_id: UUID,
    change_type: Literal["initial", "added", "decreased", "invoice_debit", "invoice_restore"] | None = None,
    limit: int = Query(25, ge=1, le=200),
    offset: int = Query(0, ge=0),
    user: CurrentUser = Depends(get_current_user),
):
    get_item(item_id, user)
    return list_history(stock_item_id=item_id, change_type=change_type, q=None, date_from=None, date_to=None, limit=limit, offset=offset, user=user)


@router.patch("/{item_id}", response_model=StockOut, summary="Update a stock item")
def update_item(item_id: UUID, body: StockUpdate, user: CurrentUser = Depends(get_current_user)):
    existing = get_item(item_id, user)
    data = body.model_dump(mode="json", exclude_unset=True)
    comment = data.pop("quantity_comment", None)
    if not data:
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "No fields to update")
    try:
        res = _t().update(data).eq("id", str(item_id)).eq("user_id", user.id).execute()
    except Exception as e:
        code, msg = friendly_db_error(e)
        raise HTTPException(code, "SKU already used by another item" if code == 409 else msg)
    if not res.data:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Stock item not found")
    updated = res.data[0]

    if "quantity" in data:
        old_qty = float(existing["quantity"])
        new_qty = float(updated["quantity"])
        delta = new_qty - old_qty
        if delta != 0:
            _log_history(
                user.id,
                updated,
                "added" if delta > 0 else "decreased",
                delta,
                old_qty,
                new_qty,
                comment or "Stock updated manually",
            )
    return updated


@router.post("/{item_id}/adjust", response_model=StockOut, summary="Add or remove quantity (restock / write-off)")
def adjust_item(item_id: UUID, body: StockAdjust, user: CurrentUser = Depends(get_current_user)):
    item = get_item(item_id, user)
    old_qty = float(item["quantity"])
    delta = float(body.delta)
    if delta == 0:
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "Adjustment amount cannot be zero")
    new_qty = old_qty + delta
    if new_qty < 0:
        raise HTTPException(status.HTTP_409_CONFLICT, f"Cannot remove more than available ({item['quantity']})")
    # Optimistic guard: only apply if quantity is unchanged since we read it.
    res = (
        _t().update({"quantity": new_qty})
        .eq("id", str(item_id)).eq("user_id", user.id).eq("quantity", item["quantity"])
        .execute()
    )
    if not res.data:
        raise HTTPException(status.HTTP_409_CONFLICT, "Stock changed while adjusting. Please retry.")
    updated = res.data[0]
    _log_history(
        user.id,
        updated,
        "added" if delta > 0 else "decreased",
        delta,
        old_qty,
        new_qty,
        body.reason or ("Restocked" if delta > 0 else "Decreased manually"),
    )
    return updated


@router.delete("/{item_id}", response_model=Message, summary="Delete a stock item")
def delete_item(item_id: UUID, user: CurrentUser = Depends(get_current_user)):
    """Past invoices and stock history keep their own snapshot of the item name."""
    res = _t().delete().eq("id", str(item_id)).eq("user_id", user.id).execute()
    if not res.data:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Stock item not found")
    return Message(message="Stock item deleted")
