"""Настройки сервиса берутся только из переменных окружения (12-factor).
Секреты (пароли) попадают сюда из файла .env на сервере и никогда не хранятся в git."""
import ipaddress
import os
import socket


def _bool(name: str, default: str) -> bool:
    return os.getenv(name, default).strip().lower() in ("1", "true", "yes", "on")


class Settings:
    def __init__(self) -> None:
        # Подключения к инфраструктуре
        self.database_url = os.environ["DATABASE_URL"]          # 2 хоста: pg1,pg2 + target_session_attrs=read-write
        self.redis_url = os.environ["REDIS_URL"]
        self.amqp_urls = [u.strip() for u in os.environ["AMQP_URLS"].split(",") if u.strip()]  # 3 узла RabbitMQ

        # Имя экземпляра (api-1 / api-2 / api-3) — видно, какой экземпляр обслужил запрос
        self.instance = os.getenv("INSTANCE_NAME", socket.gethostname())

        # Первый администратор создаётся при старте, если его ещё нет
        self.admin_email = os.getenv("ADMIN_EMAIL", "").strip().lower()
        self.admin_password = os.getenv("ADMIN_PASSWORD", "")

        # Бизнес-параметры
        self.session_ttl = int(os.getenv("SESSION_TTL_SEC", "3600"))   # сессия живёт час (продлевается при активности)
        self.session_max_age = int(os.getenv("SESSION_MAX_AGE_SEC", "43200"))  # но не дольше 12 ч с момента входа
        self.hold_ttl = int(os.getenv("HOLD_TTL_SEC", "600"))          # место удерживается 10 минут
        self.max_seats = int(os.getenv("MAX_SEATS_PER_USER", "6"))     # не больше 6 мест на человека (анти-перекуп)

        # Кэш
        self.cache_enabled = _bool("CACHE_ENABLED", "true")
        self.cache_ttl = int(os.getenv("CACHE_TTL_SEC", "30"))

        # Безопасность
        self.cookie_secure = _bool("COOKIE_SECURE", "true")
        self.enable_docs = _bool("ENABLE_DOCS", "false")              # Swagger выключен в проде
        self.hash_concurrency = int(os.getenv("HASH_CONCURRENCY", "4"))  # одновременных argon2-хэширований
        # Откуда можно входить под администратором и пользоваться админкой.
        # По умолчанию — только с самого сервера: SSH-туннель (10.10.1.1), внутренний тестовый стенд
        # (10.10.1.0/24 недоступна из интернета) и публичный адрес сервера (запросы с него самого).
        self.admin_networks = [
            ipaddress.ip_network(n.strip(), strict=False)
            for n in os.getenv("ADMIN_ALLOWED_NETWORKS", "10.10.1.0/24").split(",") if n.strip()
        ]

        # "10.10.3.41=pg1,10.10.3.42=pg2" — чтобы в статусе показывать имя узла БД
        self.pg_node_names = dict(
            pair.split("=", 1) for pair in os.getenv("PG_NODE_NAMES", "").split(",") if "=" in pair
        )


settings = Settings()
