# TicketRush — показ за 10 минут

## До начала

- Из корня `project` в Git Bash выполните `bash scripts/deploy.sh hlsec` на подготовленном стенде. Оставьте вывод сборки. Во время защиты покажите его, чтобы не ждать запуска сервисов. Скройте служебные адреса, не открывайте `.env`.
- В отдельном PowerShell из `project` запустите `.\scripts\monitor-tunnel.ps1`. Оставьте SSH-туннель открытым. В другом окне выполните `ssh hlsec`, затем `cd /opt/tickets`. Все команды ниже выполняются там.
- Откройте [афишу](https://ticketrush.mooo.com/) под покупателем, выберите событие со свободными местами. Подготовьте вкладки [Prometheus Targets](http://localhost:9090/targets), [Grafana](http://localhost:3000) и [Splunk](http://localhost:8000). Заранее войдите, проверьте статус Trial в Settings → Licensing.
- В редакторе откройте `docker-compose.yml`, `scripts/deploy.sh`, `scripts/server/up.sh`, `db/schema.sql`, `docs/final-architecture.md`, `firewall/rules.conf` и локальные протоколы из docs/evidence-final. Подготовьте в Grafana панели API и HAProxy, в Splunk — TicketRush и Triggered Alerts.

Сценарии balance, ha-api, rbac-check и waf выполняются на VPS. Они направляют домен на локальный порт 443 через curl --resolve, чтобы не зависеть от внешнего DNS. Проверка сертификата, WAF и балансировщик остаются в цепочке. Доступность из интернета показывайте отдельно в браузере.

## Ход показа

**0:00–0:30 · 1. Задача.** На афише объясните, как два покупателя могут выбрать одно место. Покажите, где покупатель видит удержание места и где затем найдёт билет.

**0:30–1:30 · 2. Сборка и деплой.** Покажите команду и вывод из подготовки. Скрипт передаёт архив исходников без `.env`, сертификатов и резервных копий в `/opt/tickets`. На сервере `up.sh` применяет firewall, выполняет `docker compose build` и `docker compose up -d --remove-orphans`, проверяет готовность и запускает настройку TLS. Сверьте состояние сервисов и имя ответившего API.

```bash
docker compose ps -a
curl -fsS https://ticketrush.mooo.com/api/hello
```

**1:30–3:00 · 3. Бронирование.** Выберите место → «Забронировать» → «Мои брони». Нажмите «Обновить брони» и покажите подтверждение и код билета. Redis удерживает место, PostgreSQL фиксирует бронь, worker получает задачу через RabbitMQ. Если статус PENDING уже сменился на CONFIRMED, откройте журнал очереди из `docker logs --tail 10 worker`. Свяжите схему с CRUD одного события из `scripts/demo/rbac-check.sh` и покажите чтение в Redis из `scripts/demo/access-tls.sh`.

**3:00–3:50 · 4. Сети.** Сопоставьте сегменты с правилами. Запустите `bash firewall/test.sh`, укажите по одному разрешённому и запрещённому соединению. Ошибку и восстановление связи покажите по протоколу (`evidence-final/firewall-break.txt`).

**3:50–4:50 · 5. Отказоустойчивость.** Оставьте кластеры работающими. В прошлых прогонах Patroni (`evidence-final/pg-failover.txt`) и RabbitMQ (`evidence-final/mq-failover.txt`) укажите лидеров до и после отказа, найдите успешную запись и доставку после переключения. Покажите контрольную выборку после восстановления (`evidence-final/restore-check.txt`). Для вопросов о SLO, MTTR и MTBF откройте [результаты](final-results.md).

**4:50–5:40 · 6. Балансировка.** Выполните `bash scripts/demo/balance.sh`. Сравните имена api-1, api-2 и api-3 в ответах через HAProxy. Откройте отчёт k6 (`evidence-final/read.txt`), покажите задержки и ошибки. Команда повторного прогона — `bash loadtest/run.sh read.js`. Завершите нагрузку до проверки WAF.

**5:40–6:50 · 7. RBAC и доступ.** Запустите `bash scripts/demo/rbac-check.sh`. Скрипт создаёт роль с существующим правом `events.write`, назначает её новому пользователю, проверяет отказ 403 на `/api/status`, затем блокирует пользователя и проверяет старую сессию и повторный вход. Роль и заблокированная учётная запись остаются. Покажите проверку ACL и HTTPS (`evidence-final/access-tls.txt`) с двумя модельными IP в работающем контейнере и [замену сертификатов](tls-rotation.md).

**6:50–8:00 · 8. WAF.** Приостановите действия на сайте. Выполните `bash scripts/demo/waf.sh`. Сравните ожидаемые и фактические коды. Обычный GET должен вернуть 200, запрещённый метод и неверный тип тела — 403 (ModSecurity, правила 11002 и 11003 в `services/frontend/waf.conf`). Скрипт пересоздаёт frontend в режиме strict, затем возвращает normal при выходе. В strict лимит nginx/Lua допускает 10 запросов с IP за минуту, одиннадцатый получает 429. SQL-инъекции и XSS этот скрипт не проверяет.

**8:00–9:00 · 9. Метрики.** В Prometheus покажите состояние целей API, Linux, PostgreSQL, Redis, HAProxy и nginx. В Grafana откройте *TicketRush · API RED & Business Events*, выберите интервал показа и сопоставьте частоту запросов по репликам с графиком длительности.

**9:00–10:00 · 10. Splunk Trial.** Покажите лицензию, сервисы сбора в Compose и число событий по источникам за интервал показа. В Search выполните

```spl
index=main sourcetype=ticketrush | spath path=service output=svc | stats count by svc
```

В Triggered Alerts сопоставьте время *Warning - HTTP rate limit (429)* с шагом 8. Правила из `infra/splunk/default/savedsearches.conf` проверяют минутное окно с задержкой в 20 секунд. Для *Critical - API replica offline* покажите сохранённое срабатывание, если есть, либо условие DOWN от сервиса health. Если уведомления ещё нет, покажите событие и отдельно правило.
