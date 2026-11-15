"""Рендерит вывод сценариев (evidence/*.txt, с цветами терминала) в PNG «окно терминала».

Запуск: bash scripts/demo/render-evidence.sh  (в контейнере Playwright, без сети)
Каждый PNG — это настоящий вывод команд на сервере, снятый scripts/demo/capture-evidence.sh;
здесь он только отрисовывается (цвета, моноширинный шрифт, заголовок окна).
"""
import html
import pathlib
import re
import sys

from playwright.sync_api import sync_playwright

SRC = pathlib.Path(sys.argv[1])
DST = pathlib.Path(sys.argv[2])
DST.mkdir(parents=True, exist_ok=True)

TITLES = {
    "2.1-hello": "2.1 · Микросервис hello-world (ответы чередуются: api-1 / api-2)",
    "2.2-services": "2.2 · Отдельные сервисы: frontend, api, worker, notifier, БД, кэш, брокер",
    "2.3-compose": "2.3 · docker-compose.yml: сервисы и их сети",
    "2.3-deploy": "2.3 · Сборка и развёртывание одной командой (с ноутбука)",
    "2.4-db-cache-broker": "2.4 · Установлены PostgreSQL (Patroni), Redis, RabbitMQ (кластер)",
    "3.1-crud": "3.1 · INSERT / SELECT / UPDATE / DELETE через API + проверка в БД",
    "3.2-schema": "3.2 · SQL-файл схемы БД (db/schema.sql)",
    "3.3-cache": "3.3 · Кэш Redis: MISS → HIT",
    "3.4-broker": "3.4 · RabbitMQ: API публикует → worker потребляет → notifier",
    "4.1-segments": "4.1 · Сегменты сети",
    "4.2-firewall-rules": "4.2–4.3 · Firewall между контейнерами: все правила",
    "4.3-rules-conf": "4.3 · Все правила firewall (firewall/rules.conf): 14 разрешений, остальное запрещено",
    "4.4-firewall-test": "4.4 · Разрешённое проходит, запрещённое — нет",
    "4.5-firewall-break": "4.5 · Запрет легитимного правила worker → RabbitMQ: ошибки",
    "5.1-pg-failover": "5.1 · Отказ мастера PostgreSQL → переключение на standby",
    "5.2-mq-failover": "5.2 · Отказ узла RabbitMQ: сообщения не потеряны",
    "5.3-backup-restore": "5.3 · Резервное копирование и восстановление БД",
    "5.4-crash-restart": "5.4 · Сбой процесса → автоматический перезапуск",
    "sec-1-https": "Безопасность · HTTPS, сертификат Let's Encrypt, заголовки",
    "sec-2-auth": "Безопасность · Вход, cookie сессии, роли",
    "sec-3-input": "Безопасность · Валидация: mass assignment, SQL-инъекция",
    "sec-3b-password-policy": "Безопасность · Политика паролей (NIST 800-63B, zxcvbn)",
    "sec-10-injection": "Безопасность · Атаки-инъекции на каждый параметр API",
    "sec-11-sqlmap": "Безопасность · sqlmap: автоматический поиск SQL-инъекций",
    "sec-12-owasp-fixes": "Безопасность · Исправления по ревью OWASP Top 10: 24 атаки на живой системе",
    "sec-13-admin-outside": "Безопасность · Администрирование только из доверенной сети (проверка снаружи)",
    "sec-4-idor": "Безопасность · Чужая бронь недоступна (IDOR)",
    "sec-5-db-privileges": "Безопасность · Минимальные права в PostgreSQL, pg_hba",
    "sec-6-redis-rabbitmq-acl": "Безопасность · ACL Redis и права RabbitMQ",
    "sec-7-containers": "Безопасность · Усиление контейнеров; из сети данных нет выхода в интернет",
    "sec-8-host": "Безопасность · Сервер: ufw, SSH, открытые порты, секреты",
    "sec-9-bruteforce": "Безопасность · Перебор пароля → 429, журнал аудита",
    "hl-1-balance": "Нагрузка · Балансировка между api-1 и api-2",
    "hl-2-read": "Нагрузка · 200 пользователей смотрят афишу и схемы залов (k6)",
    "hl-3-stress": "Нагрузка · Стресс-тест: 100 пользователей без пауз, кэш включён",
    "hl-3b-stress-nocache": "Нагрузка · Тот же стресс-тест с выключенным кэшем",
    "hl-4-race": "Нагрузка · 15 покупателей одновременно жмут одно место",
    "hl-5-ratelimit": "Нагрузка · Флуд 200 запросов/с с одного IP → 429",
    "hl-6-resources": "Нагрузка · Потребление памяти и CPU",
}

# Вывод деплоя очень длинный (сборка образов) — на картинку берём только шаги и итог
KEEP = {
    "2.3-deploy": re.compile(r"^(\x1b\[[0-9;]*m)*(student@|==>| {4}\S|NAME|[a-z0-9-]+ +Up |Готово)"),
}

COLORS = {30: "#6e7681", 31: "#ff7b72", 32: "#7ee787", 33: "#e3b341", 34: "#79c0ff",
          35: "#d2a8ff", 36: "#56d4dd", 37: "#e6edf3", 90: "#8b949e"}
SGR = re.compile(r"\x1b\[([0-9;]*)m")
OTHER_ESC = re.compile(r"\x1b\[[0-9;?]*[A-Za-ln-z]")


def ansi_to_html(text: str) -> str:
    text = OTHER_ESC.sub("", text.replace("\r", ""))
    out, pos, fg, bold, opened = [], 0, None, False, False
    for m in SGR.finditer(text):
        out.append(html.escape(text[pos:m.start()]))
        pos = m.end()
        for code in [int(c) for c in m.group(1).split(";") if c] or [0]:
            if code == 0:
                fg, bold = None, False
            elif code == 1:
                bold = True
            elif code == 22:
                bold = False
            elif code == 39:
                fg = None
            elif code in COLORS:
                fg = COLORS[code]
        if opened:
            out.append("</span>")
            opened = False
        style = (f"color:{fg};" if fg else "") + ("font-weight:700;" if bold else "")
        if style:
            out.append(f'<span style="{style}">')
            opened = True
    out.append(html.escape(text[pos:]))
    if opened:
        out.append("</span>")
    return "".join(out)


PAGE = """<!doctype html><html><head><meta charset="utf-8"><style>
body {{ margin: 0; padding: 24px; background: #ffffff; }}
.win {{ background: #0d1117; border-radius: 10px; overflow: hidden; width: 1180px;
        box-shadow: 0 6px 24px rgba(0,0,0,.25); }}
.bar {{ background: #21262d; color: #c9d1d9; font: 600 15px "DejaVu Sans", sans-serif;
        padding: 10px 14px; display: flex; align-items: center; gap: 8px; }}
.dot {{ width: 12px; height: 12px; border-radius: 50%; display: inline-block; }}
.title {{ margin-left: 10px; }}
pre {{ margin: 0; padding: 16px 18px; color: #e6edf3; white-space: pre-wrap; word-break: break-all;
       font: 13.5px/1.42 "DejaVu Sans Mono", "Liberation Mono", monospace; }}
</style></head><body><div class="win"><div class="bar">
<span class="dot" style="background:#ff5f56"></span><span class="dot" style="background:#ffbd2e"></span>
<span class="dot" style="background:#27c93f"></span><span class="title">{title}</span></div>
<pre>{body}</pre></div></body></html>"""

# ---- версии для слайдов (png/slide/): длинный вывод сокращён до ключевых строк, чтобы на слайде
# текст оставался читаемым. Полный вывод — в основной картинке и в .txt.
def _plain(ln):
    return SGR.sub("", OTHER_ESC.sub("", ln))


def _is_prompt(ln):
    return _plain(ln).startswith(("root@ticketrush", "student@laptop"))


def keep(pattern, cap=None):
    """Строки-команды + строки, подходящие под шаблон; cap — не больше N строк одного вида (DROP)."""
    rx = re.compile(pattern)

    def f(lines):
        out, seen = [], 0
        for ln in lines:
            if _is_prompt(ln) or rx.search(_plain(ln)):
                if cap and cap[0] in _plain(ln):
                    seen += 1
                    if seen > cap[1]:
                        continue
                out.append(ln)
        return out
    return f


def first_command(fn):
    def f(lines):
        cut = [i for i, ln in enumerate(lines) if _is_prompt(ln)]
        return fn(lines[:cut[1]] if len(cut) > 1 else lines)
    return f


SLIDE = {
    "2.3-deploy": keep(r"^(==>| {4}сертификат|Готово)"),
    "2.4-db-cache-broker": keep(r"^[+|]|^PostgreSQL 17|^Redis server v|^rabbit@rmq\d: RabbitMQ|^Running Nodes"),
    "3.2-schema": keep(r"^CREATE TABLE|^ public \||booking_seats_pkey|FOREIGN KEY"),

    "4.5-firewall-break": first_command(keep(r"^==>|^    \S|rule '|DROP|CONFIRMED|consuming|lost|applied",
                                             cap=("DROP", 3))),
    "5.1-pg-failover": keep(r"^==>|^    \S|^\| (pg|Member)"),
    "5.2-mq-failover": keep(r"^==>|^    \S|^очередь|^работают|CONFIRMED", cap=("CONFIRMED", 2)),
    "sec-11-sqlmap": keep(r"^###|^==>|does not seem to be injectable|all tested parameters"),
    "sec-12-owasp-fixes": keep(r"^==>|^  (OK|FAIL)|^итого"),
    "hl-2-read": keep(r"THRESHOLDS|'p\(95\)<500'|'rate<0.01'|http_req_duration\.\.|http_req_failed\.\.|http_reqs\.\.|✓ (events|seats)"),
    "hl-4-race": keep(r"race for|count==|seat_conflict\.\.|seat_won\.\.|http_req_failed\.\."),
}


with sync_playwright() as p:
    browser = p.chromium.launch()
    page = browser.new_page(viewport={"width": 1228, "height": 400}, device_scale_factor=2)
    (DST / "slide").mkdir(exist_ok=True)
    for src in sorted(SRC.glob("*.txt")):
        lines = src.read_text(encoding="utf-8", errors="replace").rstrip("\n").split("\n")
        if src.stem in KEEP:
            lines = [ln for ln in lines if KEEP[src.stem].match(ln)]
        title = html.escape(TITLES.get(src.stem, src.stem))
        page.set_content(PAGE.format(title=title, body=ansi_to_html("\n".join(lines))))
        page.locator(".win").screenshot(path=str(DST / f"{src.stem}.png"))
        if src.stem in SLIDE:
            short = SLIDE[src.stem](src.read_text(encoding="utf-8", errors="replace").rstrip("\n").split("\n"))
            page.set_content(PAGE.format(title=title, body=ansi_to_html("\n".join(short))))
            page.locator(".win").screenshot(path=str(DST / "slide" / f"{src.stem}.png"))
        print("ok:", src.stem)
    browser.close()
