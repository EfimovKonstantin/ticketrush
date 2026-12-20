"""Схема зала, удержание мест и бронирование.

Как защищаемся от продажи одного места дважды (два уровня):
  1. Redis:  SET hold:<событие>:<ряд>:<место> <user> NX EX 600
             NX — запишется, только если ключа ещё нет (атомарно, гонка невозможна);
             EX — через 10 минут удержание само исчезнет, если бронь не оформили.
  2. PostgreSQL: PRIMARY KEY (event_id, seat_row, seat_num) в booking_seats —
             даже если Redis ошибся или упал, база не даст вставить место второй раз.

Как защищаемся от скупки мест одним покупателем (лимит MAX_SEATS):
  * удержание: проверка лимита и само удержание — ОДИН Lua-скрипт в Redis (выполняется атомарно,
    параллельные запросы не могут одновременно «увидеть», что лимит ещё не исчерпан);
  * покупка: в транзакции под блокировкой pg_advisory_xact_lock(покупатель, событие) считаем уже
    купленные места — цикл «удержал 6 → купил → удержал ещё 6» не работает.
"""
import logging
import time
from datetime import datetime, timezone
from uuid import UUID

import asyncpg
from fastapi import APIRouter, Depends, HTTPException, Path
from redis.exceptions import RedisError

from . import cache, db
from .config import settings
from .events import booked_seats, get_event_or_404
from .mq import MQUnavailable, publisher
from .schemas import MAX_ID, MAX_ROWS, MAX_SEATS_IN_ROW, BookingCreate, SeatRef
from .security import CurrentUser, current_user, optional_user, rate_limit

log = logging.getLogger("bookings")
router = APIRouter(prefix="/api", tags=["bookings"])

# Атомарное удержание. KEYS: [ключ места, множество удержаний покупателя на событии]
# ARGV: [id покупателя, TTL сек, лимит, сейчас (мс), «ряд:место»]
# Ответ: 1 — удержано, 2 — уже удерживается этим покупателем, 0 — занято другим, -1 — лимит.
_hold_script = cache.r.register_script("""
local now = tonumber(ARGV[4])
redis.call('ZREMRANGEBYSCORE', KEYS[2], '-inf', now)
if redis.call('GET', KEYS[1]) == ARGV[1] then return 2 end
if redis.call('ZCARD', KEYS[2]) >= tonumber(ARGV[3]) then return -1 end
if not redis.call('SET', KEYS[1], ARGV[1], 'NX', 'EX', ARGV[2]) then return 0 end
redis.call('ZADD', KEYS[2], now + tonumber(ARGV[2]) * 1000, ARGV[5])
redis.call('PEXPIRE', KEYS[2], tonumber(ARGV[2]) * 1000)
return 1
""")

# Снять удержание может только его владелец: проверка и удаление — атомарно
_release_script = cache.r.register_script("""
if redis.call('GET', KEYS[1]) == ARGV[1] then
  redis.call('ZREM', KEYS[2], ARGV[2])
  return redis.call('DEL', KEYS[1])
end
return 0
""")

BOOKING_COLUMNS = "b.id, b.event_id, e.title, e.venue, e.starts_at, b.status, b.seats, b.total_rub, " \
                  "b.ticket_code, b.created_at, b.confirmed_at"


class SeatLimitExceeded(Exception):
    pass


def hold_key(event_id: int, row: int, seat: int) -> str:
    return f"hold:{event_id}:{row}:{seat}"


def user_holds_key(event_id: int, user_id: int) -> str:
    return f"uholds:{event_id}:{user_id}"


def _ensure_upcoming(event: dict) -> None:
    if datetime.fromisoformat(event["starts_at"]) <= datetime.now(timezone.utc):
        raise HTTPException(status_code=409, detail="Событие уже прошло — продажа закрыта")


async def _seats_bought(event_id: int, user_id: int, conn=None) -> int:
    sql = ("SELECT count(*) FROM booking_seats s JOIN bookings b ON b.id = s.booking_id "
           "WHERE b.user_id = $1 AND s.event_id = $2")
    if conn is not None:
        return await conn.fetchval(sql, user_id, event_id)
    return await db.run(lambda c: c.fetchval(sql, user_id, event_id))


async def _holds(event: dict) -> dict[tuple[int, int], str]:
    """Все текущие удержания в зале одним запросом MGET: {(ряд, место): user_id}."""
    seats = [(r, s) for r in range(1, event["rows"] + 1) for s in range(1, event["seats_per_row"] + 1)]
    owners = await cache.r.mget([hold_key(event["id"], r, s) for r, s in seats])
    return {seat: owner for seat, owner in zip(seats, owners) if owner is not None}


# ---------------------------------------------------------------- схема зала
@router.get("/events/{event_id}/seats")
async def seat_map(event_id: int = Path(ge=1, le=MAX_ID), user: CurrentUser | None = Depends(optional_user)):
    event = await get_event_or_404(event_id)
    booked, _ = await booked_seats(event_id)
    holds = await _holds(event)
    uid = str(user.id) if user else None
    mine = [[r, s] for (r, s), owner in holds.items() if owner == uid]
    others = [[r, s] for (r, s), owner in holds.items() if owner != uid]
    mine_ttl = None
    if mine:  # сколько секунд осталось до снятия удержания (минимум по моим местам)
        ttls = [await cache.r.ttl(hold_key(event_id, r, s)) for r, s in mine]
        mine_ttl = max(0, min(ttls))
    return {
        "event": event, "booked": booked, "held": others, "mine": mine,
        "mine_ttl": mine_ttl, "max_seats": settings.max_seats,
    }


# ---------------------------------------------------------------- удержание мест
@router.post("/events/{event_id}/holds", status_code=201)
async def hold_seat(body: SeatRef, event_id: int = Path(ge=1, le=MAX_ID), user: CurrentUser = Depends(current_user)):
    await rate_limit(f"rl:hold:{user.id}", limit=60, window_sec=60)
    event = await get_event_or_404(event_id)
    _ensure_upcoming(event)
    if body.row > event["rows"] or body.seat > event["seats_per_row"]:
        raise HTTPException(status_code=422, detail="Такого места нет в зале")

    booked, _ = await booked_seats(event_id)
    if [body.row, body.seat] in booked:
        raise HTTPException(status_code=409, detail="Место уже продано")

    # лимит на событие: уже купленные места + удержания не больше MAX_SEATS
    room = settings.max_seats - await _seats_bought(event_id, user.id)
    if room <= 0:
        raise HTTPException(status_code=409, detail=f"На одно событие можно купить не более {settings.max_seats} мест")

    key = hold_key(event_id, body.row, body.seat)
    result = await _hold_script(
        keys=[key, user_holds_key(event_id, user.id)],
        args=[str(user.id), settings.hold_ttl, room, int(time.time() * 1000), f"{body.row}:{body.seat}"],
    )
    if result == -1:
        raise HTTPException(status_code=409, detail=f"Можно выбрать не более {settings.max_seats} мест на событие")
    if result == 0:
        raise HTTPException(status_code=409, detail="Место уже выбрал другой покупатель")
    if result == 2:
        return {"row": body.row, "seat": body.seat, "expires_in": await cache.r.ttl(key)}
    return {"row": body.row, "seat": body.seat, "expires_in": settings.hold_ttl}


@router.delete("/events/{event_id}/holds/{row}/{seat}", status_code=204)
async def release_seat(event_id: int = Path(ge=1, le=MAX_ID), row: int = Path(ge=1, le=MAX_ROWS),
                       seat: int = Path(ge=1, le=MAX_SEATS_IN_ROW), user: CurrentUser = Depends(current_user)):
    await _release_script(keys=[hold_key(event_id, row, seat), user_holds_key(event_id, user.id)],
                          args=[str(user.id), f"{row}:{seat}"])


# ---------------------------------------------------------------- бронирование
@router.post("/bookings", status_code=202)
async def create_booking(body: BookingCreate, user: CurrentUser = Depends(current_user)):
    """202 Accepted: бронь записана со статусом PENDING, дальше её асинхронно
    подтверждает booking-worker через очередь RabbitMQ."""
    await rate_limit(f"rl:booking:{user.id}", limit=10, window_sec=60)
    seats = sorted({(s.row, s.seat) for s in body.seats})
    if len(seats) != len(body.seats):
        raise HTTPException(status_code=422, detail="Места повторяются")
    event = await get_event_or_404(body.event_id)

    # Повтор того же запроса (тот же booking_id) — возвращаем уже созданную бронь
    existing = await _get_booking(body.booking_id, user.id)
    if existing is not None:
        if existing["status"] == "PENDING":
            # Воркер идемпотентен, поэтому повторная отправка безопасна (на случай, если
            # первая попытка записала бронь в БД, но не успела отправить сообщение)
            try:
                await publisher.publish("booking.created", {"booking_id": str(body.booking_id), "user_id": user.id})
            except MQUnavailable:
                pass
        return existing

    _ensure_upcoming(event)

    # 1. Все места должны быть удержаны именно этим пользователем
    keys = [hold_key(event["id"], r, s) for r, s in seats]
    owners = await cache.r.mget(keys)
    if any(owner != str(user.id) for owner in owners):
        raise HTTPException(status_code=409, detail="Время удержания истекло или место занято — выберите места заново")

    seats_label = ", ".join(f"ряд {r} место {s}" for r, s in seats)
    total = event["price_rub"] * len(seats)

    # 2. Транзакция в БД: лимит покупателя + бронь + места. PRIMARY KEY на booking_seats не даст продать место дважды.
    async def tx(conn):
        async with conn.transaction():
            # параллельные брони одного покупателя на одно событие выполняются строго по очереди
            await conn.execute("SELECT pg_advisory_xact_lock($1::int4, $2::int4)", user.id, event["id"])
            if await _seats_bought(event["id"], user.id, conn) + len(seats) > settings.max_seats:
                raise SeatLimitExceeded
            created = await conn.fetchval(
                "INSERT INTO bookings (id, user_id, event_id, status, seats, total_rub) "
                "VALUES ($1, $2, $3, 'PENDING', $4, $5) ON CONFLICT (id) DO NOTHING RETURNING id",
                body.booking_id, user.id, event["id"], seats_label, total,
            )
            if created is not None:
                await conn.executemany(
                    "INSERT INTO booking_seats (booking_id, event_id, seat_row, seat_num) VALUES ($1, $2, $3, $4)",
                    [(body.booking_id, event["id"], r, s) for r, s in seats],
                )
            return created is not None
    try:
        created = await db.run(tx)
    except asyncpg.UniqueViolationError:
        raise HTTPException(status_code=409, detail="Одно из мест уже продано")
    except SeatLimitExceeded:
        raise HTTPException(status_code=409, detail=f"На одно событие можно купить не более {settings.max_seats} мест")
    if not created and await _get_booking(body.booking_id, user.id) is None:
        # Такой booking_id уже занят чужой бронью
        raise HTTPException(status_code=409, detail="Конфликт идентификатора брони")

    # 3. Места закреплены в БД — удержания больше не нужны, кэш проданных мест устарел
    await cache.delete(*keys, f"cache:booked:{event['id']}")
    try:
        await cache.r.zrem(user_holds_key(event["id"], user.id), *[f"{r}:{s}" for r, s in seats])
    except RedisError as e:
        log.warning("could not clear user holds: %r", e)   # не критично: записи истекут сами через 10 мин

    # 4. Задача воркеру: подтвердить оплату и выпустить билет
    try:
        await publisher.publish("booking.created", {"booking_id": str(body.booking_id), "user_id": user.id})
    except MQUnavailable as e:
        # Компенсация: без брокера бронь не будет обработана — отменяем её и освобождаем места
        log.error("broker unavailable, booking %s marked FAILED: %s", body.booking_id, e)
        await db.run(lambda c: _fail_booking(c, body.booking_id))
        await cache.delete(f"cache:booked:{event['id']}")
        raise HTTPException(status_code=503, detail="Сервис обработки заказов временно недоступен, попробуйте позже")

    from .telemetry import count
    count("booking_created")
    return await _get_booking(body.booking_id, user.id)


async def _fail_booking(conn, booking_id: UUID):
    async with conn.transaction():
        await conn.execute("DELETE FROM booking_seats WHERE booking_id = $1", booking_id)
        await conn.execute("UPDATE bookings SET status = 'FAILED', updated_at = now() "
                           "WHERE id = $1 AND status = 'PENDING'", booking_id)


async def _get_booking(booking_id: UUID, user_id: int) -> dict | None:
    # Проверка владельца прямо в запросе (WHERE user_id) — чужую бронь не получить, подставив её id (IDOR)
    row = await db.run(lambda c: c.fetchrow(
        f"SELECT {BOOKING_COLUMNS} FROM bookings b JOIN events e ON e.id = b.event_id "
        "WHERE b.id = $1 AND b.user_id = $2", booking_id, user_id))
    return dict(row) if row else None


@router.get("/bookings")
async def my_bookings(user: CurrentUser = Depends(current_user)):
    rows = await db.run(lambda c: c.fetch(
        f"SELECT {BOOKING_COLUMNS} FROM bookings b JOIN events e ON e.id = b.event_id "
        "WHERE b.user_id = $1 ORDER BY b.created_at DESC LIMIT 50", user.id))
    return [dict(r) for r in rows]


@router.get("/bookings/{booking_id}")
async def booking_detail(booking_id: UUID, user: CurrentUser = Depends(current_user)):
    booking = await _get_booking(booking_id, user.id)
    if booking is None:
        raise HTTPException(status_code=404, detail="Бронь не найдена")
    return booking


@router.delete("/bookings/{booking_id}")
async def cancel_booking(booking_id: UUID, user: CurrentUser = Depends(current_user)):
    async def tx(conn):
        async with conn.transaction():
            event_id = await conn.fetchval(
                "UPDATE bookings SET status = 'CANCELLED', updated_at = now() "
                "WHERE id = $1 AND user_id = $2 AND status IN ('PENDING', 'CONFIRMED') "
                "AND EXISTS (SELECT 1 FROM events e WHERE e.id = bookings.event_id AND e.starts_at > now()) "
                "RETURNING event_id",
                booking_id, user.id)
            if event_id is not None:
                await conn.execute("DELETE FROM booking_seats WHERE booking_id = $1", booking_id)
            return event_id
    event_id = await db.run(tx)
    if event_id is None:
        raise HTTPException(status_code=404, detail="Бронь не найдена, уже отменена или событие прошло")
    await cache.delete(f"cache:booked:{event_id}")
    return await _get_booking(booking_id, user.id)


# ---------------------------------------------------------------- «застрявшие» брони
STUCK_AFTER_MINUTES = 15


async def fail_stuck_bookings() -> int:
    """Бронь, которая слишком долго в PENDING (сообщение ушло в dead-letters, компенсация не прошла),
    переводится в FAILED, а её места освобождаются. Безопасно запускать на обоих экземплярах API
    одновременно: UPDATE ... WHERE status = 'PENDING' обработает каждую бронь ровно один раз."""
    async def tx(conn):
        async with conn.transaction():
            rows = await conn.fetch(
                "UPDATE bookings SET status = 'FAILED', updated_at = now() "
                f"WHERE status = 'PENDING' AND created_at < now() - interval '{STUCK_AFTER_MINUTES} minutes' "
                "RETURNING id, event_id")
            if rows:
                await conn.execute("DELETE FROM booking_seats WHERE booking_id = ANY($1::uuid[])",
                                   [r["id"] for r in rows])
            return rows
    rows = await db.run(tx)
    for event_id in {r["event_id"] for r in rows}:
        await cache.delete(f"cache:booked:{event_id}")
    if rows:
        log.warning("%d stuck PENDING booking(s) marked FAILED, seats released", len(rows))
    return len(rows)
