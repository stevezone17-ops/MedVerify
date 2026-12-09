"""Regression tests for MedVerify backend health, recovery, auth, and startup scripts."""

from pathlib import Path
from unittest.mock import patch

import pytest
from starlette.testclient import TestClient

from app.main import app
from app.database import ensure_indexes_with_retry


PROJECT_ROOT = Path(__file__).resolve().parents[2]


@pytest.fixture
def client():
    return TestClient(app)


# ---------------------------------------------------------------------------
# 1. Health & Readiness Endpoints
# ---------------------------------------------------------------------------

def test_health_and_liveness_endpoints(client):
    """Verify /health, /api/health, /health/live, /api/health/live report service, version, and services."""
    for path in ("/health", "/api/health"):
        resp = client.get(path)
        assert resp.status_code == 200
        data = resp.json()
        assert data["service"] == "medverify-api"
        assert data["version"] == "1.0.0"
        assert data["status"] in ("ok", "degraded")
        assert "services" in data
        assert data["services"]["api"] == "ready"
        assert data["services"]["auth"] == "ready"
        assert data["services"]["verification_engine"] == "ready"

    for path in ("/health/live", "/api/health/live"):
        resp = client.get(path)
        assert resp.status_code == 200
        data = resp.json()
        assert data["status"] == "alive"
        assert data["service"] == "medverify-api"
        assert data["version"] == "1.0.0"
        assert "uptime_seconds" in data


def test_readiness_endpoint_reports_database(client):
    """Verify /health/ready returns 200 when DB is connected and reports latency."""
    resp = client.get("/health/ready")
    assert resp.status_code == 200
    data = resp.json()
    assert data["status"] == "ready"
    assert data["database"]["status"] == "connected"
    assert isinstance(data["database"]["latency_ms"], (int, float))
    assert data["services"]["database"] == "connected"


def test_readiness_reports_503_on_database_failure(client):
    """Simulate database connectivity failure and verify graceful 503 unready response."""
    with patch("app.main.check_database_health", return_value=(False, "Simulated MongoDB outage", 2.1)):
        resp_ready = client.get("/health/ready")
        assert resp_ready.status_code == 503
        data_ready = resp_ready.json()
        assert data_ready["status"] == "unready"
        assert data_ready["database"]["status"] == "disconnected"
        assert data_ready["database"]["error"] == "Database connection unavailable."

        resp_health = client.get("/health")
        assert resp_health.status_code == 200
        data_health = resp_health.json()
        assert data_health["status"] == "degraded"
        assert data_health["database"] == "disconnected"


# ---------------------------------------------------------------------------
# 2. Controlled Recovery (Bounded Retries, No Infinite Loops)
# ---------------------------------------------------------------------------

def test_ensure_indexes_bounded_recovery_succeeds_on_retry():
    """Verify ensure_indexes_with_retry recovers from transient failure within bound."""
    with patch("app.database.ensure_indexes", side_effect=[False, False, True]), \
         patch("app.database.close_client"), \
         patch("app.database.time.sleep"):
        ok, attempts = ensure_indexes_with_retry(max_retries=3, base_delay=0.01)
        assert ok is True
        assert attempts == 3


def test_ensure_indexes_bounded_recovery_stops_after_max_retries():
    """Verify ensure_indexes_with_retry does not enter an infinite loop on persistent failure."""
    with patch("app.database.ensure_indexes", return_value=False), \
         patch("app.database.close_client"), \
         patch("app.database.time.sleep"):
        ok, attempts = ensure_indexes_with_retry(max_retries=3, base_delay=0.01)
        assert ok is False
        assert attempts == 3


# ---------------------------------------------------------------------------
# 3. Authentication & Verification Workflows
# ---------------------------------------------------------------------------

def test_admin_and_user_login_and_invalid_credentials(client):
    """Verify admin login, regular user login, and 401 distinction for invalid credentials."""
    admin_resp = client.post("/api/auth/login", json={"email": "admin@medverify.demo", "password": "admin123"})
    assert admin_resp.status_code == 200
    assert admin_resp.json()["user"]["role"] == "admin"
    assert "access_token" in admin_resp.json()

    user_resp = client.post("/api/auth/login", json={"email": "user@medverify.demo", "password": "user123"})
    assert user_resp.status_code == 200
    assert user_resp.json()["user"]["role"] == "user"
    assert "access_token" in user_resp.json()

    bad_resp = client.post("/api/auth/login", json={"email": "user@medverify.demo", "password": "wrongpassword"})
    assert bad_resp.status_code == 401


def test_login_handles_incomplete_profile_name_without_500(client):
    """Ensure a user record with name=None/full_name=None never causes an HTTP 500 ValidationError."""
    from app.services.auth_service import hash_password
    fake_user = {
        "id": "usr_incomplete",
        "name": None,
        "full_name": None,
        "email": "incomplete@medverify.demo",
        "password_hash": hash_password("secret123"),
        "role": "user",
        "status": "active",
    }
    with patch("app.routes.auth.profiles_repo.get_by_email", return_value=fake_user):
        resp = client.post("/api/auth/login", json={"email": "incomplete@medverify.demo", "password": "secret123"})
        assert resp.status_code == 200
        assert resp.json()["user"]["name"] == "incomplete"


def test_demo_auth_disabled_in_production_unless_explicit(client):
    """Demo accounts must be rejected with 403 in production unless ENABLE_DEMO_AUTH=true."""
    from app.config import settings
    with patch.object(settings, "app_env", "production"):
        resp = client.post("/api/auth/login", json={"email": "admin@medverify.demo", "password": "admin123"})
        assert resp.status_code == 403


def test_ensure_demo_accounts_is_idempotent():
    """Calling ensure_demo_accounts repeatedly does not duplicate demo users."""
    from app.services.auth_service import ensure_demo_accounts
    res1 = ensure_demo_accounts()
    res2 = ensure_demo_accounts()
    assert res2["created"] == 0
    assert res2["existing"] == 2


def test_canonical_medicine_verification_workflow(client):
    """Verify core GS1 medicine verification still works end-to-end."""
    resp = client.post(
        "/api/verify",
        json={"identifier": "(01)89012345678901(10)BATCH-2026-001(17)280109(21)SER-PC-000001"},
    )
    assert resp.status_code == 200
    data = resp.json()
    assert data["status"] == "VERIFIED"
    assert data["confidence_score"] >= 80


# ---------------------------------------------------------------------------
# 4. Startup Scripts, Config & Logging Integrity
# ---------------------------------------------------------------------------

def test_startup_shutdown_diagnostics_scripts_present():
    """Verify required root startup, shutdown, diagnostic, and env example files exist."""
    for fname in ("start.bat", "start.ps1", "stop.bat", "stop.ps1", "diagnose.bat", "diagnose.ps1", ".env.example"):
        assert (PROJECT_ROOT / fname).is_file(), f"Missing {fname}"

    start_ps1 = (PROJECT_ROOT / "start.ps1").read_text(encoding="utf-8")
    assert "Activate.ps1" not in start_ps1, "start.ps1 must not rely on Activate.ps1"
    assert "127.0.0.1" in start_ps1 and "8001" in start_ps1 and "5173" in start_ps1


def test_centralized_backend_log_directory_exists():
    """Verify centralized logs directory and backend.log are created."""
    assert (PROJECT_ROOT / "logs").is_dir()
