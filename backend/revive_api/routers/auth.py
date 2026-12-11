"""/v1/auth: SMS login, email registration and verification, password login and reset, refresh,
logout (prd.md §7.2 账号)."""

from fastapi import APIRouter, Response
from pydantic import BaseModel, EmailStr, Field
from sqlalchemy import select

from ..accounts import (
    EMAIL_VERIFY,
    PASSWORD_RESET,
    SMS_LOGIN,
    CodeSent,
    TokenOut,
    consume_code,
    issue_code,
    lock_target,
    new_user,
    normalize_email,
    normalize_phone,
    revoke_all,
    revoke_family,
    rotate,
    sign_in,
)
from ..errors import AppError
from ..models import RefreshToken, User
from ..runtime import DB, Run
from ..security import hash_password, sha256_hex, verify_password

router = APIRouter(prefix="/auth", tags=["auth"])

Password = Field(min_length=8, max_length=128)
Code = Field(min_length=4, max_length=8)


class PhoneIn(BaseModel):
    phone: str = Field(max_length=32)


class SmsLoginIn(PhoneIn):
    code: str = Code


class EmailIn(BaseModel):
    email: EmailStr


class RegisterIn(EmailIn):
    password: str = Password


class VerifyIn(EmailIn):
    code: str = Code
    # The password this phone registered with: whoever knows the address can register it again
    # before it is verified, so the code alone must not switch on a password set by someone else.
    password: str = Field(min_length=1, max_length=128)


class LoginIn(EmailIn):
    password: str = Field(min_length=1, max_length=128)


class ResetIn(EmailIn):
    code: str = Code
    new_password: str = Password


class RefreshIn(BaseModel):
    refresh_token: str = Field(min_length=1, max_length=200)


@router.post("/sms/send", status_code=202)
async def sms_send(body: PhoneIn, db: DB, run: Run) -> CodeSent:
    return await issue_code(db, run, normalize_phone(body.phone), SMS_LOGIN, deliver=True)


@router.post("/sms/login")
async def sms_login(body: SmsLoginIn, db: DB, run: Run) -> TokenOut:
    """Signs in, creating the account on first use: a phone number needs no separate sign-up."""
    phone = await lock_target(db, normalize_phone(body.phone))
    await consume_code(db, run, phone, SMS_LOGIN, body.code)
    user = await db.scalar(select(User).where(User.phone == phone))
    if user is None:
        user = new_user(run, phone=phone)
        db.add(user)
        await db.flush()
    return (await sign_in(db, run, user))[0]


@router.post("/email/register", status_code=202)
async def email_register(body: RegisterIn, db: DB, run: Run) -> CodeSent:
    """Creates an unverified account (or updates the password of one never verified) and emails a
    code. A verified address is taken."""
    email = await lock_target(db, normalize_email(body.email))
    user = await db.scalar(select(User).where(User.email == email))
    if user is not None and user.email_verified_at is not None:
        raise AppError(409, "email_taken", "这个邮箱已经注册过了，请直接登录")
    if user is None:
        db.add(new_user(run, email=email, password_hash=hash_password(body.password)))
    else:
        user.password_hash = hash_password(body.password)
    await db.flush()
    return await issue_code(db, run, email, EMAIL_VERIFY, deliver=True)


@router.post("/email/resend", status_code=202)
async def email_resend(body: EmailIn, db: DB, run: Run) -> CodeSent:
    """A new verification code for an account still waiting to be verified. Leaves the stored
    password alone, so it never undoes a later registration from another phone. Same reply and
    throttle for unknown and already verified addresses; a code is only sent to a pending one."""
    email = await lock_target(db, normalize_email(body.email))
    user = await db.scalar(select(User).where(User.email == email, User.email_verified_at.is_(None)))
    return await issue_code(db, run, email, EMAIL_VERIFY, deliver=user is not None, quiet=True)


@router.post("/email/verify")
async def email_verify(body: VerifyIn, db: DB, run: Run) -> TokenOut:
    email = await lock_target(db, normalize_email(body.email))
    await consume_code(db, run, email, EMAIL_VERIFY, body.code)
    user = await db.scalar(select(User).where(User.email == email))
    if user is None:
        raise AppError(400, "code_invalid", "验证码不对或已失效，请重新获取")
    if not verify_password(user.password_hash, body.password):
        # Rolled back, so the code stays unused; registering again sets this phone's password.
        raise AppError(
            409, "password_changed", "这个邮箱在别处重新注册过，密码已经变了。请返回，用你的密码重新注册一次"
        )
    user.email_verified_at = user.email_verified_at or run.clock.now()
    return (await sign_in(db, run, user))[0]


@router.post("/password/login")
async def password_login(body: LoginIn, db: DB, run: Run) -> TokenOut:
    """Unknown email and wrong password get the same answer, after the same amount of hashing."""
    user = await db.scalar(select(User).where(User.email == normalize_email(body.email)))
    if not verify_password(user.password_hash if user else None, body.password):
        raise AppError(401, "invalid_credentials", "邮箱或密码不对")
    assert user is not None
    if user.email_verified_at is None:
        raise AppError(403, "email_not_verified", "邮箱还没有验证，请先完成验证")
    return (await sign_in(db, run, user))[0]


@router.post("/password/reset/send", status_code=202)
async def password_reset_send(body: EmailIn, db: DB, run: Run) -> CodeSent:
    """Same reply whether or not the address has an account; a code is only sent if it has."""
    email = await lock_target(db, normalize_email(body.email))
    user = await db.scalar(select(User).where(User.email == email, User.email_verified_at.is_not(None)))
    return await issue_code(db, run, email, PASSWORD_RESET, deliver=user is not None, quiet=True)


@router.post("/password/reset", status_code=204)
async def password_reset(body: ResetIn, db: DB, run: Run) -> Response:
    """Sets a new password and signs every device out."""
    email = await lock_target(db, normalize_email(body.email))
    await consume_code(db, run, email, PASSWORD_RESET, body.code)
    user = await db.scalar(select(User).where(User.email == email))
    if user is None:
        raise AppError(400, "code_invalid", "验证码不对或已失效，请重新获取")
    user.password_hash = hash_password(body.new_password)
    await revoke_all(db, user.id, run.clock.now())
    return Response(status_code=204)


@router.post("/refresh")
async def refresh(body: RefreshIn, db: DB, run: Run) -> TokenOut:
    """Send an Idempotency-Key: a retried refresh then gets the same tokens back instead of
    presenting the spent token again, which would sign the user out everywhere."""
    return await rotate(db, run, body.refresh_token)


@router.post("/logout", status_code=204)
async def logout(body: RefreshIn, db: DB, run: Run) -> Response:
    """Ends the sign-in the token belongs to: every token of its family, also when this one was
    already replaced (#150: the phone signs out with R1 while the answer that rotated it to R2
    was lost). Locking the token's row waits for a refresh of it that is under way, so the
    token that refresh hands out is revoked too."""
    token = await db.scalar(
        select(RefreshToken).where(RefreshToken.token_hash == sha256_hex(body.refresh_token)).with_for_update()
    )
    if token is not None:
        await revoke_family(db, token.family_id, run.clock.now())
    return Response(status_code=204)
