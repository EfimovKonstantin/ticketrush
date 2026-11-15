"""События (концерты/сеансы): просмотр с кэшированием + CRUD для администратора."""
import asyncpg
from fastapi import APIRouter, Depends, HTTPException, Path, Request, Response

from . import cache, db
from .schemas import MAX_ID, EventCreate, EventUpdate
from .security import CurrentUser, admin_user, audit, client_ip

router = APIRouter(prefix="/api", tags=["events"])

EVENT_COLUMNS = "id, title, venue, starts_at, price_rub, rows, seats_per_row"


def _event(row) -> dict:
    d = dict(row)
    d["starts_at"] = d["starts_at"].isoformat()
    return d


# ---------------------------------------------------------------- чтение (горячий путь, кэш)
async def get_event(event_id: int) -> dict | None:
    async def load():
        row = await db.run(lambda c: c.fetchrow(f"SELECT {EVENT_COLUMNS} FROM events WHERE id = $1", event_id))
        return _event(row) if row else None
    event, _ = await cache.get_or_load(f"cache:event:{event_id}", load)
    return event


async def get_event_or_404(event_id: int) -> dict:
    event = await get_event(event_id)
    if event is None:
        raise HTTPException(status_code=404, detail="Событие не найдено")
    return event


async def booked_seats(event_id: int) -> tuple[list, bool]:
    """Проданные места (из БД, кэшируются; кэш сбрасывается при каждой брони/отмене)."""
    async def load():
        rows = await db.run(lambda c: c.fetch(
            "SELECT seat_row, seat_num FROM booking_seats WHERE event_id = $1", event_id))
        return [[r["seat_row"], r["seat_num"]] for r in rows]
    return await cache.get_or_load(f"cache:booked:{event_id}", load)


@router.get("/events")
async def list_events(response: Response):
    async def load():
        rows = await db.run(lambda c: c.fetch(
            f"SELECT {EVENT_COLUMNS} FROM events "
            "WHERE starts_at > now() - interval '1 day' ORDER BY starts_at LIMIT 100"))
        return [_event(r) for r in rows]
    events, hit = await cache.get_or_load("cache:events", load)
    response.headers["X-Cache"] = "HIT" if hit else "MISS"   # видно, откуда пришли данные: Redis или БД
    return events


@router.get("/events/{event_id}")
async def event_detail(event_id: int = Path(ge=1, le=MAX_ID)):
    return await get_event_or_404(event_id)


# ---------------------------------------------------------------- CRUD администратора
def _invalidate(event_id: int | None = None):
    keys = ["cache:events"]
    if event_id is not None:
        keys.append(f"cache:event:{event_id}")
    return cache.delete(*keys)


@router.post("/admin/events", status_code=201)
async def create_event(body: EventCreate, request: Request, admin: CurrentUser = Depends(admin_user)):
    row = await db.run(lambda c: c.fetchrow(
        f"INSERT INTO events (title, venue, starts_at, price_rub, rows, seats_per_row) "
        f"VALUES ($1, $2, $3, $4, $5, $6) RETURNING {EVENT_COLUMNS}",
        body.title, body.venue, body.starts_at, body.price_rub, body.rows, body.seats_per_row,
    ))
    await _invalidate(row["id"])        # в т.ч. короткий кэш «не найдено» для нового id
    await audit(admin.id, "event_create", client_ip(request), {"event_id": row["id"], "title": body.title})
    return _event(row)


@router.put("/admin/events/{event_id}")
async def update_event(body: EventUpdate, request: Request, event_id: int = Path(ge=1, le=MAX_ID),
                       admin: CurrentUser = Depends(admin_user)):
    row = await db.run(lambda c: c.fetchrow(
        f"UPDATE events SET title = $2, venue = $3, starts_at = $4, price_rub = $5, updated_at = now() "
        f"WHERE id = $1 RETURNING {EVENT_COLUMNS}",
        event_id, body.title, body.venue, body.starts_at, body.price_rub,
    ))
    if row is None:
        raise HTTPException(status_code=404, detail="Событие не найдено")
    await _invalidate(event_id)
    await audit(admin.id, "event_update", client_ip(request), {"event_id": event_id})
    return _event(row)


@router.delete("/admin/events/{event_id}", status_code=204)
async def delete_event(request: Request, event_id: int = Path(ge=1, le=MAX_ID), admin: CurrentUser = Depends(admin_user)):
    try:
        deleted = await db.run(lambda c: c.fetchval("DELETE FROM events WHERE id = $1 RETURNING id", event_id))
    except asyncpg.ForeignKeyViolationError:
        raise HTTPException(status_code=409, detail="Нельзя удалить событие, на которое есть бронирования")
    if deleted is None:
        raise HTTPException(status_code=404, detail="Событие не найдено")
    await _invalidate(event_id)
    await audit(admin.id, "event_delete", client_ip(request), {"event_id": event_id})
    return Response(status_code=204)
