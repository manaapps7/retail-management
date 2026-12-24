"""Password auth with Supabase's DEFAULT confirmation email (a link, no OTP code).

Flow: sign up with email + password -> click the link in the email (verifies the email)
-> log in with email + password from then on.
"""
import logging

from fastapi import APIRouter, Depends, HTTPException, status

from app.auth import CurrentUser, get_current_user
from app.config import get_settings
from app.db import get_admin_client, get_auth_client
from app.schemas import (
    AuthSession, ChangePasswordRequest, EmailRequest, LoginRequest, Message,
    RefreshRequest, SignUpRequest,
)

logger = logging.getLogger(__name__)
router = APIRouter(prefix="/auth", tags=["Auth"])


def _has_business(user_id: str) -> bool:
    res = (
        get_admin_client().table("businesses").select("user_id").eq("user_id", user_id).limit(1).execute()
    )
    return bool(res.data)


def _session_out(session, user) -> AuthSession:
    return AuthSession(
        access_token=session.access_token,
        refresh_token=session.refresh_token,
        expires_in=session.expires_in,
        user_id=user.id,
        email=user.email,
        has_business=_has_business(user.id),
    )


@router.post("/signup", response_model=Message, status_code=status.HTTP_201_CREATED,
             summary="Create account with email + password; Supabase emails a confirmation link")
def signup(body: SignUpRequest):
    """Requires 'Confirm email' ON in Supabase. The user must click the link in the email
    before they can log in."""
    try:
        res = get_auth_client().auth.sign_up({"email": body.email, "password": body.password})
    except Exception as e:
        err = str(e).lower()
        if "already registered" in err or "already exists" in err or "user_already_exists" in err:
            raise HTTPException(
                status.HTTP_409_CONFLICT,
                "An account with this email already exists. Please log in.",
            )
        raise HTTPException(status.HTTP_400_BAD_REQUEST, f"Could not sign up: {e}")
    if res and res.user and len(res.user.identities or []) == 0:
        raise HTTPException(
            status.HTTP_409_CONFLICT,
            "An account with this email already exists. Please log in.",
        )
    return Message(message="Account created. Click the confirmation link sent to your email, then log in.")


@router.post("/forgot-password", response_model=Message, summary="Send a password reset email")
def forgot_password(body: EmailRequest):
    redirect_to = f"{get_settings().frontend_url.rstrip('/')}/reset-password"
    try:
        get_auth_client().auth.reset_password_for_email(
            body.email,
            options={"redirect_to": redirect_to},
        )
    except Exception as e:
        logger.warning("Password reset request failed: %s", e)
    return Message(message="If an account exists, a reset link has been sent.")


@router.post("/resend-confirmation", response_model=Message, summary="Resend the confirmation email")
def resend_confirmation(body: EmailRequest):
    try:
        get_auth_client().auth.resend({"type": "signup", "email": body.email})
    except Exception as e:
        raise HTTPException(status.HTTP_400_BAD_REQUEST, f"Could not resend: {e}")
    return Message(message="If the account exists and is unconfirmed, a new email was sent.")


@router.post("/login", response_model=AuthSession, summary="Login with email + password")
def login(body: LoginRequest):
    try:
        res = get_auth_client().auth.sign_in_with_password({"email": body.email, "password": body.password})
    except Exception as e:
        if "not confirmed" in str(e).lower():
            raise HTTPException(status.HTTP_403_FORBIDDEN, "Email not confirmed. Click the link in the confirmation email.")
        raise HTTPException(status.HTTP_401_UNAUTHORIZED, "Invalid email or password")
    if not res or not res.session or not res.user:
        raise HTTPException(status.HTTP_401_UNAUTHORIZED, "Invalid email or password")
    return _session_out(res.session, res.user)


@router.post("/refresh", response_model=AuthSession, summary="Exchange a refresh token for new tokens")
def refresh(body: RefreshRequest):
    try:
        res = get_auth_client().auth.refresh_session(body.refresh_token)
    except Exception:
        raise HTTPException(status.HTTP_401_UNAUTHORIZED, "Invalid refresh token")
    if not res or not res.session or not res.user:
        raise HTTPException(status.HTTP_401_UNAUTHORIZED, "Invalid refresh token")
    return _session_out(res.session, res.user)


@router.post("/change-password", response_model=Message, summary="Change password while logged in")
def change_password(body: ChangePasswordRequest, user: CurrentUser = Depends(get_current_user)):
    try:
        get_admin_client().auth.admin.update_user_by_id(user.id, {"password": body.new_password})
    except Exception:
        raise HTTPException(status.HTTP_400_BAD_REQUEST, "Password not accepted")
    return Message(message="Password changed")
