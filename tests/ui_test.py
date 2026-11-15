"""Сквозной UI-тест в настоящем браузере (Chromium через Playwright) + скриншоты.

Запуск на сервере: bash tests/run_ui_test.sh
Сценарий:
  1. афиша;
  2. второй покупатель (Борис) удерживает 2 места через API;
  3. Анна выбирает 3 места на схеме зала (места Бориса видны как "выбирает другой покупатель");
  4. Анна бронирует — статус PENDING сменяется на CONFIRMED с кодом билета;
  5. администратор видит панель состояния системы;
  6. администратор видит на афише плашку X-Cache: HIT (покупателям она не показывается);
  7. хранимый XSS: событие с <script> и <img onerror> в названии показывается как текст, код не выполняется.
Любая JS-ошибка в консоли браузера — провал теста.
"""
import os
import sys

from playwright.sync_api import expect, sync_playwright

BASE = os.getenv("BASE_URL", "https://10.10.1.10:8443")
OUT = "/out"
ADMIN_EMAIL = os.environ["ADMIN_EMAIL"]
ADMIN_PASSWORD = os.environ["ADMIN_PASSWORD"]
PASSWORD = os.environ["UI_TEST_PASSWORD"]   # тестовые покупатели: пароль только в .env на сервере
errors: list[str] = []


def watch(page, name):
    page.on("console", lambda m: errors.append(f"[{name}] console.{m.type}: {m.text}") if m.type == "error" else None)
    page.on("pageerror", lambda e: errors.append(f"[{name}] page error: {e}"))


def api_login(ctx, email, password):
    r = ctx.request.post(f"{BASE}/api/auth/login", data={"email": email, "password": password})
    if r.status == 401:   # пользователя ещё нет
        r = ctx.request.post(f"{BASE}/api/auth/register", data={"email": email, "password": password})
    assert r.ok, f"auth {email}: {r.status} {r.text()}"


def ui_login(page, email, password, register=False):
    page.goto(f"{BASE}/#/{'register' if register else 'login'}")
    page.fill("input[type=email]", email)
    page.fill("input[type=password]", password)
    page.click("button[type=submit]")


def cancel_all_bookings(ctx):
    """Тест не копит брони: иначе покупатель упрётся в лимит «6 мест на событие»."""
    for b in ctx.request.get(f"{BASE}/api/bookings").json():
        if b["status"] in ("PENDING", "CONFIRMED"):
            ctx.request.delete(f"{BASE}/api/bookings/{b['id']}")


def free_seat(page, row, seat):
    return page.locator(f'button.seat[title="Ряд {row}, место {seat} — свободно"]')


with sync_playwright() as p:
    browser = p.chromium.launch()
    opts = dict(ignore_https_errors=True, viewport={"width": 1366, "height": 900},
                locale="ru-RU", timezone_id="Europe/Moscow")

    # --- 1. афиша
    anna_ctx = browser.new_context(**opts)
    page = anna_ctx.new_page()
    watch(page, "anna")
    page.goto(f"{BASE}/")
    expect(page.locator(".card").first).to_be_visible()
    page.reload()                                   # второй запрос — уже из кэша Redis (X-Cache: HIT)
    expect(page.locator(".card").first).to_be_visible()
    expect(page.locator(".page-head .badge")).to_have_count(0)   # служебная плашка кэша — только админу
    page.screenshot(path=f"{OUT}/01-afisha.png", full_page=True)
    print("ok: афиша")

    # --- 2. Борис удерживает два места через API
    boris_ctx = browser.new_context(**opts)
    api_login(boris_ctx, "ui-boris@example.com", PASSWORD)
    for seat in (8, 9):
        boris_ctx.request.post(f"{BASE}/api/events/1/holds", data={"row": 5, "seat": seat})
    print("ok: Борис удерживает ряд 5 места 8-9")

    # --- 3. Анна входит и выбирает места
    ui_login(page, "ui-anna@example.com", PASSWORD)
    page.wait_for_timeout(1000)
    if "ui-anna@example.com" not in page.locator("#nav").inner_text():   # первый запуск — регистрируемся
        ui_login(page, "ui-anna@example.com", PASSWORD, register=True)
    expect(page.locator("#nav")).to_contain_text("ui-anna@example.com")
    cancel_all_bookings(anna_ctx)                    # остатки прошлых прогонов
    page.goto(f"{BASE}/#/event/1")
    expect(page.locator("button.seat").first).to_be_visible()
    side = page.locator(".layout-2 > .panel:last-child")          # панель «Ваш выбор»
    expect(side).to_contain_text("Нажмите на свободное место")
    expect(side).not_to_contain_text("null")                      # пустые блоки не выводятся текстом
    chosen = 0
    for seat in range(5, 17):
        btn = free_seat(page, 6, seat)
        if btn.count():
            btn.click()
            chosen += 1
            expect(page.locator("button.seat.mine")).to_have_count(chosen)
        if chosen == 3:
            break
    page.wait_for_timeout(500)
    expect(side).not_to_contain_text("null")
    page.screenshot(path=f"{OUT}/02-seat-map.png", full_page=True)
    print("ok: схема зала, выбрано мест:", chosen)

    # --- 4. бронирование и асинхронное подтверждение воркером
    page.click("text=Забронировать")
    expect(page).to_have_url(f"{BASE}/#/bookings")
    expect(page.locator("tbody tr").first).to_be_visible()
    page.screenshot(path=f"{OUT}/03-booking-pending.png", full_page=True)
    expect(page.locator("tbody tr").first.locator(".badge")).to_have_text("Подтверждена", timeout=15000)
    page.screenshot(path=f"{OUT}/04-booking-confirmed.png", full_page=True)
    print("ok: бронь подтверждена воркером")

    # --- 5. администратор
    admin_ctx = browser.new_context(**opts)
    admin = admin_ctx.new_page()
    watch(admin, "admin")
    ui_login(admin, ADMIN_EMAIL, ADMIN_PASSWORD)
    expect(admin.locator("#nav")).to_contain_text("Админка")
    admin.goto(f"{BASE}/#/admin")
    expect(admin.locator(".status-item")).to_have_count(4)
    admin.wait_for_timeout(1500)
    admin.screenshot(path=f"{OUT}/05-admin.png", full_page=True)
    print("ok: админка")

    # --- 6. администратор видит, откуда пришла афиша (кэш прогрет на шаге 1 -> HIT)
    admin.goto(f"{BASE}/#/")
    expect(admin.locator(".page-head .badge")).to_contain_text("X-Cache")
    admin.reload()
    expect(admin.locator(".page-head .badge")).to_have_text("X-Cache: HIT — из Redis")
    admin.screenshot(path=f"{OUT}/06-afisha-cache-hit.png", full_page=True)
    print("ok: админ видит X-Cache: HIT")

    # --- 7. хранимый XSS: HTML/JS в названии события должен показываться как текст и не выполняться
    payload = "<script>alert('XSS')</script><img src=x onerror=alert(1)>"
    r = admin_ctx.request.post(f"{BASE}/api/admin/events", data={
        "title": f"Концерт {payload}", "venue": "Зал'); DROP TABLE events; --",
        "starts_at": "2027-06-01T19:00:00+03:00", "price_rub": 1, "rows": 1, "seats_per_row": 1})
    assert r.status == 201, f"create event: {r.status} {r.text()}"
    xss_event = r.json()["id"]
    fired = []
    page.on("dialog", lambda d: (fired.append(d.message), d.dismiss()))
    page.goto(f"{BASE}/#/")
    expect(page.locator(".card h3", has_text="<script>")).to_be_visible()   # тег виден как текст
    page.wait_for_timeout(1000)
    assert not fired, f"XSS выполнился: {fired}"
    assert page.locator("img[src='x']").count() == 0, "тег <img> попал в DOM"
    page.screenshot(path=f"{OUT}/07-xss-as-text.png", full_page=True)
    admin_ctx.request.delete(f"{BASE}/api/admin/events/{xss_event}")
    print("ok: XSS в названии события показан как текст и не выполнился")

    # убираем за собой: удержания Бориса и бронь Анны не должны мешать следующим прогонам и демонстрациям
    for seat in (8, 9):
        boris_ctx.request.delete(f"{BASE}/api/events/1/holds/5/{seat}")
    cancel_all_bookings(anna_ctx)
    browser.close()

if errors:
    print("\nJS ERRORS:")
    print("\n".join(errors))
    sys.exit(1)
print("\nUI test passed, screenshots in", OUT)
