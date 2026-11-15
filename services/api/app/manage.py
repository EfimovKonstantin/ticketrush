"""Служебные команды (запуск внутри контейнера API):

    docker exec api-1 python -m app.manage create-loadtest-users 15

Создаёт тестовых пользователей loadtest001..N@example.com для нагрузочного теста
"гонка за место". Пароль передаётся через LOADTEST_PASSWORD (loadtest/run.sh генерирует
случайный на каждый прогон и удаляет пользователей после теста).
"""
import asyncio
import os
import sys

from . import db
from .security import hash_password


async def create_loadtest_users(count: int) -> None:
    password = os.environ["LOADTEST_PASSWORD"]
    await db.connect()
    password_hash = await hash_password(password)
    for i in range(1, count + 1):
        email = f"loadtest{i:03d}@example.com"
        await db.run(lambda c, e=email: c.execute(
            "INSERT INTO users (email, password_hash) VALUES ($1, $2) ON CONFLICT DO NOTHING", e, password_hash))
    print(f"ok: loadtest001..loadtest{count:03d}@example.com")
    await db.close()


if __name__ == "__main__":
    if len(sys.argv) >= 2 and sys.argv[1] == "create-loadtest-users":
        asyncio.run(create_loadtest_users(int(sys.argv[2]) if len(sys.argv) > 2 else 15))
    else:
        print(__doc__)
        sys.exit(1)
