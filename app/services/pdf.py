"""PDF receipt generation (reportlab)."""
from datetime import datetime
from decimal import Decimal
from io import BytesIO

from reportlab.lib import colors
from reportlab.lib.pagesizes import A4
from reportlab.lib.styles import ParagraphStyle, getSampleStyleSheet
from reportlab.lib.units import mm
from reportlab.platypus import Paragraph, SimpleDocTemplate, Spacer, Table, TableStyle

# Built-in PDF fonts cannot render the rupee sign, so use the ISO code.
_CURRENCY_LABEL = {"INR": "Rs.", "USD": "$", "EUR": "EUR ", "GBP": "GBP "}


def _money(value, currency: str) -> str:
    sym = _CURRENCY_LABEL.get(currency, f"{currency} ")
    return f"{sym}{Decimal(str(value)):,.2f}"


def _qty(value) -> str:
    d = Decimal(str(value)).normalize()
    return f"{d:f}"


def build_receipt_pdf(business: dict, customer: dict, invoice: dict, items: list[dict]) -> bytes:
    cur = business.get("currency") or "INR"
    buf = BytesIO()
    doc = SimpleDocTemplate(
        buf, pagesize=A4, leftMargin=18 * mm, rightMargin=18 * mm,
        topMargin=16 * mm, bottomMargin=16 * mm,
        title=f"Invoice {invoice['invoice_number']}",
    )
    ss = getSampleStyleSheet()
    h1 = ParagraphStyle("h1", parent=ss["Title"], fontSize=20, alignment=0, spaceAfter=2)
    small = ParagraphStyle("small", parent=ss["Normal"], fontSize=9, leading=12, textColor=colors.HexColor("#444444"))
    normal = ParagraphStyle("n", parent=ss["Normal"], fontSize=10, leading=13)
    right = ParagraphStyle("r", parent=normal, alignment=2)

    story = []

    # Header: business on the left, invoice meta on the right
    biz_lines = [Paragraph(f"<b>{_esc(business['name'])}</b>", ParagraphStyle("b", parent=normal, fontSize=14))]
    for key, label in (("address", ""), ("phone", "Phone: "), ("email", "Email: "), ("gstin", "GSTIN: ")):
        if business.get(key):
            biz_lines.append(Paragraph(f"{label}{_esc(business[key])}", small))

    created = invoice.get("created_at")
    try:
        created_dt = datetime.fromisoformat(str(created).replace("Z", "+00:00"))
        date_str = created_dt.strftime("%d %b %Y, %I:%M %p")
    except Exception:
        date_str = str(created or "")

    meta = [
        Paragraph("<b>INVOICE</b>", ParagraphStyle("t", parent=normal, fontSize=16, alignment=2)),
        Paragraph(f"No: <b>{_esc(invoice['invoice_number'])}</b>", right),
        Paragraph(f"Date: {_esc(date_str)}", right),
        Paragraph(f"Status: {_esc(invoice['status'].upper())}", right),
    ]
    header = Table([[biz_lines, meta]], colWidths=[100 * mm, 74 * mm])
    header.setStyle(TableStyle([("VALIGN", (0, 0), (-1, -1), "TOP")]))
    story += [header, Spacer(1, 6 * mm)]

    # Bill to
    story.append(Paragraph("<b>Bill to</b>", small))
    story.append(Paragraph(_esc(customer["name"]), normal))
    story.append(Paragraph(_esc(customer["phone"]), small))
    if customer.get("address"):
        story.append(Paragraph(_esc(customer["address"]), small))
    story.append(Spacer(1, 6 * mm))

    # Items
    rows = [["#", "Item", "Qty", "Rate", "Tax %", "Amount"]]
    for i, it in enumerate(items, 1):
        rows.append([
            str(i),
            Paragraph(_esc(it["name"]), normal),
            f"{_qty(it['quantity'])} {it.get('unit') or ''}".strip(),
            _money(it["unit_price"], cur),
            f"{Decimal(str(it['tax_percent'])).normalize():f}%",
            _money(it["line_subtotal"], cur),
        ])
    table = Table(rows, colWidths=[9 * mm, 64 * mm, 24 * mm, 28 * mm, 17 * mm, 32 * mm], repeatRows=1)
    table.setStyle(TableStyle([
        ("BACKGROUND", (0, 0), (-1, 0), colors.HexColor("#1f2937")),
        ("TEXTCOLOR", (0, 0), (-1, 0), colors.white),
        ("FONTNAME", (0, 0), (-1, 0), "Helvetica-Bold"),
        ("FONTSIZE", (0, 0), (-1, -1), 9),
        ("ALIGN", (2, 0), (-1, -1), "RIGHT"),
        ("VALIGN", (0, 0), (-1, -1), "MIDDLE"),
        ("ROWBACKGROUNDS", (0, 1), (-1, -1), [colors.white, colors.HexColor("#f3f4f6")]),
        ("LINEBELOW", (0, -1), (-1, -1), 0.5, colors.HexColor("#9ca3af")),
        ("TOPPADDING", (0, 0), (-1, -1), 5),
        ("BOTTOMPADDING", (0, 0), (-1, -1), 5),
    ]))
    story += [table, Spacer(1, 4 * mm)]

    # Totals
    tot_rows = [
        ["Subtotal", _money(invoice["subtotal"], cur)],
        ["Tax", _money(invoice["tax_total"], cur)],
    ]
    if Decimal(str(invoice["discount"])) > 0:
        tot_rows.append(["Discount", "- " + _money(invoice["discount"], cur)])
    tot_rows.append(["Total", _money(invoice["total"], cur)])
    totals = Table(tot_rows, colWidths=[40 * mm, 35 * mm], hAlign="RIGHT")
    totals.setStyle(TableStyle([
        ("ALIGN", (1, 0), (1, -1), "RIGHT"),
        ("FONTSIZE", (0, 0), (-1, -1), 10),
        ("FONTNAME", (0, -1), (-1, -1), "Helvetica-Bold"),
        ("LINEABOVE", (0, -1), (-1, -1), 0.75, colors.black),
        ("TOPPADDING", (0, 0), (-1, -1), 3),
    ]))
    story.append(totals)

    if invoice.get("payment_method"):
        story += [Spacer(1, 4 * mm), Paragraph(f"Payment method: {_esc(invoice['payment_method'])}", small)]
    if invoice.get("notes"):
        story += [Spacer(1, 2 * mm), Paragraph(f"Notes: {_esc(invoice['notes'])}", small)]

    story += [Spacer(1, 12 * mm), Paragraph("Thank you for your business!", ParagraphStyle(
        "ty", parent=normal, alignment=1, textColor=colors.HexColor("#374151")))]

    doc.build(story)
    return buf.getvalue()


def _esc(text) -> str:
    return (
        str(text).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
    )
