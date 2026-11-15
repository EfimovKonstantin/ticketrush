"""Схемы входных данных. Pydantic проверяет типы и границы ДО того, как данные попадут в код.
extra="forbid": лишние поля отклоняются (например, нельзя передать "role": "admin" при регистрации)."""
from datetime import datetime
from uuid import UUID

from pydantic import BaseModel, ConfigDict, EmailStr, Field

MAX_ROWS = 20
MAX_SEATS_IN_ROW = 30
# Верхняя граница идентификаторов: без неё /api/events/99999999999999999999 доходил до БД,
# переполнял BIGINT и давал 500
MAX_ID = 2_147_483_647


class Strict(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)


class Credentials(BaseModel):
    # Пароль не обрезаем: пробелы по краям — часть пароля (NIST 800-63B: пароль не изменять)
    model_config = ConfigDict(extra="forbid")
    email: EmailStr
    password: str = Field(min_length=8, max_length=128)


class EventUpdate(Strict):
    title: str = Field(min_length=1, max_length=200)
    venue: str = Field(min_length=1, max_length=200)
    starts_at: datetime
    price_rub: int = Field(ge=0, le=1_000_000)


class EventCreate(EventUpdate):
    rows: int = Field(ge=1, le=MAX_ROWS)
    seats_per_row: int = Field(ge=1, le=MAX_SEATS_IN_ROW)


class SeatRef(Strict):
    row: int = Field(ge=1, le=MAX_ROWS)
    seat: int = Field(ge=1, le=MAX_SEATS_IN_ROW)


class BookingCreate(Strict):
    booking_id: UUID          # ключ идемпотентности: генерирует клиент, повтор запроса не создаст дубль
    event_id: int = Field(ge=1, le=MAX_ID)
    seats: list[SeatRef] = Field(min_length=1, max_length=6)
