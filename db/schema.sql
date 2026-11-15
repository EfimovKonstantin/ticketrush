-- =====================================================================
-- TicketRush — схема базы данных `tickets` (PostgreSQL 17)
--
-- Выполняется один раз при первичной инициализации кластера
-- (infra/postgres/post_bootstrap.sh) от имени роли-владельца tickets_owner.
--
-- Принцип минимальных привилегий:
--   tickets_owner  — владелец таблиц (миграции, восстановление из бэкапа)
--   tickets_api    — CRUD, нужный API; не может менять структуру БД
--   tickets_worker — может только читать бронь и менять её статус
--   tickets_backup — только чтение (pg_read_all_data) для pg_dump
-- =====================================================================

-- Пользователи
CREATE TABLE users (
    id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    email         TEXT        NOT NULL UNIQUE CHECK (email = lower(email) AND length(email) <= 254),
    password_hash TEXT        NOT NULL,                      -- argon2id, пароль в открытом виде не хранится
    role          TEXT        NOT NULL DEFAULT 'user' CHECK (role IN ('user', 'admin')),
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- События (концерт / сеанс). Зал — прямоугольник rows x seats_per_row.
CREATE TABLE events (
    id            BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    title         TEXT        NOT NULL CHECK (length(title) BETWEEN 1 AND 200),
    venue         TEXT        NOT NULL CHECK (length(venue) BETWEEN 1 AND 200),
    starts_at     TIMESTAMPTZ NOT NULL,
    price_rub     INTEGER     NOT NULL CHECK (price_rub >= 0),
    rows          SMALLINT    NOT NULL CHECK (rows BETWEEN 1 AND 20),
    seats_per_row SMALLINT    NOT NULL CHECK (seats_per_row BETWEEN 1 AND 30),
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX events_starts_at_idx ON events (starts_at);

-- Брони. id генерирует клиент (UUID) — это ключ идемпотентности:
-- повтор запроса после обрыва сети не создаст вторую бронь.
CREATE TABLE bookings (
    id           UUID        PRIMARY KEY,
    user_id      BIGINT      NOT NULL REFERENCES users (id),
    event_id     BIGINT      NOT NULL REFERENCES events (id) ON DELETE RESTRICT,
    status       TEXT        NOT NULL CHECK (status IN ('PENDING', 'CONFIRMED', 'CANCELLED', 'FAILED')),
    seats        TEXT        NOT NULL,                       -- "ряд 1 место 5, ..." — для истории
    total_rub    INTEGER     NOT NULL CHECK (total_rub >= 0),
    ticket_code  TEXT,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    confirmed_at TIMESTAMPTZ
);
CREATE INDEX bookings_user_idx    ON bookings (user_id, created_at DESC);
CREATE INDEX bookings_pending_idx ON bookings (created_at) WHERE status = 'PENDING';

-- Занятые места. PRIMARY KEY (event_id, seat_row, seat_num) — главная гарантия
-- того, что одно место НЕ будет продано дважды, даже при гонке запросов.
-- При отмене брони строки удаляются — место снова свободно.
CREATE TABLE booking_seats (
    booking_id UUID     NOT NULL REFERENCES bookings (id) ON DELETE CASCADE,
    event_id   BIGINT   NOT NULL REFERENCES events (id) ON DELETE RESTRICT,
    seat_row   SMALLINT NOT NULL CHECK (seat_row > 0),
    seat_num   SMALLINT NOT NULL CHECK (seat_num > 0),
    PRIMARY KEY (event_id, seat_row, seat_num)
);
CREATE INDEX booking_seats_booking_idx ON booking_seats (booking_id);

-- Журнал аудита: входы, неудачные попытки, действия администратора
CREATE TABLE audit_log (
    id      BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    user_id BIGINT,
    action  TEXT        NOT NULL,
    ip      TEXT,
    details JSONB       NOT NULL DEFAULT '{}'
);
CREATE INDEX audit_log_at_idx ON audit_log (at DESC);

-- ------------------------------------------------------------- права
GRANT USAGE ON SCHEMA public TO tickets_api, tickets_worker;

-- API
GRANT SELECT, INSERT                 ON users         TO tickets_api;
GRANT SELECT, INSERT, UPDATE, DELETE ON events        TO tickets_api;
GRANT SELECT, INSERT, UPDATE         ON bookings      TO tickets_api;
GRANT SELECT, INSERT, DELETE         ON booking_seats TO tickets_api;
GRANT INSERT                         ON audit_log     TO tickets_api;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO tickets_api;

-- Worker: только чтение брони и изменение статуса (права на уровне отдельных колонок!)
GRANT SELECT ON bookings TO tickets_worker;
GRANT UPDATE (status, ticket_code, confirmed_at, updated_at) ON bookings TO tickets_worker;
GRANT SELECT (id, email) ON users TO tickets_worker;
GRANT SELECT (id, title, venue, starts_at) ON events TO tickets_worker;
