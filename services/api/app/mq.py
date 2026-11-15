"""Публикация сообщений в RabbitMQ.

- Список из 3 узлов кластера: если узел недоступен, подключаемся к следующему.
- publisher confirms: считаем сообщение отправленным только когда брокер подтвердил,
  что записал его (в quorum-очередь на большинство узлов).
- persistent-сообщения + mandatory: сообщение не потеряется молча, если очереди нет.
"""
import asyncio
import json
import logging
import random
import uuid

import aio_pika
from aio_pika import DeliveryMode, Message

from .config import settings

log = logging.getLogger("mq")


class MQUnavailable(Exception):
    """Брокер недоступен — отдаём клиенту 503."""


def _host(url: str) -> str:
    return url.split("@")[-1].split("/")[0]


class Publisher:
    def __init__(self, urls: list[str], exchange: str) -> None:
        self.urls = urls
        self.exchange_name = exchange
        self.node: str | None = None
        self._conn = None
        self._channel = None
        self._exchange = None
        self._lock = asyncio.Lock()

    def _alive(self) -> bool:
        return (
            self._conn is not None and not self._conn.is_closed
            and self._channel is not None and not self._channel.is_closed
        )

    async def _connect(self) -> None:
        errors = []
        for url in random.sample(self.urls, len(self.urls)):   # случайный порядок = балансировка по узлам
            try:
                conn = await aio_pika.connect(
                    url, timeout=3,
                    client_properties={"connection_name": f"{settings.instance}-publisher"},
                )
                channel = await conn.channel(publisher_confirms=True)
                # ensure=False: у пользователя api нет прав объявлять exchange — только публиковать
                exchange = await channel.get_exchange(self.exchange_name, ensure=False)
                self._conn, self._channel, self._exchange = conn, channel, exchange
                self.node = _host(url)
                log.info("connected to RabbitMQ node %s", self.node)
                return
            except Exception as e:  # noqa: BLE001
                errors.append(f"{_host(url)}: {e!r}")
        self.node = None
        raise MQUnavailable("; ".join(errors))

    async def ensure_connected(self) -> None:
        if self._alive():
            return
        async with self._lock:
            if not self._alive():
                await self.close()
                await self._connect()

    async def publish(self, routing_key: str, payload: dict) -> None:
        body = json.dumps(payload).encode()
        last_error = None
        for attempt in range(3):
            try:
                await self.ensure_connected()
                await self._exchange.publish(
                    Message(
                        body,
                        content_type="application/json",
                        delivery_mode=DeliveryMode.PERSISTENT,
                        message_id=str(uuid.uuid4()),
                    ),
                    routing_key=routing_key,
                    mandatory=True,
                    timeout=5,
                )
                return
            except MQUnavailable:
                raise
            except Exception as e:  # noqa: BLE001 — обрыв соединения, узел упал и т.п.
                last_error = e
                log.warning("publish failed (attempt %d): %r — reconnecting", attempt + 1, e)
                await self.close()
        raise MQUnavailable(repr(last_error))

    async def close(self) -> None:
        conn, self._conn, self._channel, self._exchange = self._conn, None, None, None
        if conn is not None and not conn.is_closed:
            try:
                await conn.close()
            except Exception:  # noqa: BLE001
                pass


publisher = Publisher(settings.amqp_urls, exchange="bookings")
