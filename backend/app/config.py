"""Application configuration loaded from environment variables."""

from pydantic_settings import BaseSettings

DEVELOPMENT_JWT_SECRET = "dev_secret_replace_in_production"


class Settings(BaseSettings):
    """Central configuration. Values come from .env or the process environment."""

    # Provider toggle: 'supabase' (default) or 'mongodb'
    database_backend: str = "supabase"

    # Supabase Credentials
    supabase_url: str = ""
    supabase_anon_key: str = ""
    supabase_service_role_key: str = ""
    supabase_jwt_secret: str = ""

    # Legacy MongoDB Configuration
    mongodb_uri: str = "mongodb://localhost:27017"
    database_name: str = "medicine_verification"

    # Environment & Demo Mode Controls
    app_env: str = "development"
    enable_demo_auth: bool = True

    # Server Endpoint Configuration
    backend_host: str = "127.0.0.1"
    backend_port: int = 8001

    def is_demo_enabled(self) -> bool:
        """Demo authentication is enabled in non-production, or in production only if explicitly enabled."""
        if self.app_env.lower() == "production":
            return bool(self.enable_demo_auth and self._explicit_demo_in_prod())
        return bool(self.enable_demo_auth)

    def _explicit_demo_in_prod(self) -> bool:
        import os
        return os.environ.get("ENABLE_DEMO_AUTH", "").strip().lower() == "true"

    # Security & CORS
    jwt_secret: str = DEVELOPMENT_JWT_SECRET
    jwt_algorithm: str = "HS256"
    jwt_expiry_minutes: int = 60
    frontend_url: str = "http://127.0.0.1:5173"
    cors_origins: str = "http://127.0.0.1:5173,http://localhost:5173,http://localhost:3000,http://127.0.0.1:3000"

    # Google Gemini API Configuration (Official google-genai SDK)
    gemini_api_key: str = ""
    gemini_model: str = "gemini-3.5-flash"
    gemini_max_output_tokens: int = 2500
    gemini_timeout_seconds: float = 35.0
    gemini_connect_timeout_seconds: float = 10.0
    gemini_overall_timeout_seconds: float = 45.0
    gemini_rate_limit_per_minute: int = 40
    gemini_admin_rate_limit_per_minute: int = 60

    # OpenAI LLM Configuration (Legacy / Fallback)
    openai_api_key: str = ""
    openai_model: str = "gpt-5.6-luna"
    openai_max_output_tokens: int = 1500
    openai_timeout_seconds: float = 30.0
    openai_rate_limit_per_minute: int = 10
    openai_admin_rate_limit_per_minute: int = 30

    class Config:
        env_file = (".env", "backend/.env")
        env_file_encoding = "utf-8"
        extra = "ignore"


settings = Settings()
