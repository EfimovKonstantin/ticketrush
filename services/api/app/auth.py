"""Регистрация, вход, выход."""
import asyncio

from fastapi import APIRouter, Depends, HTTPException, Request, Response

from . import db, passwords
from .schemas import Credentials
from .security import (
    CurrentUser, admin_ip_allowed, audit, clear_session_cookie, client_ip, create_session, current_user,
    hash_password, login_blocked, login_failed, login_succeeded, optional_user, rate_limit,
    set_session_cookie, verify_password,
)
from . import cache

router = APIRouter(prefix="/api/auth", tags=["auth"])


def _public(user) -> dict:
    return {"id": user["id"], "email": user["email"], "role": user["role"], "permissions": user.get("permissions", [])}


@router.post("/register", status_code=201)
async def register(body: Credentials, request: Request, response: Response):
    ip = client_ip(request)
    await rate_limit(f"rl:register:{ip}", limit=5, window_sec=600, fail_open=False)   # не больше 5 регистраций с IP за 10 минут
    email = body.email.lower()
    # Политика паролей (длина, словари частых паролей, раскладка, последовательности, email в пароле).
    # Проверка ~10 мс CPU — в отдельном потоке, чтобы не задерживать остальные запросы.
    try:
        await asyncio.to_thread(passwords.check, body.password, email)
    except passwords.WeakPassword as e:
        raise HTTPException(status_code=422, detail=str(e)) from None
    password_hash = await hash_password(body.password)
    user = await db.run(lambda c: c.fetchrow(
        "INSERT INTO users (email, password_hash) VALUES ($1, $2) "
        "ON CONFLICT DO NOTHING RETURNING id, email, role",
        email, password_hash,
    ))
    if user is None:
        raise HTTPException(status_code=409, detail="Пользователь с таким email уже существует")
    set_session_cookie(response, await create_session(user))
    await audit(user["id"], "register", ip)
    return _public(user)


@router.post("/login")
async def login(body: Credentials, request: Request, response: Response):
    ip = client_ip(request)
    email = body.email.lower()
    # Защита от перебора паролей: общий лимит запросов с IP + учёт неудачных попыток (security.py)
    await rate_limit(f"rl:login:ip:{ip}", limit=20, window_sec=60, fail_open=False)
    if await login_blocked(email, ip):
        raise HTTPException(status_code=429, detail="Слишком много неудачных попыток входа, попробуйте позже",
                            headers={"Retry-After": "900"})

    user = await db.run(lambda c: c.fetchrow(
        "SELECT id, email, role, password_hash, permissions, session_version FROM users JOIN roles ON role=name WHERE email = $1 AND NOT blocked", email,
    ))
    # Администратор входит только из доверенной сети. С чужого адреса пароль даже не проверяется
    # (сверяется хэш-заглушка — время ответа то же), ответ такой же, как при неверном пароле.
    admin_from_outside = user is not None and user["role"] != "user" and not admin_ip_allowed(ip)
    ok = await verify_password(None if admin_from_outside or not user else user["password_hash"], body.password)
    if not user or not ok or admin_from_outside:
        # Попытки на админа извне не тратят его общий лимит — заблокировать администратору вход нельзя
        await login_failed(email, ip, count_for_account=not admin_from_outside)
        await audit(user["id"] if user else None, "login_failed", ip,
                    {"email": email, **({"reason": "admin_untrusted_network"} if admin_from_outside else {})})
        # Одинаковый ответ для "нет такого email" и "неверный пароль"
        raise HTTPException(status_code=401, detail="Неверный email или пароль")

    await login_succeeded(email, ip)
    set_session_cookie(response, await create_session(user))
    await audit(user["id"], "login", ip)
    return _public(user)


@router.post("/logout")
async def logout(response: Response, user: CurrentUser = Depends(current_user)):
    await cache.r.delete(user.session_key)    # сессия удаляется на сервере, а не только в браузере
    clear_session_cookie(response)
    return {"ok": True}


@router.get("/me")
async def me(user: CurrentUser | None = Depends(optional_user)):
    """Текущий пользователь или null для гостя (200, а не 401 — гость это нормальное состояние)."""
    if user is None:
        return None
    return {"id": user.id, "email": user.email, "role": user.role, "permissions": user.permissions}
