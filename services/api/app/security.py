"""Аутентификация, сессии, роли, rate limiting, журнал аудита."""
import asyncio
import hashlib
import ipaddress
import json
import logging
import secrets
import time
from dataclasses import dataclass

from argon2 import PasswordHasher
from argon2.exceptions import InvalidHashError, VerificationError
from fastapi import Depends, HTTPException, Request, Response
from redis.exceptions import RedisError

from . import cache, db
from .config import settings

log = logging.getLogger("security")

# ---------------------------------------------------------------- пароли
# Argon2id — рекомендованный OWASP алгоритм хэширования паролей (19 МиБ памяти, 2 итерации).
# Он специально "дорогой", поэтому:
#   1) считаем его в отдельном потоке, чтобы не блокировать event loop;
#   2) ограничиваем число одновременных хэширований семафором (bulkhead),
#      иначе поток логинов съест всю память и CPU и положит остальные запросы.
_ph = PasswordHasher(time_cost=2, memory_cost=19456, parallelism=1)
_hash_slots = asyncio.Semaphore(settings.hash_concurrency)
# Хэш-заглушка: проверяем пароль даже для несуществующего email, чтобы по времени ответа
# нельзя было понять, зарегистрирован ли пользователь (защита от перебора email).
_DUMMY_HASH = _ph.hash(secrets.token_urlsafe(16))


async def hash_password(password: str) -> str:
    async with _hash_slots:
        return await asyncio.to_thread(_ph.hash, password)


async def verify_password(password_hash: str | None, password: str) -> bool:
    async with _hash_slots:
        try:
            return await asyncio.to_thread(_ph.verify, password_hash or _DUMMY_HASH, password)
        except (VerificationError, InvalidHashError):
            return False


# ---------------------------------------------------------------- сессии
# Токен сессии — 256 бит случайности. В Redis храним только его SHA-256,
# поэтому даже утечка дампа Redis не даёт готовых токенов.
# Cookie: HttpOnly (недоступна JS → XSS не украдёт), Secure (только HTTPS),
# SameSite=Strict (браузер не отправит её с чужого сайта → защита от CSRF),
# префикс __Host- (нельзя подменить с поддомена).
COOKIE_NAME = "__Host-sid" if settings.cookie_secure else "sid"


@dataclass
class CurrentUser:
    id: int
    email: str
    role: str
    session_key: str
    permissions: list[str]


def _session_key(token: str) -> str:
    return "sess:" + hashlib.sha256(token.encode()).hexdigest()


async def create_session(user) -> str:
    token = secrets.token_urlsafe(32)
    key = _session_key(token)
    async with cache.r.pipeline(transaction=True) as p:
        p.hset(key, mapping={"uid": user["id"], "email": user["email"], "role": user["role"],
                             "version": user.get("session_version", 0), "created": int(time.time())})
        p.expire(key, settings.session_ttl)
        await p.execute()
    return token


def set_session_cookie(response: Response, token: str) -> None:
    response.set_cookie(
        COOKIE_NAME, token,
        max_age=settings.session_ttl, path="/",
        httponly=True, secure=settings.cookie_secure, samesite="strict",
    )


def clear_session_cookie(response: Response) -> None:
    response.delete_cookie(COOKIE_NAME, path="/", httponly=True, secure=settings.cookie_secure, samesite="strict")


async def optional_user(request: Request) -> CurrentUser | None:
    token = request.cookies.get(COOKIE_NAME)
    if not token or len(token) > 128:
        return None
    key = _session_key(token)
    data = await cache.r.hgetall(key)
    if not data:
        return None
    # Абсолютный срок жизни: даже активную (или украденную и «подогреваемую») сессию
    # нельзя продлевать бесконечно — через 12 ч после входа нужно войти заново
    if time.time() - int(data.get("created", time.time())) > settings.session_max_age:
        await cache.r.delete(key)
        return None
    row = await db.run(lambda c: c.fetchrow(
        "SELECT email,role,permissions,blocked,session_version FROM users JOIN roles ON role=name WHERE id=$1",
        int(data["uid"])))
    if not row or row["blocked"] or row["session_version"] != int(data.get("version", 0)):
        await cache.r.delete(key)
        return None
    await cache.r.expire(key, settings.session_ttl)
    return CurrentUser(int(data["uid"]), row["email"], row["role"], key, row["permissions"])


async def current_user(user: CurrentUser | None = Depends(optional_user)) -> CurrentUser:
    if user is None:
        raise HTTPException(status_code=401, detail="Требуется вход в систему")
    return user


def admin_ip_allowed(ip: str) -> bool:
    """Администрирование — только из доверенных сетей (ADMIN_ALLOWED_NETWORKS)."""
    try:
        addr = ipaddress.ip_address(ip)
    except ValueError:
        return False
    return any(addr in net for net in settings.admin_networks)


def require(permission: str):
    async def check(request: Request, user: CurrentUser = Depends(current_user)) -> CurrentUser:
        ip = client_ip(request)
        if permission not in user.permissions or not admin_ip_allowed(ip):
            await audit(user.id, "access_denied", ip, {"permission": permission})
            raise HTTPException(403, "Недостаточно прав или недоверенная сеть")
        return user
    return check


admin_user = require("events.write")
status_user = require("status.read")
access_user = require("users.manage")


# ---------------------------------------------------------------- rate limiting
async def rate_limit(key: str, limit: int, window_sec: int, fail_open: bool = True) -> None:
    """Фиксированное окно: не больше `limit` запросов за `window_sec` секунд.
    Счётчик в Redis общий для всех экземпляров API.
    fail_open: если Redis недоступен — пропускать (обычные запросы) или отказывать (вход, регистрация:
    иначе без лимитов вход превратился бы в «оракул» для подбора пароля)."""
    try:
        async with cache.r.pipeline(transaction=True) as p:
            p.incr(key)
            p.expire(key, window_sec, nx=True)
            count, _ = await p.execute()
    except RedisError as e:
        log.warning("rate limiter unavailable: %s", e)
        if fail_open:
            return
        raise HTTPException(status_code=503, detail="Сервис временно недоступен, повторите попытку позже") from None
    if count > limit:
        raise HTTPException(
            status_code=429,
            detail="Слишком много запросов, попробуйте позже",
            headers={"Retry-After": str(window_sec)},
        )


# ---------------------------------------------------------------- неудачные входы
# Считаются только НЕУДАЧНЫЕ попытки, и в два счётчика:
#   * пара (аккаунт, IP): 5 неудач за 15 мин — строгий лимит против перебора с одного адреса;
#     злоумышленник блокирует только СЕБЯ, владелец аккаунта со своего адреса входит как обычно;
#   * аккаунт целиком: 50 неудач за час — против распределённого перебора с многих адресов.
FAILS_PER_IP = (5, 900)
FAILS_PER_ACCOUNT = (50, 3600)


def _fail_keys(email: str, ip: str) -> tuple[str, str]:
    return f"rl:fail:{email}:{ip}", f"rl:fail:{email}"


async def login_blocked(email: str, ip: str) -> bool:
    per_ip, per_account = await cache.r.mget(*_fail_keys(email, ip))   # Redis недоступен → 503 (fail closed)
    return int(per_ip or 0) >= FAILS_PER_IP[0] or int(per_account or 0) >= FAILS_PER_ACCOUNT[0]


async def login_failed(email: str, ip: str, count_for_account: bool = True) -> None:
    k_ip, k_account = _fail_keys(email, ip)
    async with cache.r.pipeline(transaction=True) as p:
        p.incr(k_ip)
        p.expire(k_ip, FAILS_PER_IP[1], nx=True)
        if count_for_account:
            p.incr(k_account)
            p.expire(k_account, FAILS_PER_ACCOUNT[1], nx=True)
        await p.execute()


async def login_succeeded(email: str, ip: str) -> None:
    await cache.r.delete(_fail_keys(email, ip)[0])


def client_ip(request: Request) -> str:
    # Реальный IP клиента: uvicorn берёт его из X-Forwarded-For, но ТОЛЬКО если запрос
    # пришёл от нашего HAProxy (--forwarded-allow-ips), иначе заголовок подделывается.
    return request.client.host if request.client else "unknown"


# ---------------------------------------------------------------- аудит
async def audit(user_id: int | None, action: str, ip: str, details: dict | None = None) -> None:
    """Журнал событий безопасности (входы, неудачные попытки, действия администратора)."""
    log.info("audit action=%s uid=%s ip=%s", action, user_id, ip)
    try:
        await db.run(
            lambda c: c.execute(
                "INSERT INTO audit_log (user_id, action, ip, details) VALUES ($1, $2, $3, $4::jsonb)",
                user_id, action, ip, json.dumps(details or {}, ensure_ascii=False),
            ),
            retries=1,
        )
    except Exception as e:  # noqa: BLE001 — аудит не должен ронять основной запрос
        log.warning("audit write failed: %r", e)
