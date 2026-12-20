from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Query, Response, status

from app.auth import CurrentUser, get_current_user
from app.db import get_admin_client
from app.schemas import InvoiceCreate, InvoiceListItem, InvoiceOut, InvoiceUpdate
from app.services import receipts
from app.utils import friendly_db_error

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


def _to_out(row: dict) -> dict:
    out = dict(row)
    out["receipt_url"] = receipts.signed_receipt_url(row.get("pdf_path"))
    return out


@router.post("", response_model=InvoiceOut, status_code=status.HTTP_201_CREATED,
             summary="Generate an invoice (auto-saves the customer by phone, deducts stock, stores PDF, sends WhatsApp)")
async def create_invoice(body: InvoiceCreate, user: CurrentUser = Depends(get_current_user)):
    business = _business(user.id)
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
    invoice = _load_invoice(user.id, invoice_id)

    # Receipt: always generate + store; WhatsApp is best-effort and never fails the sale.
    try:
        path = receipts.generate_and_store(user.id, business, invoice["customer"], invoice, invoice["items"])
        invoice["pdf_path"] = path
    except Exception as e:
        admin.table("invoices").update(
            {"whatsapp_status": "failed", "whatsapp_error": f"Receipt generation failed: {e}"[:500]}
        ).eq("id", invoice_id).execute()
        invoice["whatsapp_status"] = "failed"
        invoice["whatsapp_error"] = f"Receipt generation failed: {e}"[:500]
        return _to_out(invoice)

    if body.send_whatsapp:
        outcome = await receipts.send_via_whatsapp(user.id, business, invoice["customer"], invoice, path)
        invoice.update(outcome)

    return _to_out(invoice)


@router.get("", response_model=list[InvoiceListItem], summary="List invoices")
def list_invoices(
    status_filter: str | None = Query(None, alias="status", pattern="^(issued|paid|cancelled)$"),
    customer_id: UUID | None = None,
    limit: int = Query(50, ge=1, le=200),
    offset: int = Query(0, ge=0),
    user: CurrentUser = Depends(get_current_user),
):
    query = get_admin_client().table("invoices").select("*, customers(name, phone)").eq("user_id", user.id)
    if status_filter:
        query = query.eq("status", status_filter)
    if customer_id:
        query = query.eq("customer_id", str(customer_id))
    rows = query.order("created_at", desc=True).range(offset, offset + limit - 1).execute().data
    out = []
    for r in rows:
        c = r.pop("customers", None) or {}
        out.append({**r, "customer_name": c.get("name"), "customer_phone": c.get("phone")})
    return out


@router.get("/{invoice_id}", response_model=InvoiceOut, summary="Get an invoice with items and receipt link")
def get_invoice(invoice_id: UUID, user: CurrentUser = Depends(get_current_user)):
    return _to_out(_load_invoice(user.id, str(invoice_id)))


@router.patch("/{invoice_id}", response_model=InvoiceOut,
              summary="Update status (issued/paid), payment method or notes")
def update_invoice(invoice_id: UUID, body: InvoiceUpdate, user: CurrentUser = Depends(get_current_user)):
    data = body.model_dump(exclude_unset=True)
    if not data:
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "No fields to update")
    current = _load_invoice(user.id, str(invoice_id))
    if current["status"] == "cancelled":
        raise HTTPException(status.HTTP_409_CONFLICT, "Cancelled invoices cannot be edited")
    get_admin_client().table("invoices").update(data).eq("id", str(invoice_id)).eq("user_id", user.id).execute()
    return _to_out(_load_invoice(user.id, str(invoice_id)))


@router.post("/{invoice_id}/send-whatsapp", response_model=InvoiceOut, summary="(Re)send the receipt on WhatsApp")
async def resend_whatsapp(invoice_id: UUID, user: CurrentUser = Depends(get_current_user)):
    invoice = _load_invoice(user.id, str(invoice_id))
    if invoice["status"] == "cancelled":
        raise HTTPException(status.HTTP_409_CONFLICT, "Cancelled invoices cannot be sent")
    business = _business(user.id)
    path = invoice.get("pdf_path")
    if not path:
        path = receipts.generate_and_store(user.id, business, invoice["customer"], invoice, invoice["items"])
    outcome = await receipts.send_via_whatsapp(user.id, business, invoice["customer"], invoice, path)
    invoice.update(outcome)
    invoice["pdf_path"] = path
    return _to_out(invoice)


@router.get("/{invoice_id}/pdf", summary="Download the PDF receipt")
def download_pdf(invoice_id: UUID, user: CurrentUser = Depends(get_current_user)):
    invoice = _load_invoice(user.id, str(invoice_id))
    business = _business(user.id)
    path = invoice.get("pdf_path") or receipts.generate_and_store(
        user.id, business, invoice["customer"], invoice, invoice["items"]
    )
    data = get_admin_client().storage.from_(receipts.get_settings().supabase_receipts_bucket).download(path)
    return Response(
        content=data, media_type="application/pdf",
        headers={"Content-Disposition": f'inline; filename="{invoice["invoice_number"]}.pdf"'},
    )


@router.post("/{invoice_id}/cancel", response_model=InvoiceOut, summary="Cancel an invoice and restore its stock")
def cancel_invoice(invoice_id: UUID, user: CurrentUser = Depends(get_current_user)):
    _load_invoice(user.id, str(invoice_id))  # 404 if not ours
    try:
        get_admin_client().rpc("cancel_invoice", {"p_user_id": user.id, "p_invoice_id": str(invoice_id)}).execute()
    except Exception as e:
        code, msg = friendly_db_error(e)
        raise HTTPException(code, msg)
    return _to_out(_load_invoice(user.id, str(invoice_id)))


@router.delete("/{invoice_id}", status_code=status.HTTP_204_NO_CONTENT,
               summary="Delete a CANCELLED invoice permanently")
def delete_invoice(invoice_id: UUID, user: CurrentUser = Depends(get_current_user)):
    """Only cancelled invoices can be deleted so that stock and sales records stay consistent."""
    inv = _load_invoice(user.id, str(invoice_id))
    if inv["status"] != "cancelled":
        raise HTTPException(status.HTTP_409_CONFLICT, "Cancel the invoice first; only cancelled invoices can be deleted")
    admin = get_admin_client()
    if inv.get("pdf_path"):
        try:
            admin.storage.from_(receipts.get_settings().supabase_receipts_bucket).remove([inv["pdf_path"]])
        except Exception:
            pass
    admin.table("invoices").delete().eq("id", str(invoice_id)).eq("user_id", user.id).execute()
    return Response(status_code=status.HTTP_204_NO_CONTENT)
