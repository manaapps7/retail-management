import re

from app.config import get_settings


def normalize_phone(raw: str) -> str:
    """Normalise a phone number to E.164 (+<country><number>).

    - "+91 98765-43210"  -> "+919876543210"
    - "9876543210"       -> "+919876543210"  (DEFAULT_COUNTRY_CODE applied)
    - "09876543210"      -> "+919876543210"
    - "00919876543210"   -> "+919876543210"
    """
    s = raw.strip()
    has_plus = s.startswith("+")
    digits = re.sub(r"\D", "", s)
    if not digits:
        raise ValueError("Phone number is empty")

    cc = get_settings().default_country_code
    if has_plus:
        pass
    elif digits.startswith("00"):
        digits = digits[2:]
    elif len(digits) == 11 and digits.startswith("0"):
        digits = cc + digits[1:]
    elif len(digits) <= 10:
        digits = cc + digits

    if not 8 <= len(digits) <= 15:
        raise ValueError("Phone number must be 8-15 digits including country code")
    return "+" + digits


def sanitize_search(raw: str) -> str:
    """Strip characters that break PostgREST `.or_()` filter syntax."""
    return raw.replace(",", " ").replace("(", " ").replace(")", " ").strip()


def date_bounds_iso(date_from: str | None, date_to: str | None) -> tuple[str | None, str | None]:
    """Convert YYYY-MM-DD strings into inclusive UTC ISO bounds (+05:30 safe fallback)."""
    from datetime import date, datetime, time, timedelta, timezone

    tz = timezone(timedelta(hours=5, minutes=30))
    start_iso = None
    end_iso = None
    if date_from:
        try:
            d = date.fromisoformat(date_from.strip())
            start_iso = datetime.combine(d, time.min, tzinfo=tz).astimezone(timezone.utc).isoformat()
        except ValueError:
            pass
    if date_to:
        try:
            d = date.fromisoformat(date_to.strip())
            end_iso = datetime.combine(d + timedelta(days=1), time.min, tzinfo=tz).astimezone(timezone.utc).isoformat()
        except ValueError:
            pass
    return start_iso, end_iso


def friendly_db_error(exc: Exception) -> tuple[int, str]:
    """Map errors raised from our SQL functions / constraints to HTTP responses."""
    msg = str(exc)
    low = msg.lower()
    if "insufficient stock" in low:
        return 409, _clean(msg)
    if "not found" in low or "p0002" in low:
        return 404, _clean(msg)
    if "duplicate key" in low or "23505" in low:
        return 409, "A record with the same unique value already exists"
    if "foreign key" in low or "23503" in low:
        return 409, "This record is referenced by other records and cannot be deleted"
    if "p0001" in low or "cannot exceed" in low or "at least one item" in low:
        return 422, _clean(msg)
    return 500, "Database error"


def _clean(msg: str) -> str:
    # supabase/postgrest errors stringify as a dict-like; pull out the message part.
    m = re.search(r"'message':\s*'([^']+)'", msg) or re.search(r'"message":\s*"([^"]+)"', msg)
    return m.group(1) if m else msg
