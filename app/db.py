from functools import lru_cache

from supabase import Client, ClientOptions, create_client

from app.config import get_settings


@lru_cache
def get_admin_client() -> Client:
    """Service-role client: DB operations. Every query MUST be filtered by user_id."""
    s = get_settings()
    return create_client(s.supabase_url, s.supabase_service_role_key)


def get_auth_client() -> Client:
    """Anon client for user auth flows.

    A fresh client per call so session state is never shared between requests.
    Uses implicit flow so server-issued email links (e.g. password reset)
    return #access_token=... instead of a PKCE ?code=... with a lost verifier.
    """
    s = get_settings()
    return create_client(
        s.supabase_url,
        s.supabase_anon_key,
        options=ClientOptions(flow_type="implicit"),
    )
