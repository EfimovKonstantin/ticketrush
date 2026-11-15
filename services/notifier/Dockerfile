# образ закреплён по дайджесту: тег можно перезаписать в реестре, содержимое по sha256 — нет
FROM python:3.13.18-slim-trixie@sha256:e48f59cdba69a3cbd9ed2cf0f348d90d45a8d350d98134cf1070bc106ee9ed90
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PIP_NO_CACHE_DIR=1 PIP_DISABLE_PIP_VERSION_CHECK=1
WORKDIR /srv
COPY requirements.txt .
# все зависимости (включая транзитивные) закреплены по версиям и sha256 (pip-compile --generate-hashes):
# подменённый пакет pip не установит
RUN pip install --no-cache-dir --require-hashes -r requirements.txt
COPY notifier.py .
RUN useradd --system --uid 10001 --no-create-home --shell /usr/sbin/nologin app
USER 10001
CMD ["python", "notifier.py"]
