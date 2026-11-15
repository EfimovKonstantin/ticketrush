#!/usr/bin/env bash
# Запуск UI-теста в контейнере Playwright (Chromium) внутри сети edge
# с IP тестового стенда 10.10.1.99 (nginx не ограничивает его частоту запросов).
# Скриншоты сохраняются в /opt/tickets/screenshots.
set -euo pipefail
cd "$(dirname "$0")/.."
# пароль тестовых покупателей хранится только в .env на сервере
grep -q '^UI_TEST_PASSWORD=' .env || echo "UI_TEST_PASSWORD=$(openssl rand -hex 12)" >> .env
set -a; . ./.env; set +a
mkdir -p screenshots
docker run --rm --network tickets_edge --ip 10.10.1.99 \
  -e ADMIN_EMAIL -e ADMIN_PASSWORD -e UI_TEST_PASSWORD \
  -v "$PWD/tests":/tests:ro -v "$PWD/screenshots":/out \
  mcr.microsoft.com/playwright/python:v1.65.1-noble@sha256:0ab41a37431309d72b7a26f40ef1fdb464a62740196b2143965a2f59dc090409 \
  bash -c "pip install -q --root-user-action=ignore playwright==1.65.1 >/dev/null 2>&1; python /tests/ui_test.py"
