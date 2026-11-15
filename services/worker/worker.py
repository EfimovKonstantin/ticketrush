"""booking-worker: асинхронно подтверждает брони.

Цепочка: api --(booking.created)--> [очередь bookings.process] --> worker
         worker: "оплата" -> статус CONFIRMED + код билета -> [exchange notifications] --> notifier

Надёжность:
- ручное подтверждение (ack) только после записи в БД: если воркер упал посреди обработки,
  брокер отдаст сообщение заново;
- идемпотентность: UPDATE ... WHERE status='PENDING' — повторная доставка ничего не испортит;
- prefetch: воркер берёт не больше N сообщений за раз (backpressure);
- "ядовитые" сообщения после 5 неудачных попыток уходят в очередь dead-letters (x-delivery-limit).
"""
import asyncio
import json
import logging
import os
import random
import secrets
import signal
import uuid

import aio_pika
import asyncpg
from aio_pika import DeliveryMode, Message

INSTANCE = os.getenv("INSTANCE_NAME", "worker")
DATABASE_URL = os.environ["DATABASE_URL"]
AMQP_URLS = [u.strip() for u in os.environ["AMQP_URLS"].split(",") if u.strip()]
QUEUE = "bookings.process"
NOTIFY_EXCHANGE = "notifications"
PREFETCH = int(os.getenv("PREFETCH", "10"))
PROCESSING_DELAY = float(os.getenv("PROCESSING_DELAY_SEC", "1.5"))   # имитация обращения к платёжной системе

logging.basicConfig(level=logging.INFO, format=f"%(asctime)s %(levelname)s [{INSTANCE}] %(message)s")
log = logging.getLogger("worker")
logging.getLogger("asyncpg.pool").setLevel(logging.ERROR)   # без traceback на каждую попытку переподключения

pool: asyncpg.Pool | None = None
notify_exchange = None

TRANSIENT_DB_ERRORS = (OSError, asyncio.TimeoutError, asyncpg.PostgresConnectionError, asyncpg.InterfaceError,
                       asyncpg.ReadOnlySQLTransactionError, asyncpg.exceptions.OperatorInterventionError)


def host_of(url: str) -> str:
    return url.split("@")[-1].split("/")[0]


async def db_connect() -> None:
    global pool
    while True:
        try:
            pool = await asyncpg.create_pool(DATABASE_URL, min_size=1, max_size=5, command_timeout=5, timeout=5)
            log.info("database pool ready")
            return
        except Exception as e:  # noqa: BLE001
            log.warning("database is not ready yet: %r", e)
            await asyncio.sleep(2)


async def db_run(fn, retries: int = 5):
    for attempt in range(retries):
        try:
            async with pool.acquire(timeout=5) as conn:
                return await fn(conn)
        except TRANSIENT_DB_ERRORS as e:
            if attempt == retries - 1:
                raise
            log.warning("transient DB error (attempt %d): %r", attempt + 1, e)
            await asyncio.sleep(0.5 * (2 ** attempt))


async def handle(message: aio_pika.abc.AbstractIncomingMessage) -> None:
    try:
        payload = json.loads(message.body)
        booking_id = uuid.UUID(payload["booking_id"])
    except Exception:  # noqa: BLE001
        log.error("malformed message, sending to dead-letters: %r", message.body[:200])
        await message.reject(requeue=False)
        return

    try:
        await asyncio.sleep(PROCESSING_DELAY)          # "оплата"
        ticket_code = f"{secrets.token_hex(2).upper()}-{secrets.token_hex(2).upper()}"
        row = await db_run(lambda c: c.fetchrow(
            "UPDATE bookings SET status = 'CONFIRMED', ticket_code = $2, confirmed_at = now(), updated_at = now() "
            "WHERE id = $1 AND status = 'PENDING' RETURNING user_id, event_id, seats, total_rub",
            booking_id, ticket_code))
        if row is None:
            log.info("booking %s skipped: already processed or cancelled", booking_id)
            await message.ack()
            return

        info = await db_run(lambda c: c.fetchrow(
            "SELECT u.email, e.title, e.venue, e.starts_at FROM users u, events e WHERE u.id = $1 AND e.id = $2",
            row["user_id"], row["event_id"]))
        notification = {
            "booking_id": str(booking_id), "email": info["email"], "title": info["title"],
            "venue": info["venue"], "starts_at": info["starts_at"].isoformat(),
            "seats": row["seats"], "total_rub": row["total_rub"], "ticket_code": ticket_code,
        }
        await notify_exchange.publish(
            Message(json.dumps(notification, ensure_ascii=False).encode(), content_type="application/json",
                    delivery_mode=DeliveryMode.PERSISTENT),
            routing_key="", timeout=5)
        await message.ack()
        # код билета в лог не пишем: это «предъявительский» секрет покупателя
        log.info("booking %s CONFIRMED%s", booking_id, " (повторная доставка)" if message.redelivered else "")
    except Exception as e:  # noqa: BLE001
        log.error("booking %s failed: %r — returning to queue", booking_id, e)
        try:
            await message.nack(requeue=True)
        except Exception:  # noqa: BLE001
            pass   # соединение уже разорвано — брокер и так вернёт сообщение в очередь


async def consume_forever() -> None:
    """Подключаемся к любому живому узлу кластера; при обрыве — переподключаемся к другому."""
    global notify_exchange
    while True:
        conn = None
        try:
            for url in random.sample(AMQP_URLS, len(AMQP_URLS)):
                try:
                    conn = await aio_pika.connect(url, timeout=3,
                                                  client_properties={"connection_name": INSTANCE})
                    node = host_of(url)
                    break
                except Exception as e:  # noqa: BLE001
                    log.warning("RabbitMQ node %s unavailable: %r", host_of(url), e)
            if conn is None:
                raise ConnectionError("no RabbitMQ nodes available")

            lost = asyncio.Event()
            conn.close_callbacks.add(lambda *_: lost.set())
            channel = await conn.channel(publisher_confirms=True)
            channel.close_callbacks.add(lambda *_: lost.set())
            await channel.set_qos(prefetch_count=PREFETCH)
            notify_exchange = await channel.get_exchange(NOTIFY_EXCHANGE, ensure=False)
            queue = await channel.get_queue(QUEUE, ensure=False)
            await queue.consume(handle)
            log.info("consuming '%s' via %s (prefetch=%d)", QUEUE, node, PREFETCH)
            await lost.wait()
            log.warning("connection to RabbitMQ lost — reconnecting")
        except Exception as e:  # noqa: BLE001
            log.warning("consumer error: %r", e)
        finally:
            if conn is not None and not conn.is_closed:
                try:
                    await conn.close()
                except Exception:  # noqa: BLE001
                    pass
        await asyncio.sleep(2)


async def main() -> None:
    loop = asyncio.get_running_loop()
    task = asyncio.current_task()
    for sig in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(sig, task.cancel)
    await db_connect()
    try:
        await consume_forever()
    except asyncio.CancelledError:
        log.info("shutting down")


if __name__ == "__main__":
    asyncio.run(main())
