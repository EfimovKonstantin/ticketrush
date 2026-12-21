# TicketRush — сервис бронирования билетов

Учебный проект по дисциплине «Безопасность высоконагруженных систем»: безопасное микросервисное
веб-приложение для продажи билетов на концерты и в кино. Покупатель смотрит афишу и схему зала,
выбирает места (до 6 на событие) и бронирует их; бронь подтверждается асинхронно через очередь,
билет приходит «письмом». Администратор создаёт и редактирует события.

**Рабочая версия:** https://ticketrush.mooo.com/

**[Защита с другого ноутбука · деплой, проверка стенда и демонстрации по слайдам](docs/final-demo.md)** · [Команды на одной странице (PDF)](docs/defense-commands.pdf)

[Архитектура](docs/final-architecture.md) · [Результаты проверок](docs/final-results.md) · [Сценарии](docs/final-checklist.md) · [Ротация TLS](docs/tls-rotation.md)

## Из чего состоит

27 сервисов (один одноразовый) в `docker-compose.yml`, 6 сегментов сети (`edge`, `app`, `data`, `mq`, `dbcluster`, `monitor`),
firewall между контейнерами (белый список из 31 правила — `firewall/rules.conf`).

| Контейнер | Роль | Технология |
|---|---|---|
| `frontend` | точка входа: HTTPS, статика, WAF и ограничение частоты запросов | nginx, ModSecurity, OWASP CRS, Lua |
| `haproxy` | round-robin и активная проверка API | HAProxy |
| `api-1..3` | REST API: вход, афиша, схема зала, удержание мест, брони, админка | Python, FastAPI |
| `worker` | подтверждает брони из очереди, выпускает код билета | Python, aio-pika |
| `notifier` | «отправляет» билет покупателю | Python, aio-pika |
| `pg1`, `pg2`, `etcd1..3` | PostgreSQL: мастер + синхронная реплика, автоматическое переключение | PostgreSQL 17, Patroni, etcd |
| `redis` | кэш, сессии, удержания мест, счётчики лимитов | Redis 7.4 |
| `rmq1..3`, `rmq-init` | брокер сообщений: кластер из 3 узлов, quorum-очереди | RabbitMQ 4.3 |
| `backup` | резервная копия БД каждые 6 часов | pg_dump |
| `prometheus`, `grafana` | сбор и визуализация метрик | 4 дашборда |
| `node-exporter`, `nginx-exporter`, `redis-exporter`, `pg1-exporter`, `pg2-exporter` | Linux, nginx, Redis, две БД | Prometheus exporters |
| `fluent-bit`, `splunk` | журналы, поиск и оповещения | Fluent Bit, Splunk Enterprise Trial |

## Установка

В составе стенда запускается Splunk Enterprise с явным принятием [условий Splunk](https://www.splunk.com/en_us/legal/splunk-general-terms.html).
Перед установкой убедитесь, что согласны с ними. Пробная лицензия рассчитана на 60 дней и 500 МБ индексации в сутки.
При переходе на Splunk Free автоматические оповещения недоступны. Все узлы работают на одном VPS.


Нужно: сервер с Ubuntu 24.04 (тестовый стенд 4 vCPU и 8 ГБ RAM), доступ root по SSH-ключу. Домен с A-записью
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
- Учётные данные администратора хранятся на сервере в `.env`. Войдите до начала показа экрана.
- Для админки нужен источник из `ADMIN_ALLOWED_NETWORKS` в `.env`. Подойдёт VPN с разрешённым выходным адресом
  или SSH-туннель. Для туннеля выполните `ssh -D 1080 -N <ssh-хост>`, затем настройте
  браузер с прокси `socks5://127.0.0.1:1080`.

## Доступ к мониторингу

В Windows выполните `powershell -File scripts/monitor-tunnel.ps1` для SSH-псевдонима hlsec.
В другом терминале можно открыть туннель напрямую.

```bash
ssh -N -L 3000:127.0.0.1:3000 -L 9090:127.0.0.1:9090 -L 8000:127.0.0.1:8000 hlsec
```

- Grafana — http://127.0.0.1:3000/dashboards
- Prometheus — http://127.0.0.1:9090/targets
- Splunk — http://127.0.0.1:8000/en-US/app/ticketrush/ticketrush
- Для Grafana и Splunk используется логин `admin`. Пароли находятся на сервере в `.env` в полях `GRAFANA_PASSWORD` и `SPLUNK_PASSWORD`.
- Запрос Splunk для проверки охвата — `index=main sourcetype=ticketrush | spath path=service output=svc | stats count by svc`.
- Системная служба `tickets-stream` читает журналы Docker и отобранные события хоста. Fluent Bit отправляет их в HEC. Внутренние журналы Splunk доступны в `index=_internal`.
- В Splunk откройте Activity → Triggered Alerts. В окне от 80 до 20 секунд назад проверяются события DOWN и 429. Уведомления появляются через 20–80 секунд плюс задержка обработки. Включено отслеживание в интерфейсе, внешняя отправка не настроена.
- Миграция `db/access.sql` добавляет роли и блокировку. Управление доступно администратору из доверенной сети. Права роли читаются из PostgreSQL, смена роли или блокировка отзывают сессии.

## Проверки и демонстрация сценариев

Запускаются на сервере из `/opt/tickets`. Сценарии отказов действительно роняют узлы — не запускайте
их на системе с реальными пользователями.

| Команда | Что показывает |
|---|---|
| `curl https://<домен>/api/hello` | микросервис-заглушка, ответы по очереди от трёх API |
| `bash firewall/fw.sh show` | все правила firewall и счётчики пакетов |
| `bash firewall/test.sh` | разрешённые соединения проходят, запрещённые — нет (30 проверок) |
| `bash scripts/demo/firewall-break.sh` | запрет нужного правила → ошибки, затем восстановление |
| `bash scripts/demo/pg-failover.sh` | отказ мастера PostgreSQL → переключение на реплику |
| `bash scripts/demo/mq-failover.sh` | отказ узла RabbitMQ → сообщения не теряются |
| `bash scripts/demo/restore-check.sh` | резервная копия и восстановление в отдельную базу |
| `bash scripts/demo/crash-restart.sh api-1` | падение процесса одной реплики API → автоматический перезапуск |
| `bash scripts/demo/access-tls.sh` | сертификат, HSTS, проверка IP-ACL с модельными адресами |
| `bash scripts/demo/monitor-check.sh` | сводка Prometheus и Splunk |
| `bash scripts/demo/balance.sh` | распределение 9 запросов |
| `bash scripts/demo/ha-api.sh` | отключение api-3 на 25 секунд, работа оставшихся реплик и восстановление |
| `bash scripts/demo/rbac-check.sh` | выдача прав, отказ в доступе, блокировка |
| `bash scripts/demo/waf.sh` | запрет PATCH и text/plain, затем профиль strict (10 запросов за 60 секунд с IP). На время переключения nginx перезапускается, в конце возвращается normal |
| `python3 scripts/demo/check-dashboards.py` | проверка выражений Grafana после нескольких сборов метрик и создания брони |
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
