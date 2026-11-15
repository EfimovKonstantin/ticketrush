"""Redis: кэш (cache-aside), сессии, удержания мест, rate limiting.

Кэш — "необязательный" слой: если Redis недоступен, чтение идёт напрямую в БД
(graceful degradation). А вот сессии и удержания мест без Redis работать не могут.
"""
import asyncio
import json
import logging
import time

import redis.asyncio as redis
from redis.asyncio.retry import Retry
from redis.backoff import ExponentialBackoff
from redis.exceptions import ConnectionError as RedisConnectionError
from redis.exceptions import RedisError

from .config import settings

log = logging.getLogger("cache")

# Пул соединений с ограничением: при пиковой нагрузке запросы ждут свободное соединение,
# а не открывают тысячи новых.
#
# Повтор при обрыве соединения: Redis закрывает простаивающие соединения (timeout 300 с в
# redis.conf), а после перезапуска Redis все соединения пула «мёртвые». Без повтора первый
# запрос на каждом экземпляре API получал бы 503. Повторяем только ConnectionError
# (переподключение + до 2 попыток за ~60 мс); таймауты НЕ повторяем — если Redis
# перегружен, повторы только добавят ему нагрузки (этот случай закрывает circuit breaker).
_pool = redis.BlockingConnectionPool.from_url(
    settings.redis_url,
    max_connections=50,
    timeout=2,
    decode_responses=True,
    socket_timeout=2,
    socket_connect_timeout=2,
    health_check_interval=15,
    retry=Retry(ExponentialBackoff(cap=0.2, base=0.02), 2, supported_errors=(RedisConnectionError,)),
)
r = redis.Redis(connection_pool=_pool)

# Защита от "cache stampede": когда ключ истёк, только ОДИН запрос на экземпляр идёт в БД,
# остальные ждут его результат. Блокировка удаляется, когда её больше никто не ждёт — иначе
# запросы к миллионам разных ключей (/api/events/1..N) бесконечно наращивали бы словарь (утечка памяти).
_locks: dict[str, list] = {}          # ключ -> [asyncio.Lock, сколько запросов её используют]

# «Не найдено» тоже кэшируется, но коротко: повторные запросы к несуществующему событию не идут в БД
_MISSING = {"__missing__": True}
NEGATIVE_TTL = 5

# Circuit breaker: если Redis не ответил, следующие 10 секунд кэш не трогаем вовсе
# и сразу идём в БД, а не ждём таймаут на каждом запросе.
BREAKER_SECONDS = 10.0
_cache_down_until = 0.0


def _cache_usable() -> bool:
    return settings.cache_enabled and time.monotonic() >= _cache_down_until


def _trip(e: Exception, action: str) -> None:
    global _cache_down_until
    _cache_down_until = time.monotonic() + BREAKER_SECONDS
    log.warning("cache %s failed (%s): bypassing cache for %.0f s", action, e, BREAKER_SECONDS)


async def get_json(key: str):
    if not _cache_usable():
        return None
    try:
        raw = await r.get(key)
    except RedisError as e:
        _trip(e, "read")
        return None
    return json.loads(raw) if raw is not None else None


async def set_json(key: str, value, ttl: int | None = None) -> None:
    if not _cache_usable():
        return
    try:
        await r.set(key, json.dumps(value, default=str), ex=ttl or settings.cache_ttl)
    except RedisError as e:
        _trip(e, "write")


async def delete(*keys: str) -> None:
    """Инвалидация кэша после изменения данных."""
    if not keys or time.monotonic() < _cache_down_until:
        return        # Redis недоступен: устаревшие ключи сами истекут по TTL
    try:
        await r.delete(*keys)
    except RedisError as e:
        _trip(e, "invalidation")


async def get_or_load(key: str, loader, ttl: int | None = None):
    """cache-aside: сначала Redis, при промахе — БД и запись в Redis.
    Возвращает (значение, hit: bool)."""
    if not _cache_usable():
        return await loader(), False
    value = await get_json(key)
    if value is not None:
        return (None if value == _MISSING else value), True
    entry = _locks.get(key)
    if entry is None:
        entry = _locks[key] = [asyncio.Lock(), 0]
    entry[1] += 1
    try:
        async with entry[0]:
            value = await get_json(key)          # пока ждали, другой запрос мог уже загрузить
            if value is not None:
                return (None if value == _MISSING else value), True
            value = await loader()
            if value is None:
                await set_json(key, _MISSING, NEGATIVE_TTL)
            else:
                await set_json(key, value, ttl)
            return value, False
    finally:
        entry[1] -= 1
        if entry[1] == 0:
            _locks.pop(key, None)
