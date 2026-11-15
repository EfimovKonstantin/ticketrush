"""Работа с PostgreSQL через пул соединений asyncpg.

Отказоустойчивость: в DATABASE_URL указаны ОБА узла (pg1,pg2) и target_session_attrs=read-write,
поэтому драйвер сам находит текущего мастера. Если мастер упал и Patroni переключил роль
на реплику, новые соединения пойдут уже к новому мастеру, а временные ошибки мы повторяем.
"""
import asyncio
import logging

import asyncpg

from .config import settings

log = logging.getLogger("db")

pool: asyncpg.Pool | None = None


class DBUnavailable(Exception):
    """БД недоступна (например, идёт переключение мастера) — отдаём клиенту 503."""


# Ошибки, при которых имеет смысл повторить запрос: обрыв соединения, узел стал репликой и т.п.
TRANSIENT_ERRORS = (
    OSError,
    asyncio.TimeoutError,
    asyncpg.PostgresConnectionError,
    asyncpg.InterfaceError,
    asyncpg.ReadOnlySQLTransactionError,
    asyncpg.exceptions.OperatorInterventionError,
) + tuple(
    # "узел не мастер" при target_session_attrs=read-write (имя класса зависит от версии драйвера)
    getattr(asyncpg.exceptions, name)
    for name in ("TargetServerAttributeNotMatched",)
    if hasattr(asyncpg.exceptions, name)
)


async def connect() -> None:
    """Создаёт пул; если БД ещё не готова — ждёт (сервисы стартуют в любом порядке)."""
    global pool
    delay = 1.0
    while True:
        try:
            pool = await asyncpg.create_pool(
                settings.database_url,
                min_size=2,
                max_size=10,                          # ограничиваем число соединений к БД с одного экземпляра
                command_timeout=5,                    # ни один запрос не висит дольше 5 с
                max_inactive_connection_lifetime=60,
                timeout=2,                            # таймаут подключения к одному узлу
            )
            log.info("database pool ready")
            return
        except Exception as e:  # noqa: BLE001
            log.warning("database is not ready yet: %r", e)
            await asyncio.sleep(delay)
            delay = min(delay * 2, 10)


async def close() -> None:
    if pool is not None:
        await pool.close()


async def run(fn, *, retries: int = 3, deadline: float = 10.0):
    """Выполняет fn(conn) с повтором при временных ошибках.

    Повтор безопасен, потому что все наши записи идемпотентны
    (например, бронь вставляется с ключом идемпотентности ON CONFLICT DO NOTHING).
    Общий дедлайн 10 с: клиент быстро получает понятный 503, а не ждёт таймаута nginx (15 с).
    """
    loop = asyncio.get_running_loop()
    started = loop.time()
    last_error: Exception | None = None
    for attempt in range(retries):
        remaining = deadline - (loop.time() - started)
        if remaining <= 0.5:
            break
        try:
            async with pool.acquire(timeout=min(5.0, remaining)) as conn:
                return await fn(conn)
        except TRANSIENT_ERRORS as e:
            last_error = e
            log.warning("transient DB error (attempt %d/%d): %r", attempt + 1, retries, e)
            await asyncio.sleep(0.3 * (2 ** attempt))
    raise DBUnavailable(repr(last_error))
