"""Authentication endpoints — register, login, current user."""

import logging
from datetime import datetime, timezone

from fastapi import APIRouter, HTTPException, Depends, status
from pymongo.errors import DuplicateKeyError

from app.config import settings
from app.db.repositories import profiles_repo
from app.schemas.auth import UserCreate, UserLogin, UserResponse, TokenResponse
from app.services.auth_service import (
    hash_password,
    verify_password,
    create_token,
    get_current_user,
)

logger = logging.getLogger("medverify.auth.routes")
router = APIRouter(prefix="/api/auth", tags=["Auth"])

DEMO_EMAILS = {"admin@medverify.demo", "user@medverify.demo"}


@router.post("/register", response_model=TokenResponse, status_code=status.HTTP_201_CREATED)
def register(body: UserCreate):
    """Create a new user account."""
    if profiles_repo.get_by_email(body.email):
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail="Email already registered.")

    now = datetime.now(timezone.utc)
    role = "user"
    try:
        user_doc = profiles_repo.create_user({
            "name": body.name,
            "email": body.email,
            "password_hash": hash_password(body.password),
            "role": role,
        })
    except DuplicateKeyError as exc:
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail="Email already registered.") from exc

    user_id = str(user_doc["id"])
    token = create_token(user_id, role)
    user_resp = UserResponse(id=user_id, name=body.name, email=body.email, role=role, created_at=now)
    return TokenResponse(access_token=token, user=user_resp)


@router.post("/login", response_model=TokenResponse)
def login(body: UserLogin):
    """Authenticate and receive a JWT."""
    email_norm = body.email.lower().strip()
    if email_norm in DEMO_EMAILS and not settings.is_demo_enabled():
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Demo authentication is disabled in production.",
        )

    user = profiles_repo.get_by_email(email_norm)
    if not user or not verify_password(body.password, user.get("password_hash") or ""):
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Invalid email or password.")

    if str(user.get("status", "active")).lower() == "disabled":
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Account is disabled. Contact an administrator.",
        )

    user_id = str(user.get("id") or user.get("_id") or "")
    if not user_id:
        logger.error("Authenticated user record missing id for email=%s", email_norm)
        raise HTTPException(status_code=status.HTTP_500_INTERNAL_SERVER_ERROR, detail="User record is incomplete.")

    role = str(user.get("role") or "user").lower()
    if role not in ("user", "admin"):
        role = "user"
    name = str(user.get("name") or user.get("full_name") or email_norm.split("@")[0])
    created_at = user.get("created_at") or datetime.now(timezone.utc)

    token = create_token(user_id, role)
    user_resp = UserResponse(
        id=user_id,
        name=name,
        email=user.get("email") or email_norm,
        role=role,
        created_at=created_at,
    )
    return TokenResponse(access_token=token, user=user_resp)


@router.get("/me", response_model=UserResponse)
def me(user: dict = Depends(get_current_user)):
    """Return the currently authenticated user."""
    user_id = str(user.get("id") or user.get("_id") or "")
    role = str(user.get("role") or "user").lower()
    name = str(user.get("name") or user.get("full_name") or user.get("email", "").split("@")[0])
    return UserResponse(
        id=user_id,
        name=name,
        email=user["email"],
        role=role,
        created_at=user.get("created_at") or datetime.now(timezone.utc),
    )
