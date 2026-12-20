"""Capture local monitoring dashboards without interacting with setup prompts."""

import json
import os
import re
import sys
from pathlib import Path
from urllib.parse import urljoin, urlsplit

from playwright.sync_api import TimeoutError as PlaywrightTimeout, sync_playwright


def local_page(browser, origin):
    context = browser.new_context(
        viewport={"width": 1920, "height": 1400}, service_workers="block"
    )

    def restrict(route):
        if route.request.url.startswith(origin + "/"):
            route.continue_()
        else:
            route.abort()

    context.route("**/*", restrict)
    context.route_web_socket("**/*", lambda socket: socket.close())
    page = context.new_page()
    page.set_default_timeout(45000)
    return page


def login(page, url, password_key):
    page.goto(url, wait_until="domcontentloaded")
    username = page.locator('input[name="user"], input[name="username"], #username')
    password = page.locator('input[type="password"]:visible')
    username.fill("admin")
    password.fill(os.environ.pop(password_key))
    password.press("Enter")
    page.wait_for_url(lambda u: "/login" not in urlsplit(u).path)
    if "password" in urlsplit(page.url).path.lower():
        raise RuntimeError("Password change required")


def capture(page, name):
    # Allow asynchronous queries to finish even on pages with periodic polling.
    page.wait_for_timeout(2000)
    try:
        page.wait_for_load_state("networkidle", timeout=10000)
    except PlaywrightTimeout:
        pass
    if page.locator('input[type="password"]:visible').count():
        raise RuntimeError("Unexpected password prompt")
    page.screenshot(path=f"/out/{name}.png", full_page=True, animations="disabled")
    print(f"Saved {name}.png", flush=True)


def grafana(browser):
    origin = "http://localhost:3000"
    page = local_page(browser, origin)
    login(page, origin + "/login", "GRAFANA_PASSWORD")
    files = sorted(Path("/dashboards").glob("*.json"))
    if len(files) != 4:
        raise ValueError("Expected four dashboards")
    seen = set()
    for path in files:
        dashboard = json.loads(path.read_text(encoding="utf-8"))
        uid = dashboard["uid"]
        if not re.fullmatch(r"[\w-]+", uid) or uid in seen:
            raise ValueError("Invalid or duplicate dashboard UID")
        seen.add(uid)
        panels = [p for p in dashboard["panels"] if p["type"] != "row"]
        # Grafana scrolls inside the app and renders offscreen panels lazily.
        rows = max(p["gridPos"]["y"] + p["gridPos"]["h"] for p in panels)
        page.set_viewport_size({"width": 1920, "height": 220 + rows * 40})
        page.goto(f"{origin}/d/{uid}/{uid}?kiosk&from=now-30m&to=now", wait_until="domcontentloaded")
        for panel in panels:
            page.get_by_text(panel["title"], exact=True).first.wait_for()
        capture(page, "grafana-" + uid)
    page.context.close()


def splunk(browser):
    origin = "http://localhost:8000"
    page = local_page(browser, origin)
    login(page, origin + "/en-US/account/login", "SPLUNK_PASSWORD")
    page.goto(origin + "/en-US/app/ticketrush/ticketrush", wait_until="domcontentloaded")
    page.get_by_text("TicketRush Operations", exact=True).first.wait_for()
    page.get_by_text("WAF events by service", exact=True).first.wait_for()
    page.locator(".dashboard-panel").nth(4).wait_for()
    page.locator(".dashboard-panel svg, .dashboard-panel .msg").first.wait_for()
    capture(page, "splunk-ticketrush")

    # Follow the link supplied by Splunk Web for this version and app.
    page.get_by_text("Activity", exact=True).first.click()
    link = page.locator("a:visible").filter(has_text=re.compile(r"^\s*Triggered Alerts\s*$"))
    target = urljoin(page.url, link.get_attribute("href"))
    if not target.startswith(origin + "/"):
        raise ValueError("Unexpected alerts origin")
    page.goto(target, wait_until="domcontentloaded")
    page.locator("h1, h2, [role=heading]").filter(has_text="Triggered Alerts").first.wait_for()
    capture(page, "splunk-triggered-alerts")
    page.context.close()


def main():
    with sync_playwright() as playwright:
        browser = playwright.chromium.launch(
            headless=True,
            # Cover redirects too, since Playwright routes only the first hop.
            args=[
                "--disable-background-networking",
                "--proxy-server=http://blocked.invalid:1",
                "--proxy-bypass-list=<-loopback>;http://localhost:3000;http://localhost:8000",
                "--host-resolver-rules=MAP localhost 127.0.0.1, MAP * ~NOTFOUND",
            ],
        )
        for service in (grafana, splunk):
            print(f"Opening {service.__name__}", flush=True)
            service(browser)
        browser.close()


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        # Playwright call logs can include the value passed to fill().
        sys.exit(f"Monitoring capture failed ({type(error).__name__})")
