"""
SENTINEL configuration — loaded from environment / .env file.

All settings use the SENTINEL_ prefix. Example:
    SENTINEL_DATABASE_URL=postgres://sentinel_api:...@localhost:5432/sentinel
"""

from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(
        env_prefix="SENTINEL_",
        env_file=".env",
        env_file_encoding="utf-8",
        extra="ignore",          # .env has migration vars (pg_superuser etc.) — ignore them
    )

    # Primary pool — sentinel_api role, through PgBouncer (or direct in dev)
    database_url: str = "postgres://sentinel_api:sentinel_dev_api@localhost:5432/sentinel"

    # Listener connection — sentinel_worker role, direct to PostgreSQL
    # BYPASSRLS so it can drain breach_events across all tenants
    database_url_listener: str = "postgres://sentinel_worker:sentinel_dev_worker@localhost:5432/sentinel"

    # JWT
    jwt_secret: str = "change_me_jwt_secret_at_least_32_chars"
    jwt_algorithm: str = "HS256"
    jwt_expire_minutes: int = 60


settings = Settings()
