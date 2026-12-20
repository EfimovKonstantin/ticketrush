#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"
step "HTTP redirect, TLS, HSTS"
curl -sSI "http://$DOMAIN/" | grep -Ei '^HTTP|^location:'
curl -fsSI "https://$DOMAIN/" | grep -Ei '^HTTP|^strict-transport-security:'
openssl s_client -connect "$DOMAIN:443" -servername "$DOMAIN" -verify_hostname "$DOMAIN" -verify_return_error </dev/null 2>/dev/null | openssl x509 -noout -dates -issuer -subject
step "ACL: identical administrative identity, simulated source addresses in the running API image"
docker exec -i api-1 python - <<'PY'
import asyncio
from unittest.mock import AsyncMock, patch
from fastapi import Request, HTTPException
from app import security
async def check():
    admin=security.CurrentUser(0,"test@example.com","admin","test",["status.read"])
    for ip,expected in [("10.10.1.99",200),("192.0.2.1",403)]:
        request=Request({"type":"http","client":(ip,443)})
        try:
            with patch.object(security,"audit",new=AsyncMock()):
                await security.status_user(request,admin)
            actual=200
        except HTTPException as error:
            actual=error.status_code
        print(ip,actual)
        assert expected==actual
asyncio.run(check())
PY
step "Two reads through public HTTPS"
for i in 1 2; do curl -fsS -D - -o /dev/null "https://$DOMAIN/api/events" | grep -iE '^HTTP|^x-cache:'; done
