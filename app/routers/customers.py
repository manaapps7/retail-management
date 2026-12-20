from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Query, status

from app.auth import CurrentUser, get_current_user
from app.db import get_admin_client
from app.schemas import CustomerCreate, CustomerOut, CustomerUpdate, InvoiceListItem, Message
from app.utils import friendly_db_error, normalize_phone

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


@router.get("", response_model=list[CustomerOut], summary="List customers")
def list_customers(
    q: str | None = Query(None, description="Search by name or phone"),
    limit: int = Query(50, ge=1, le=200),
    offset: int = Query(0, ge=0),
    user: CurrentUser = Depends(get_current_user),
):
    query = _t().select("*").eq("user_id", user.id)
    if q:
        safe = q.replace(",", " ").replace("(", " ").replace(")", " ")
        query = query.or_(f"name.ilike.%{safe}%,phone.ilike.%{safe}%")
    return query.order("name").range(offset, offset + limit - 1).execute().data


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


@router.get("/{customer_id}", response_model=CustomerOut, summary="Get a customer")
def get_customer(customer_id: UUID, user: CurrentUser = Depends(get_current_user)):
    res = _t().select("*").eq("id", str(customer_id)).eq("user_id", user.id).limit(1).execute()
    if not res.data:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Customer not found")
    return res.data[0]


@router.get("/{customer_id}/invoices", response_model=list[InvoiceListItem], summary="A customer's invoice history")
def customer_invoices(
    customer_id: UUID,
    limit: int = Query(50, ge=1, le=200),
    offset: int = Query(0, ge=0),
    user: CurrentUser = Depends(get_current_user),
):
    cust = get_customer(customer_id, user)
    res = (
        get_admin_client().table("invoices").select("*")
        .eq("user_id", user.id).eq("customer_id", str(customer_id))
        .order("created_at", desc=True).range(offset, offset + limit - 1).execute()
    )
    return [
        {**r, "customer_name": cust["name"], "customer_phone": cust["phone"]} for r in res.data
    ]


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
