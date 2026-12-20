from functools import lru_cache

from supabase import Client, create_client

from app.config import get_settings


@lru_cache
def get_admin_client() -> Client:
    """Service-role client: DB + storage. Every query MUST be filtered by user_id."""
    s = get_settings()
    return create_client(s.supabase_url, s.supabase_service_role_key)


def get_auth_client() -> Client:
    """Anon client, used only for the email OTP flow.

    A fresh client per call so that verify_otp session state is never shared
    between requests.
    """
    s = get_settings()
    return create_client(s.supabase_url, s.supabase_anon_key)
