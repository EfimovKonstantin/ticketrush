"""Process-local Prometheus metrics for TicketRush."""

from bisect import bisect_left
from collections import Counter, defaultdict
from threading import Lock
from time import perf_counter

from fastapi import FastAPI, Response
from starlette.types import ASGIApp, Message, Receive, Scope, Send

_BOUNDS = (0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10)
_METHODS = {"GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "TRACE", "CONNECT"}
_lock = Lock()
_requests = Counter()
_events = Counter()
_sums = defaultdict(float)
_bins = defaultdict(lambda: [0] * (len(_BOUNDS) + 1))


def count(event: str) -> None:
    """Use fixed business event names only, without IDs or user input."""
    with _lock:
        _events[event] += 1


class _Telemetry:
    def __init__(self, app: ASGIApp):
        self.app = app

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http" or scope["path"] == "/metrics":
            await self.app(scope, receive, send)
            return

        status = 500

        async def capture(message: Message) -> None:
            nonlocal status
            if message["type"] == "http.response.start":
                status = message["status"]
            await send(message)

        start = perf_counter()
        try:
            await self.app(scope, receive, capture)
        finally:
            elapsed = perf_counter() - start
            method = scope["method"] if scope["method"] in _METHODS else "OTHER"
            path = getattr(scope.get("route"), "path", "unmatched")
            with _lock:
                _requests[method, path, status] += 1
                _sums[method, path] += elapsed
                _bins[method, path][bisect_left(_BOUNDS, elapsed)] += 1


def _escape(value: str) -> str:
    return value.replace("\\", "\\\\").replace("\n", "\\n").replace('"', '\\"')


def _metrics() -> Response:
    with _lock:
        requests = _requests.copy()
        events = _events.copy()
        durations = [(key, bins.copy(), _sums[key]) for key, bins in _bins.items()]

    lines = ["# TYPE http_requests_total counter"]
    errors = ["# TYPE http_errors_total counter"]
    for (method, path, status), total in requests.items():
        labels = f'method="{method}",path="{_escape(path)}",status="{status}"'
        lines.append(f"http_requests_total{{{labels}}} {total}")
        if status >= 400:
            errors.append(f"http_errors_total{{{labels}}} {total}")
    lines.extend(errors)

    name = "http_request_duration_seconds"
    lines.append(f"# TYPE {name} histogram")
    for (method, path), bins, seconds in durations:
        labels = f'method="{method}",path="{_escape(path)}"'
        cumulative = 0
        for bound, size in zip((*_BOUNDS, "+Inf"), bins):
            cumulative += size
            lines.append(f'{name}_bucket{{{labels},le="{bound}"}} {cumulative}')
        lines.append(f"{name}_sum{{{labels}}} {seconds}")
        lines.append(f"{name}_count{{{labels}}} {cumulative}")

    lines.append("# TYPE business_events_total counter")
    for event, total in events.items():
        lines.append(f'business_events_total{{event="{_escape(event)}"}} {total}')
    return Response("\n".join(lines) + "\n", media_type="text/plain; version=0.0.4; charset=utf-8")


def install(app: FastAPI) -> None:
    """Register middleware and the scrape endpoint before startup."""
    if getattr(app.state, "telemetry_installed", False):
        return
    app.add_middleware(_Telemetry)
    app.get("/metrics", include_in_schema=False)(_metrics)
    app.state.telemetry_installed = True
