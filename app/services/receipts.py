"""Receipt pipeline: build PDF -> store in Supabase Storage -> sign URL -> WhatsApp."""
from decimal import Decimal

from app.config import get_settings
from app.db import get_admin_client
from app.services import pdf as pdf_service
from app.services import whatsapp


def receipt_path(user_id: str, invoice_number: str) -> str:
    return f"{user_id}/{invoice_number}.pdf"


def signed_receipt_url(path: str | None) -> str | None:
    if not path:
        return None
    s = get_settings()
    try:
        res = get_admin_client().storage.from_(s.supabase_receipts_bucket).create_signed_url(
            path, s.signed_url_ttl_seconds
        )
        return res.get("signedURL") or res.get("signedUrl")
    except Exception:
        return None


def generate_and_store(user_id: str, business: dict, customer: dict, invoice: dict, items: list[dict]) -> str:
    """Create the PDF, upload it (overwrite allowed) and record pdf_path. Returns the path."""
    s = get_settings()
    admin = get_admin_client()
    data = pdf_service.build_receipt_pdf(business, customer, invoice, items)
    path = receipt_path(user_id, invoice["invoice_number"])
    admin.storage.from_(s.supabase_receipts_bucket).upload(
        path, data, {"content-type": "application/pdf", "upsert": "true"}
    )
    admin.table("invoices").update({"pdf_path": path}).eq("id", invoice["id"]).eq("user_id", user_id).execute()
    return path


async def send_via_whatsapp(user_id: str, business: dict, customer: dict, invoice: dict, pdf_path: str) -> dict:
    """Send the stored receipt; persist the outcome on the invoice. Never raises."""
    admin = get_admin_client()
    url = signed_receipt_url(pdf_path)
    update: dict
    try:
        if not url:
            raise whatsapp.WhatsAppError("Could not create a download link for the receipt")
        cur = business.get("currency") or "INR"
        msg_id = await whatsapp.send_receipt(
            to_phone_e164=customer["phone"],
            pdf_url=url,
            filename=f"{invoice['invoice_number']}.pdf",
            customer_name=customer["name"],
            business_name=business["name"],
            invoice_number=invoice["invoice_number"],
            total_text=f"{cur} {Decimal(str(invoice['total'])):,.2f}",
        )
        update = {"whatsapp_status": "sent", "whatsapp_message_id": msg_id, "whatsapp_error": None}
    except whatsapp.WhatsAppError as e:
        update = {"whatsapp_status": "failed", "whatsapp_error": str(e)[:500]}
    except Exception as e:  # defensive: never let delivery break invoice creation
        update = {"whatsapp_status": "failed", "whatsapp_error": f"Unexpected error: {e}"[:500]}

    admin.table("invoices").update(update).eq("id", invoice["id"]).eq("user_id", user_id).execute()
    return update
