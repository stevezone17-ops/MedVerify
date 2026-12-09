"""FastAPI application entry point."""

import logging
from logging.handlers import RotatingFileHandler
from pathlib import Path
import time
from contextlib import asynccontextmanager
from datetime import datetime, timezone

from fastapi import FastAPI, status, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse
from pymongo.errors import PyMongoError

from app.config import DEVELOPMENT_JWT_SECRET, settings
from app.database import ensure_indexes_with_retry, check_database_health, close_client
from app.routes import verification, history, medicines, auth, admin, user, reports, cabinet, notifications, ai, image_verification
from app.services.auth_service import ensure_demo_accounts

# ---------------------------------------------------------------------------
# Centralized File + Console Logging (<project_root>/logs/backend.log)
# ---------------------------------------------------------------------------

_PROJECT_ROOT = Path(__file__).resolve().parents[2]
_LOGS_DIR = _PROJECT_ROOT / "logs"
_LOGS_DIR.mkdir(parents=True, exist_ok=True)
_BACKEND_LOG_FILE = _LOGS_DIR / "backend.log"

_root_logger = logging.getLogger("medverify")
if not _root_logger.handlers:
    _root_logger.setLevel(logging.INFO)
    _formatter = logging.Formatter(
        "%(asctime)s [%(levelname)s] %(name)s: %(message)s",
        datefmt="%Y-%m-%d %H:%M:%S",
    )
    try:
        _file_handler = RotatingFileHandler(
            _BACKEND_LOG_FILE,
            maxBytes=2 * 1024 * 1024,
            backupCount=3,
            encoding="utf-8",
        )
        _file_handler.setFormatter(_formatter)
        _root_logger.addHandler(_file_handler)
    except Exception:
        pass
    _stream_handler = logging.StreamHandler()
    _stream_handler.setFormatter(_formatter)
    _root_logger.addHandler(_stream_handler)

logger = logging.getLogger("medverify")
_app_start_time = time.time()
_service_init_state = {
    "api": "initializing",
    "database": "initializing",
    "auth": "ready",
    "verification_engine": "ready",
    "startup_attempts": 0,
}


@asynccontextmanager
async def lifespan(app: FastAPI):
    """Run startup tasks before the app begins serving requests."""
    if settings.app_env.strip().lower() == "production" and (
        not settings.jwt_secret.strip() or settings.jwt_secret == DEVELOPMENT_JWT_SECRET
    ):
        raise RuntimeError("Set a private JWT_SECRET before starting MedVerify in production.")

    logger.info("Initializing MedVerify backend service (version=1.0.0)...")
    _service_init_state["api"] = "ready"
    db_ok, attempts = ensure_indexes_with_retry(max_retries=3, base_delay=0.5)
    _service_init_state["startup_attempts"] = attempts
    if db_ok:
        _service_init_state["database"] = "connected"
        logger.info("Database indexes successfully verified (attempts=%d).", attempts)
        if settings.is_demo_enabled():
            demo_res = ensure_demo_accounts()
            logger.info("Demo account check: created=%d, existing=%d", demo_res["created"], demo_res["existing"])
    else:
        _service_init_state["database"] = "degraded"
        logger.warning(
            "MongoDB unavailable after %d startup attempts. MedVerify starting in degraded mode; will reconnect automatically.",
            attempts,
        )
    yield
    logger.info("Shutting down MedVerify backend service...")
    close_client()


app = FastAPI(
    title="MedVerify — Counterfeit Medicine Detection API",
    description="QR/barcode-based medicine verification with explainable confidence scoring.",
    version="1.0.0",
    lifespan=lifespan,
)

# ---------------------------------------------------------------------------
# CORS
# ---------------------------------------------------------------------------

_raw_origins = [o.strip() for o in settings.cors_origins.split(",") if o.strip()]
if settings.frontend_url and settings.frontend_url not in _raw_origins:
    _raw_origins.append(settings.frontend_url.strip())

app.add_middleware(
    CORSMiddleware,
    allow_origins=_raw_origins,
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)


@app.middleware("http")
async def add_security_headers(request, call_next):
    """Add defensive security headers to all HTTP responses."""
    response = await call_next(request)
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["X-Frame-Options"] = "DENY"
    response.headers["X-XSS-Protection"] = "1; mode=block"
    response.headers["Referrer-Policy"] = "strict-origin-when-cross-origin"
    return response


@app.exception_handler(PyMongoError)
async def pymongo_exception_handler(request: Request, exc: PyMongoError):
    """Gracefully handle transient MongoDB connection drops with 503 instead of 500."""
    logger.error("Database connection exception during request to %s: %s", request.url.path, exc)
    return JSONResponse(
        status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
        content={
            "status": "error",
            "error": "database_unavailable",
            "detail": "MedVerify database service is temporarily unavailable. Please retry in a moment.",
        },
    )


@app.exception_handler(Exception)
async def unhandled_exception_handler(request: Request, exc: Exception):
    """Log unexpected errors securely without exposing internal tracebacks or secrets."""
    logger.exception("Unhandled server exception on %s %s", request.method, request.url.path)
    return JSONResponse(
        status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
        content={
            "status": "error",
            "error": "internal_server_error",
            "detail": "An unexpected internal server error occurred. Please try again or check backend logs.",
        },
    )

# ---------------------------------------------------------------------------
# Routers
# ---------------------------------------------------------------------------

app.include_router(verification.router)
app.include_router(history.router)
app.include_router(medicines.router)
app.include_router(auth.router)
app.include_router(admin.router)
app.include_router(user.router)
app.include_router(reports.router)
app.include_router(cabinet.router)
app.include_router(notifications.router)
app.include_router(ai.router)
app.include_router(ai.admin_ai_router)
app.include_router(image_verification.router)


# ---------------------------------------------------------------------------
# Health & Readiness checks
# ---------------------------------------------------------------------------

@app.get("/health", tags=["Health"])
@app.get("/api/health", tags=["Health"])
def health():
    """General health status."""
    db_ok, _, latency_ms = check_database_health()
    return {
        "status": "ok" if db_ok else "degraded",
        "service": "medverify-api",
        "version": "1.0.0",
        "database": "connected" if db_ok else "disconnected",
        "latency_ms": latency_ms,
        "services": {
            "api": "ready",
            "database": "connected" if db_ok else "disconnected",
            "auth": _service_init_state["auth"],
            "verification_engine": _service_init_state["verification_engine"],
        },
        "database_detail": None if db_ok else "Database connection unavailable.",
    }


@app.get("/health/live", tags=["Health"])
@app.get("/api/health/live", tags=["Health"])
def health_live():
    """Liveness probe: verifies process is alive and receiving HTTP traffic."""
    uptime = round(time.time() - _app_start_time, 2)
    return {
        "status": "alive",
        "service": "medverify-api",
        "version": "1.0.0",
        "timestamp": datetime.now(timezone.utc).isoformat(),
        "uptime_seconds": uptime,
    }


@app.get("/health/ready", tags=["Health"])
@app.get("/api/health/ready", tags=["Health"])
def health_ready():
    """Readiness probe: verifies database connectivity and readiness to serve traffic."""
    db_ok, db_detail, latency_ms = check_database_health()
    uptime = round(time.time() - _app_start_time, 2)
    _service_init_state["database"] = "connected" if db_ok else "disconnected"
    payload = {
        "status": "ready" if db_ok else "unready",
        "service": "medverify-api",
        "version": "1.0.0",
        "database": {
            "status": "connected" if db_ok else "disconnected",
            "name": db_detail if db_ok else settings.database_name,
            "error": None if db_ok else "Database connection unavailable.",
            "latency_ms": latency_ms,
        },
        "services": {
            "api": _service_init_state["api"],
            "database": "connected" if db_ok else "disconnected",
            "auth": _service_init_state["auth"],
            "verification_engine": _service_init_state["verification_engine"],
        },
        "timestamp": datetime.now(timezone.utc).isoformat(),
        "uptime_seconds": uptime,
    }
    if not db_ok:
        return JSONResponse(status_code=status.HTTP_503_SERVICE_UNAVAILABLE, content=payload)
    return payload

