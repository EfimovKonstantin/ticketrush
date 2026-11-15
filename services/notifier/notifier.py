"""notifier: отправляет покупателю билет (в учебном проекте — пишет "письмо" в лог).

Сервис имеет доступ ТОЛЬКО к брокеру: ни БД, ни Redis ему не нужны и недоступны
(это видно в правилах firewall). Всё, что нужно для письма, приходит в сообщении.
"""
import asyncio
import json
import logging
import os
import random
import signal

import aio_pika

INSTANCE = os.getenv("INSTANCE_NAME", "notifier")
AMQP_URLS = [u.strip() for u in os.environ["AMQP_URLS"].split(",") if u.strip()]
QUEUE = "notifications.email"

logging.basicConfig(level=logging.INFO, format=f"%(asctime)s %(levelname)s [{INSTANCE}] %(message)s")
log = logging.getLogger("notifier")


def host_of(url: str) -> str:
    return url.split("@")[-1].split("/")[0]


def mask_email(email: str) -> str:
    """a***@example.com — в логах не храним персональные данные целиком."""
    local, _, domain = str(email).partition("@")
    return f"{local[:1]}***@{domain}"


async def handle(message: aio_pika.abc.AbstractIncomingMessage) -> None:
    try:
        n = json.loads(message.body)
        # Письмо «отправляется» в лог. Код билета и полный email в лог не пишем.
        log.info("EMAIL to %s: билет на «%s» (%s), %s, бронь %s",
                 mask_email(n["email"]), n["title"], n["starts_at"], n["seats"], n["booking_id"])
        await message.ack()
    except Exception:  # noqa: BLE001 — любое испорченное сообщение (не только ValueError/KeyError)
        # Иначе сообщение осталось бы без ack, и после 20 таких (prefetch) notifier перестал бы получать новые
        log.error("malformed notification, sending to dead-letters: %r", message.body[:200])
        await message.reject(requeue=False)


async def consume_forever() -> None:
    while True:
        conn = None
        try:
            for url in random.sample(AMQP_URLS, len(AMQP_URLS)):
                try:
                    conn = await aio_pika.connect(url, timeout=3, client_properties={"connection_name": INSTANCE})
                    node = host_of(url)
                    break
                except Exception as e:  # noqa: BLE001
                    log.warning("RabbitMQ node %s unavailable: %r", host_of(url), e)
            if conn is None:
                raise ConnectionError("no RabbitMQ nodes available")
            lost = asyncio.Event()
            conn.close_callbacks.add(lambda *_: lost.set())
            channel = await conn.channel()
            channel.close_callbacks.add(lambda *_: lost.set())
            await channel.set_qos(prefetch_count=20)
            queue = await channel.get_queue(QUEUE, ensure=False)
            await queue.consume(handle)
            log.info("consuming '%s' via %s", QUEUE, node)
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
    try:
        await consume_forever()
    except asyncio.CancelledError:
        log.info("shutting down")


if __name__ == "__main__":
    asyncio.run(main())
