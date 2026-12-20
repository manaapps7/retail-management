"""User + business profile (strict 1:1: one user owns exactly one business)."""
from fastapi import APIRouter, Depends, HTTPException, status
from pydantic import BaseModel

from app.auth import CurrentUser, get_current_user
from app.db import get_admin_client
from app.schemas import BusinessCreate, BusinessOut, BusinessUpdate, Message
from app.utils import friendly_db_error

router = APIRouter(tags=["User & Business"])


class MeOut(BaseModel):
    user_id: str
    email: str | None = None
    business: BusinessOut | None = None


def _get_business(user_id: str) -> dict | None:
    res = get_admin_client().table("businesses").select("*").eq("user_id", user_id).limit(1).execute()
    return res.data[0] if res.data else None


def _dump(model: BaseModel) -> dict:
    return model.model_dump(mode="json", exclude_unset=True)


@router.get("/users/me", response_model=MeOut, summary="Current user and their business (if created)")
def me(user: CurrentUser = Depends(get_current_user)):
    return MeOut(user_id=user.id, email=user.email, business=_get_business(user.id))


@router.delete("/users/me", response_model=Message, summary="Delete my account and ALL my data")
def delete_me(user: CurrentUser = Depends(get_current_user)):
    admin = get_admin_client()
    try:
        # Receipt PDFs live in storage and are not removed by FK cascades.
        files = admin.storage.from_("receipts").list(user.id)
        if files:
            admin.storage.from_("receipts").remove([f"{user.id}/{f['name']}" for f in files])
        # Deleting the auth user cascades to businesses, stock, customers, invoices.
        admin.auth.admin.delete_user(user.id)
    except Exception as e:
        code, msg = friendly_db_error(e)
        raise HTTPException(code, msg)
    return Message(message="Account and all associated data deleted")


# ---------------- Business ----------------
@router.post("/business", response_model=BusinessOut, status_code=status.HTTP_201_CREATED,
             summary="Create my business profile (one per user)")
def create_business(body: BusinessCreate, user: CurrentUser = Depends(get_current_user)):
    if _get_business(user.id):
        raise HTTPException(status.HTTP_409_CONFLICT, "Business already exists. Use PATCH /business to update it.")
    row = {**_dump(body), "user_id": user.id}
    try:
        res = get_admin_client().table("businesses").insert(row).execute()
    except Exception as e:
        code, msg = friendly_db_error(e)
        raise HTTPException(code, msg)
    return res.data[0]


@router.get("/business", response_model=BusinessOut, summary="Get my business profile")
def get_business(user: CurrentUser = Depends(get_current_user)):
    biz = _get_business(user.id)
    if not biz:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Business not created yet. POST /business first.")
    return biz


@router.patch("/business", response_model=BusinessOut, summary="Update my business profile")
def update_business(body: BusinessUpdate, user: CurrentUser = Depends(get_current_user)):
    data = _dump(body)
    if not data:
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "No fields to update")
    res = get_admin_client().table("businesses").update(data).eq("user_id", user.id).execute()
    if not res.data:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "Business not created yet. POST /business first.")
    return res.data[0]
