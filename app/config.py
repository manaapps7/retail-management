from functools import lru_cache

from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_file=".env", extra="ignore")

    supabase_url: str
    supabase_anon_key: str
    supabase_service_role_key: str
    supabase_receipts_bucket: str = "receipts"

    whatsapp_enabled: bool = False
    whatsapp_token: str = ""
    whatsapp_phone_number_id: str = ""
    whatsapp_api_version: str = "v21.0"
    whatsapp_template_name: str = ""
    whatsapp_template_lang: str = "en"

    default_country_code: str = "91"
    signed_url_ttl_seconds: int = 60 * 60 * 24 * 7
    cors_origins: str = "*"


@lru_cache
def get_settings() -> Settings:
    return Settings()
