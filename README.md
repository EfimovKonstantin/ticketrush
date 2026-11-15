# TicketRush — сервис бронирования билетов

Учебный проект по дисциплине «Безопасность высоконагруженных систем»: безопасное микросервисное
веб-приложение для продажи билетов на концерты и в кино. Покупатель смотрит афишу и схему зала,
выбирает места (до 6 на событие) и бронирует их; бронь подтверждается асинхронно через очередь,
билет приходит «письмом». Администратор создаёт и редактирует события.

**Рабочая версия:** https://ticketrush.mooo.com/

## Из чего состоит

16 контейнеров в `docker-compose.yml`, 5 сегментов сети (`edge`, `app`, `data`, `mq`, `dbcluster`),
firewall между контейнерами (белый список из 14 правил — `firewall/rules.conf`).

| Контейнер | Роль | Технология |
|---|---|---|
| `frontend` | точка входа: HTTPS, статика, балансировка на API, ограничение частоты запросов | nginx |
| `api-1`, `api-2` | REST API: вход, афиша, схема зала, удержание мест, брони, админка | Python, FastAPI |
| `worker` | подтверждает брони из очереди, выпускает код билета | Python, aio-pika |
| `notifier` | «отправляет» билет покупателю | Python, aio-pika |
| `pg1`, `pg2`, `etcd1..3` | PostgreSQL: мастер + синхронная реплика, автоматическое переключение | PostgreSQL 17, Patroni, etcd |
| `redis` | кэш, сессии, удержания мест, счётчики лимитов | Redis 7.4 |
| `rmq1..3`, `rmq-init` | брокер сообщений: кластер из 3 узлов, quorum-очереди | RabbitMQ 4.3 |
| `backup` | резервная копия БД каждые 6 часов | pg_dump |

## Установка

Нужно: сервер с Ubuntu 24.04 (от 2 vCPU и 4 ГБ RAM), доступ root по SSH-ключу. Домен с A-записью
на сервер — по желанию: без него будет самоподписанный сертификат.

```bash
# 1. Подготовка чистого сервера (один раз): Docker, swap, br_netfilter, ufw (открыты 22, 80, 443).
#    Внимание: скрипт отключает вход по паролю — сначала убедитесь, что вход по ключу работает.
ssh root@<сервер> 'bash -s' < scripts/server/setup.sh

# 2. Код и первый запуск — на сервере
git clone <репозиторий> /opt/tickets
cd /opt/tickets
PUBLIC_HOST=<IP сервера> DOMAIN=<домен или пусто> bash scripts/server/up.sh
```

`scripts/server/up.sh` при первом запуске генерирует `.env` со случайными паролями (у каждого
сервиса свой), применяет firewall, собирает образы, запускает `docker compose up -d`, ждёт готовности
всех сервисов и получает сертификат Let's Encrypt для `DOMAIN`. Повторный запуск ничего лишнего не
пересоздаёт — так же обновляется код.

Обновление с ноутбука (Git Bash / Linux / macOS): `bash scripts/deploy.sh <ssh-хост>` — копирует код
в `/opt/tickets` и запускает `up.sh`.

## После запуска

- Сайт: `https://<домен или IP>/`. Демо-события создаются при первом запуске (`db/seed.sql`).
- Логин и пароль администратора: `grep ADMIN_ /opt/tickets/.env` на сервере.
- Админка открывается только из доверенной сети (`ADMIN_ALLOWED_NETWORKS` в `.env`: сам сервер и
  SSH-туннель). Со своего компьютера — через SOCKS-прокси: `ssh -D 1080 -N <ssh-хост>`, затем
  браузер с прокси `socks5://127.0.0.1:1080`.

## Проверки и демонстрация сценариев

Запускаются на сервере из `/opt/tickets`. Сценарии отказов действительно роняют узлы — не запускайте
их на системе с реальными пользователями.

| Команда | Что показывает |
|---|---|
| `curl https://<домен>/api/hello` | микросервис-заглушка, ответы по очереди от `api-1` и `api-2` |
| `bash firewall/fw.sh show` | все правила firewall и счётчики пакетов |
| `bash firewall/test.sh` | разрешённые соединения проходят, запрещённые — нет (27 проверок) |
| `bash scripts/demo/firewall-break.sh` | запрет нужного правила → ошибки, затем восстановление |
| `bash scripts/demo/pg-failover.sh` | отказ мастера PostgreSQL → переключение на реплику |
| `bash scripts/demo/mq-failover.sh` | отказ узла RabbitMQ → сообщения не теряются |
| `bash scripts/demo/backup-restore.sh` | резервная копия и восстановление БД |
| `bash scripts/demo/crash-restart.sh` | падение процесса → автоматический перезапуск |
| `bash scripts/demo/injection-test.sh`, `sqlmap-test.sh`, `owasp-check.sh` | проверки безопасности атаками |
| `bash loadtest/run.sh read.js` (`stress.js`, `race.js`, `--limited ratelimit.js`) | нагрузочные тесты k6 |
| `bash tests/run_ui_test.sh` | UI-тест в браузере (Playwright) |

## Структура

```
docker-compose.yml   все сервисы, сети, лимиты ресурсов
services/            api (FastAPI), worker, notifier, frontend (nginx + SPA)
db/                  schema.sql — схема БД и права ролей, seed.sql — демо-данные
infra/               образы и настройки PostgreSQL/Patroni, RabbitMQ, Redis, бэкапа
firewall/            fw.sh, rules.conf — правила, checks.conf + test.sh — проверка
scripts/server/      setup.sh — подготовка сервера, up.sh — запуск, gen-env.sh — секреты, tls.sh — Let's Encrypt
scripts/deploy.sh    деплой с ноутбука
scripts/demo/        сценарии отказов, firewall, бэкапа, проверки безопасности
loadtest/, tests/    нагрузочные тесты k6, UI-тест
```
