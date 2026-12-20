#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
install -d -m 700 /var/lib/tickets-stream
cat >/etc/systemd/system/tickets-stream.service <<EOF
[Unit]
Description=TicketRush Docker and security events
After=docker.service
[Service]
ExecStart=/usr/bin/python3 -u $PWD/scripts/server/stream.py
Restart=always
RestartSec=5
UMask=0077
ProtectSystem=strict
ReadWritePaths=/var/lib/tickets-stream
NoNewPrivileges=yes
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable tickets-stream
systemctl restart tickets-stream
