#!/usr/bin/env bash
# Отрисовка вывода сценариев (evidence/*.txt) в PNG для презентации.
# Запускается на сервере после capture-evidence.sh:
#   bash scripts/demo/render-evidence.sh   →  evidence/png/*.png
# В образе Playwright нет Python-пакета, он ставится закреплённой версией (как в tests/run_ui_test.sh).
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p evidence/png
docker run --rm \
  -v "$PWD/evidence":/evidence -v "$PWD/scripts/demo/render_evidence.py":/render.py:ro \
  mcr.microsoft.com/playwright/python:v1.65.1-noble@sha256:0ab41a37431309d72b7a26f40ef1fdb464a62740196b2143965a2f59dc090409 \
  bash -c "pip install -q --root-user-action=ignore playwright==1.65.1 >/dev/null 2>&1; python /render.py /evidence /evidence/png"
