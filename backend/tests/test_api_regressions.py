from unittest.mock import Mock
from uuid import UUID, uuid4

import pytest
from fastapi.testclient import TestClient
from pymongo.errors import DuplicateKeyError

from app.db.repositories import cabinet, reports
from app.config import DEVELOPMENT_JWT_SECRET, settings
from app.main import app
from app.services import auth_service


def test_public_registration_always_creates_regular_user(monkeypatch):
    repo = Mock()
    user_id = str(uuid4())
    repo.get_by_email.return_value = None
    repo.create_user.return_value = {"id": user_id}
    monkeypatch.setattr("app.routes.auth.profiles_repo", repo)
    response = TestClient(app).post(
        "/api/auth/register",
        json={"name": "New Account", "email": "new@example.com", "password": "test-password", "role": "admin"},
    )
    assert response.status_code == 201
    assert repo.create_user.call_args.args[0]["role"] == "user"
    assert response.json()["user"]["role"] == "user"


def test_duplicate_registration_race_returns_conflict(monkeypatch):
    repo = Mock()
    repo.get_by_email.return_value = None
    repo.create_user.side_effect = DuplicateKeyError("duplicate")
    monkeypatch.setattr("app.routes.auth.profiles_repo", repo)
    response = TestClient(app).post(
        "/api/auth/register",
        json={"name": "New Account", "email": "new@example.com", "password": "test-password"},
    )
    assert response.status_code == 409


def test_optional_auth_preserves_rejected_credentials(monkeypatch):
    def reject_token(token):
        raise auth_service.HTTPException(status_code=401, detail="Invalid token")

    monkeypatch.setattr(auth_service, "decode_token", reject_token)
    response = TestClient(app).post(
        "/api/verify",
        headers={"Authorization": "Bearer rejected"},
        json={"identifier": "89012345678901"},
    )
    assert response.status_code == 401


def test_production_startup_requires_private_signing_secret(monkeypatch):
    monkeypatch.setattr(settings, "app_env", "production")
    monkeypatch.setattr(settings, "jwt_secret", DEVELOPMENT_JWT_SECRET)
    with pytest.raises(RuntimeError, match="JWT_SECRET"), TestClient(app):
        pass


@pytest.mark.parametrize(
    "path",
    ["/api/ai/explain-verification", "/api/ai/chat", "/api/ai/chat/stream"],
)
def test_ai_cannot_read_another_users_verification(monkeypatch, path):
    monkeypatch.setattr(
        auth_service.profiles_repo, "get_by_id", lambda user_id: {"id": user_id, "role": "user"}
    )
    monkeypatch.setattr(
        "app.routes.ai.verifications_repo.get_by_id",
        lambda verification_id: {"user_id": "another-user"},
    )
    response = TestClient(app).post(
        path,
        headers={"Authorization": f"Bearer {auth_service.create_token('caller', 'user')}"},
        json={"verification_id": "private-scan", "question": "Explain the scan.", "user_role": "admin"},
    )
    assert response.status_code == 403


def test_cabinet_patch_returns_persisted_entry_after_restart(monkeypatch):
    collection = Mock()
    collection.find_one_and_update.return_value = {"_id": "previous-entry", "nickname": "Updated"}
    monkeypatch.setattr(cabinet, "cabinet_col", lambda: collection)
    monkeypatch.setattr(cabinet, "get_supabase_client", lambda: None)
    monkeypatch.setattr(cabinet, "_cabinet_store", [])

    entry = cabinet.CabinetRepository().update("previous-entry", "owner", {"nickname": "Updated"})

    assert entry == {"id": "previous-entry", "nickname": "Updated"}
    assert collection.find_one_and_update.call_args.args[0]["user_id"] == "owner"


def test_supabase_report_uses_uuid_and_preserves_owner(monkeypatch):
    client = Mock()
    insert = client.table.return_value.insert
    insert.return_value.execute.side_effect = lambda: Mock(data=[insert.call_args.args[0]])
    monkeypatch.setattr(reports, "get_supabase_client", lambda: client)
    monkeypatch.setattr(reports, "_reports_store", [])

    owner = str(uuid4())
    report = reports.ReportsRepository().create({"user_id": owner, "description": "Packaging concern"})

    assert str(UUID(report["id"])) == report["id"]
    assert insert.call_args.args[0]["user_id"] == owner
    assert reports._reports_store == []
