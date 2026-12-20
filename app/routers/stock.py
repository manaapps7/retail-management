from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Query, status

from app.auth import CurrentUser, get_current_user
from app.db import get_admin_client
from app.schemas import Message, StockAdjust, StockCreate, StockOut, StockUpdate
from app.utils import friendly_db_error

router = APIRouter(prefix="/stock", tags=["Stock"])


def _t():
    return get_admin_client().table("stock_items")


@router.post("", response_model=StockOut, status_code=status.HTTP_201_CREATED, summary="Add a stock item")
def create_item(body: StockCreate, user: CurrentUser = Depends(get_current_user)):
    row = {**body.model_dump(mode="json"), "user_id": user.id}
    try:
        res = _t().insert(row).execute()
    except Exception as e:
        code, msg = friendly_db_error(e)
        raise HTTPException(code, "SKU already used by another item" if code == 409 else msg)
    return res.data[0]


@router.get("", response_model=list[StockOut], summary="List stock items")
def list_items(
    q: str | None = Query(None, description="Search by name or SKU"),
    low_stock: bool = Query(False, description="Only items at or below their low-stock threshold"),
    include_inactive: bool = False,
    limit: int = Query(50, ge=1, le=200),
    offset: int = Query(0, ge=0),
    user: CurrentUser = Depends(get_current_user),
):
    query = _t().select("*").eq("user_id", user.id)
    if not include_inactive:
        query = query.eq("is_active", True)
    if q:
        safe = q.replace(",", " ").replace("(", " ").replace(")", " ")
        query = query.or_(f"name.ilike.%{safe}%,sku.ilike.%{safe}%")
    res = query.order("name").range(offset, offset + limit - 1 if not low_stock else offset + 999).execute()
    rows = res.data
    if low_stock:
        # PostgREST can't compare two columns directly, so filter here.
        rows = [r for r in rows if float(r["quantity"]) <= float(r["low_stock_threshold"])][:limit]
    return rows


@router.get("/{item_id}", response_model=StockOut, summary="Get a stock item")
def get_item(item_id: UUID, user: CurrentUser = Depends(get_current_user)):
    res = _t().select("*").eq("id", str(item_id)).eq("user_id", user.id).limit(1).execute()
    if not res.data:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Stock item not found")
    return res.data[0]


@router.patch("/{item_id}", response_model=StockOut, summary="Update a stock item")
def update_item(item_id: UUID, body: StockUpdate, user: CurrentUser = Depends(get_current_user)):
    data = body.model_dump(mode="json", exclude_unset=True)
    if not data:
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "No fields to update")
    try:
        res = _t().update(data).eq("id", str(item_id)).eq("user_id", user.id).execute()
    except Exception as e:
        code, msg = friendly_db_error(e)
        raise HTTPException(code, "SKU already used by another item" if code == 409 else msg)
    if not res.data:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Stock item not found")
    return res.data[0]


@router.post("/{item_id}/adjust", response_model=StockOut, summary="Add or remove quantity (restock / write-off)")
def adjust_item(item_id: UUID, body: StockAdjust, user: CurrentUser = Depends(get_current_user)):
    item = get_item(item_id, user)
    new_qty = float(item["quantity"]) + float(body.delta)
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
    return res.data[0]


@router.delete("/{item_id}", response_model=Message, summary="Delete a stock item")
def delete_item(item_id: UUID, user: CurrentUser = Depends(get_current_user)):
    """Past invoices keep their own copy of the item name/price, so deletion is safe."""
    res = _t().delete().eq("id", str(item_id)).eq("user_id", user.id).execute()
    if not res.data:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Stock item not found")
    return Message(message="Stock item deleted")
