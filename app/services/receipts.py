"""Receipt pipeline: build PDF -> store in Supabase Storage -> sign URL."""

from app.config import get_settings
from app.db import get_admin_client
from app.services import pdf as pdf_service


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
