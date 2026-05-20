#!/usr/bin/env python3
"""SMTP -> MailHog check for local/docker-compose testing."""
from __future__ import annotations

import json
import os
import socket
import sys
import time
import urllib.request

MADDY_HOST = os.environ.get("MADDY_HOST", "maddy")
SMTP_PORT = int(os.environ.get("SMTP_PORT", "2525"))
MAILHOG_API = os.environ.get("MAILHOG_API", "http://mailhog:8025/api/v2/messages")
SUBJECT = os.environ.get("VERIFY_SUBJECT", "maddy-local-verify")


def wait_tcp(host: str, port: int, timeout_s: float = 90.0) -> None:
    deadline = time.monotonic() + timeout_s
    last_err: Exception | None = None
    while time.monotonic() < deadline:
        try:
            with socket.create_connection((host, port), timeout=5):
                return
        except OSError as exc:
            last_err = exc
            time.sleep(1.5)
    raise TimeoutError(f"{host}:{port} not reachable: {last_err}")


def send_mail() -> None:
    import smtplib
    from email.message import EmailMessage

    wait_tcp(MADDY_HOST, SMTP_PORT)
    msg = EmailMessage()
    msg["Subject"] = SUBJECT
    msg["From"] = "local-verify@bleater.local"
    msg["To"] = "user@bleater.local"
    msg.set_content("local compose verify")
    with smtplib.SMTP(MADDY_HOST, SMTP_PORT, timeout=30) as s:
        s.send_message(msg)


def mailhog_has_message() -> bool:
    with urllib.request.urlopen(MAILHOG_API, timeout=10) as resp:
        data = json.load(resp)
    for item in data.get("items", []):
        if SUBJECT in json.dumps(item, ensure_ascii=False):
            return True
    return False


def main() -> int:
    print(f"SMTP {MADDY_HOST}:{SMTP_PORT} -> MailHog API …")
    send_mail()
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline:
        if mailhog_has_message():
            print(f"OK: MailHog saw subject {SUBJECT!r}")
            return 0
        time.sleep(2)
    print("FAIL: message not in MailHog", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
