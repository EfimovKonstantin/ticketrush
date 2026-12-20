#!/usr/bin/env python3
"""Check Grafana panel queries against the local Prometheus server."""

import json
from http.client import HTTPException
from pathlib import Path
from urllib.error import HTTPError
from urllib.parse import urlencode
from urllib.request import urlopen


DASHBOARDS = Path(__file__).resolve().parents[2] / "infra/grafana/dashboards"
QUERY_URL = "http://127.0.0.1:9090/api/v1/query"


def panels(node):
    for panel in node.get("panels", []):
        yield panel
        yield from panels(panel)


def series_count(expr):
    body = urlencode({"query": expr.replace("$__rate_interval", "5m")}).encode()
    try:
        with urlopen(QUERY_URL, data=body, timeout=15) as response:
            reply = json.load(response)
    except HTTPError as exc:
        with exc:
            detail = exc.read().decode("utf-8", errors="replace")
        raise ValueError(f"{exc} {detail.strip()}") from exc

    if reply["status"] != "success":
        raise ValueError(reply.get("error", reply))
    data = reply["data"]
    if data["resultType"] not in ("vector", "matrix"):
        raise ValueError(f"Expected series, got {data['resultType']}")
    if not isinstance(data["result"], list):
        raise ValueError("Invalid Prometheus result")
    return len(data["result"])


def main():
    files = sorted(DASHBOARDS.glob("*.json"))
    queries = checked = empty = errors = total = 0
    for path in files:
        try:
            dashboard = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as exc:
            print(f"ERROR {path.name}: {exc}")
            errors += 1
            continue

        for panel in panels(dashboard):
            targets = [t for t in panel.get("targets", []) if "expr" in t]
            if not targets:
                continue
            checked += 1
            label = f"{path.name} / {panel.get('title', panel.get('id'))}"
            counts = []
            for index, target in enumerate(targets, 1):
                queries += 1
                try:
                    counts.append(series_count(target["expr"]))
                except (OSError, HTTPException, ValueError, KeyError, TypeError, AttributeError) as exc:
                    print(f"ERROR {label} [{target.get('refId', index)}]: {exc}")
                    errors += 1
            total += sum(counts)
            if len(counts) == len(targets) and not any(counts):
                print(f"EMPTY {label}: 0 series")
                empty += 1

    if not queries:
        print(f"ERROR No panel expressions found in {DASHBOARDS}")
        errors += 1
    print(f"TOTAL dashboards={len(files)} panels={checked} queries={queries} "
          f"series={total} empty={empty} errors={errors}")
    return int(bool(errors or empty))


if __name__ == "__main__":
    raise SystemExit(main())
