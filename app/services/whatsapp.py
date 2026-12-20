"""WhatsApp Cloud API (Meta) delivery of PDF receipts.

Two modes:
  * Template mode (WHATSAPP_TEMPLATE_NAME set): sends an approved template whose
    header is a DOCUMENT. Required for business-initiated messages, i.e. when the
    customer has not messaged you in the last 24 hours (the normal retail case).
  * Plain mode: sends a regular document message. Meta only delivers these inside
    the 24-hour customer-service window.

Template setup (Meta Business Manager -> WhatsApp -> Message templates):
  Category: Utility. Header: Document. Body with 3 variables, e.g.
    "Hi {{1}}, thank you for shopping at {{2}}. Your invoice {{3}} is attached."
"""
import httpx

from app.config import get_settings


class WhatsAppError(Exception):
    pass


async def send_receipt(
    *,
    to_phone_e164: str,
    pdf_url: str,
    filename: str,
    customer_name: str,
    business_name: str,
    invoice_number: str,
    total_text: str,
) -> str:
    """Send the receipt PDF. Returns the WhatsApp message id. Raises WhatsAppError."""
    s = get_settings()
    if not s.whatsapp_enabled:
        raise WhatsAppError("WhatsApp sending is disabled (WHATSAPP_ENABLED=false)")
    if not s.whatsapp_token or not s.whatsapp_phone_number_id:
        raise WhatsAppError("WhatsApp credentials are not configured")

    to = to_phone_e164.lstrip("+")
    url = f"https://graph.facebook.com/{s.whatsapp_api_version}/{s.whatsapp_phone_number_id}/messages"
    headers = {"Authorization": f"Bearer {s.whatsapp_token}"}

    if s.whatsapp_template_name:
        payload = {
            "messaging_product": "whatsapp",
            "to": to,
            "type": "template",
            "template": {
                "name": s.whatsapp_template_name,
                "language": {"code": s.whatsapp_template_lang},
                "components": [
                    {
                        "type": "header",
                        "parameters": [
                            {"type": "document", "document": {"link": pdf_url, "filename": filename}}
                        ],
                    },
                    {
                        "type": "body",
                        "parameters": [
                            {"type": "text", "text": customer_name},
                            {"type": "text", "text": business_name},
                            {"type": "text", "text": invoice_number},
                        ],
                    },
                ],
            },
        }
    else:
        payload = {
            "messaging_product": "whatsapp",
            "to": to,
            "type": "document",
            "document": {
                "link": pdf_url,
                "filename": filename,
                "caption": f"Hi {customer_name}, thank you for shopping at {business_name}. "
                           f"Invoice {invoice_number} - total {total_text}.",
            },
        }

    try:
        async with httpx.AsyncClient(timeout=20) as client:
            r = await client.post(url, json=payload, headers=headers)
    except httpx.HTTPError as e:
        raise WhatsAppError(f"Network error talking to WhatsApp: {e}") from e

    if r.status_code >= 400:
        try:
            detail = r.json().get("error", {}).get("message", r.text)
        except Exception:
            detail = r.text
        raise WhatsAppError(f"WhatsApp API error {r.status_code}: {detail}")

    data = r.json()
    msgs = data.get("messages") or []
    return msgs[0].get("id", "") if msgs else ""
