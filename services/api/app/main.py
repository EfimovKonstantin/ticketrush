"""TicketRush API — точка входа FastAPI."""
import asyncio
import logging
import re
import time
import uuid
from contextlib import asynccontextmanager
from urllib.parse import urlsplit

from fastapi import Depends, FastAPI, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from redis.exceptions import RedisError

from . import auth, bookings, cache, db, events
from .config import settings
from .mq import MQUnavailable, publisher
from .security import CurrentUser, status_user, hash_password

logging.basicConfig(
    level=logging.INFO,
    format=f"%(asctime)s %(levelname)s [{settings.instance}] %(name)s: %(message)s",
)
log = logging.getLogger("api")
# asyncpg при переключении мастера пишет полный traceback на каждую попытку переподключения;
# свои понятные предупреждения мы логируем сами (db.py)
logging.getLogger("asyncpg.pool").setLevel(logging.ERROR)


async def ensure_admin() -> None:
    """Создаёт первого администратора из переменных окружения (если его ещё нет)."""
    if not settings.admin_email or not settings.admin_password:
        return
    exists = await db.run(lambda c: c.fetchval("SELECT 1 FROM users WHERE email = $1", settings.admin_email))
    if exists:
        return
    password_hash = await hash_password(settings.admin_password)
    await db.run(lambda c: c.execute(
        "INSERT INTO users (email, password_hash, role) VALUES ($1, $2, 'admin') ON CONFLICT DO NOTHING",
        settings.admin_email, password_hash))
    log.info("admin user created: %s", settings.admin_email)


async def stuck_bookings_reaper() -> None:
    """Раз в минуту освобождает места «застрявших» броней (см. bookings.fail_stuck_bookings)."""
    while True:
        await asyncio.sleep(60)
        try:
            await bookings.fail_stuck_bookings()
        except Exception as e:  # noqa: BLE001 — БД может быть временно недоступна, попробуем через минуту
            log.warning("stuck bookings check failed: %r", e)


@asynccontextmanager
async def lifespan(_app: FastAPI):
    await db.connect()
    await ensure_admin()
    try:
        await publisher.ensure_connected()
    except MQUnavailable as e:
        log.warning("RabbitMQ is not available at startup (will retry on demand): %s", e)
    reaper = asyncio.create_task(stuck_bookings_reaper())
    log.info("api started, cache_enabled=%s", settings.cache_enabled)
    yield
    reaper.cancel()
    await publisher.close()
    await db.close()
    await cache.r.aclose()


app = FastAPI(
    title="TicketRush API",
    lifespan=lifespan,
    # Swagger/OpenAPI отключены в проде: не раскрываем лишнюю информацию об API
    docs_url="/api/docs" if settings.enable_docs else None,
    redoc_url=None,
    openapi_url="/api/openapi.json" if settings.enable_docs else None,
)
from . import access, telemetry
telemetry.install(app)
app.include_router(access.router)
app.include_router(auth.router)
app.include_router(events.router)
app.include_router(bookings.router)

_REQUEST_ID = re.compile(r"^[A-Za-z0-9-]{1,64}$")
_UNSAFE_METHODS = {"POST", "PUT", "PATCH", "DELETE"}


@app.middleware("http")
async def same_origin_only(request: Request, call_next):
    """Защита от CSRF в дополнение к cookie SameSite=Strict.

    ticketrush.mooo.com — поддомен общего домена mooo.com, которого нет в Public Suffix List:
    для браузера evil.mooo.com — «тот же сайт», и SameSite такой запрос не остановит.
    Поэтому изменяющие запросы принимаются, только если:
      * браузер сообщает, что запрос сделан с нашей же страницы (Sec-Fetch-Site: same-origin);
      * заголовок Origin (если есть) указывает на наш же хост;
      * тело — только JSON (HTML-формы и no-cors fetch с чужих страниц не могут его отправить).
    Запросы без этих заголовков (curl, k6, сервисы) не несут cookie жертвы — их не ограничиваем.
    """
    if request.method in _UNSAFE_METHODS:
        site = request.headers.get("sec-fetch-site")
        origin = request.headers.get("origin")
        host = (request.headers.get("host") or "").split(":")[0].lower()
        if (site and site not in ("same-origin", "none")) or \
                (origin is not None and (urlsplit(origin).hostname or "") != host):
            return JSONResponse({"detail": "Запрос с чужого сайта отклонён"}, status_code=403)
        has_body = int(request.headers.get("content-length") or 0) > 0 or "transfer-encoding" in request.headers
        content_type = request.headers.get("content-type", "").split(";")[0].strip().lower()
        if has_body and content_type != "application/json":
            return JSONResponse({"detail": "Ожидается JSON (Content-Type: application/json)"}, status_code=415)
    return await call_next(request)


@app.middleware("http")
async def access_log(request: Request, call_next):
    # request id от nginx — сквозной идентификатор запроса в логах nginx и api
    rid = request.headers.get("x-request-id", "")
    if not _REQUEST_ID.match(rid):          # не пишем в лог что попало (защита от log injection)
        rid = uuid.uuid4().hex
    started = time.perf_counter()
    try:
        response = await call_next(request)
    except Exception:  # noqa: BLE001
        log.exception("unhandled error rid=%s", rid)
        response = JSONResponse({"detail": "Внутренняя ошибка сервера"}, status_code=500)
    response.headers["X-Request-ID"] = rid
    response.headers.setdefault("Cache-Control", "no-store")   # ответы API не кэшируются браузером
    if request.url.path != "/api/health":
        # путь задаёт клиент: управляющие символы (ESC-последовательности и т.п.) экранируем,
        # длину ограничиваем — в лог не попадёт то, что подделает или «перекрасит» вывод
        path = request.url.path[:300]
        if not path.isprintable():
            path = repr(path)
        log.info("%s %s -> %s %.1fms rid=%s", request.method, path, response.status_code,
                 (time.perf_counter() - started) * 1000, rid)
    return response


# ---------------------------------------------------------------- обработка ошибок
# Клиент получает понятное сообщение без стектрейсов и деталей инфраструктуры.
@app.exception_handler(db.DBUnavailable)
async def _db_unavailable(_request: Request, exc: db.DBUnavailable):
    log.error("database unavailable: %s", exc)
    return JSONResponse({"detail": "База данных временно недоступна, повторите попытку"}, status_code=503)


@app.exception_handler(MQUnavailable)
async def _mq_unavailable(_request: Request, exc: MQUnavailable):
    log.error("message broker unavailable: %s", exc)
    return JSONResponse({"detail": "Брокер сообщений временно недоступен"}, status_code=503)


@app.exception_handler(RedisError)
async def _redis_unavailable(_request: Request, exc: RedisError):
    log.error("redis unavailable: %r", exc)
    return JSONResponse({"detail": "Сервис сессий временно недоступен"}, status_code=503)


@app.exception_handler(RequestValidationError)
async def _validation_error(_request: Request, exc: RequestValidationError):
    problems = []
    for err in exc.errors():
        field = ".".join(str(p) for p in err.get("loc", [])[1:])
        problems.append(f"{field}: {err.get('msg')}" if field else str(err.get("msg")))
    return JSONResponse({"detail": "Некорректные данные — " + "; ".join(problems)}, status_code=422)


# ---------------------------------------------------------------- служебные эндпоинты
@app.get("/api/hello")
async def hello():
    """Микросервис-заглушка из этапа 2: показывает, какой экземпляр API ответил."""
    return {"message": "Hello from TicketRush API!", "instance": settings.instance}


@app.get("/api/health")
async def health():
    """Liveness-проба для Docker healthcheck (без обращения к зависимостям)."""
    return {"status": "ok"}


@app.get("/api/status")
async def status(_admin: CurrentUser = Depends(status_user)):
    """Состояние зависимостей — только для администратора (не раскрываем инфраструктуру всем)."""
    result: dict = {"instance": settings.instance}
    try:
        row = await db.run(lambda c: c.fetchrow(
            "SELECT host(inet_server_addr()) AS addr, pg_is_in_recovery() AS replica"), retries=1)
        result["postgres"] = {
            "ok": True,
            "node": settings.pg_node_names.get(row["addr"], row["addr"]),
            "role": "replica" if row["replica"] else "primary",
        }
    except Exception as e:  # noqa: BLE001
        result["postgres"] = {"ok": False, "error": type(e).__name__}
    try:
        await cache.r.ping()
        result["redis"] = {"ok": True}
    except Exception as e:  # noqa: BLE001
        result["redis"] = {"ok": False, "error": type(e).__name__}
    try:
        await publisher.ensure_connected()
        result["rabbitmq"] = {"ok": True, "node": publisher.node}
    except Exception as e:  # noqa: BLE001
        result["rabbitmq"] = {"ok": False, "error": type(e).__name__}
    return result
