"""Login for the web app: the browser's own username/password pop-up (HTTP Basic auth).

Turned on by setting KB_USERS_FILE to a users file made with `python -m server.users`.
With it unset, there is no login (local development) and everyone is the user "local".
If it is set but the file is missing, unreadable or empty, every request is refused.

Each line of the users file is `name:pbkdf2_sha256$<iterations>$<salt>$<hash>`.
The file is re-read when it changes, so adding a user needs no restart.

Basic auth sends the password with every request. Only use it over localhost, an SSH
tunnel or HTTPS, never plain HTTP across a network.
"""
from __future__ import annotations

import base64
import binascii
import hashlib
import hmac
import os
import secrets
import threading
import time
from pathlib import Path
from typing import Dict, Optional, Tuple

ITERATIONS = 600_000
REALM = "Knowledge base"
NAME_OK = set("abcdefghijklmnopqrstuvwxyz0123456789._-")
VERIFIED_FOR_S = 600     # a checked password is remembered this long, so each request isn't slow
FAILURE_DELAY_S = 1.0    # slows down password guessing


def hash_password(password: str, iterations: int = ITERATIONS) -> str:
    salt = secrets.token_bytes(16)
    digest = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, iterations)
    return "pbkdf2_sha256${}${}${}".format(
        iterations, base64.b64encode(salt).decode(), base64.b64encode(digest).decode())


def check_password(password: str, stored: str) -> bool:
    try:
        scheme, iterations, salt, digest = stored.split("$")
        if scheme != "pbkdf2_sha256":
            return False
        actual = hashlib.pbkdf2_hmac("sha256", password.encode(), base64.b64decode(salt), int(iterations))
        return hmac.compare_digest(actual, base64.b64decode(digest))
    except (ValueError, binascii.Error):
        return False


def valid_name(name: str) -> bool:
    return 0 < len(name) <= 64 and set(name) <= NAME_OK


def read_users(path: Path) -> Dict[str, str]:
    users: Dict[str, str] = {}
    for line in path.read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#") and ":" in line:
            name, stored = line.split(":", 1)
            users[name] = stored
    return users


class Authenticator:
    def __init__(self, users_file: Optional[str]) -> None:
        self.path = Path(users_file) if users_file else None
        self._lock = threading.Lock()
        self._users: Dict[str, str] = {}
        self._mtime: Optional[float] = None
        self._verified: Dict[str, float] = {}   # sha256(name:password) -> expiry

    @property
    def enabled(self) -> bool:
        return self.path is not None

    def _current_users(self) -> Dict[str, str]:
        if self.path is None:   # login off: there are no users to read
            return {}
        try:
            mtime = self.path.stat().st_mtime
        except OSError:
            return {}
        with self._lock:
            if mtime != self._mtime:
                try:
                    self._users = read_users(self.path)
                    self._mtime = mtime
                except OSError:   # try again on the next request
                    self._users = {}
                    self._mtime = None
                self._verified.clear()   # a changed file may have removed users or passwords
            return self._users

    def configured(self) -> bool:
        return bool(self._current_users())

    def check(self, header: Optional[str]) -> Tuple[Optional[str], bool]:
        """Return (user name or None, whether a wrong password was given)."""
        users = self._current_users()
        if not header or not header.lower().startswith("basic "):
            return None, False
        try:
            name, password = base64.b64decode(header[6:].strip()).decode("utf-8").split(":", 1)
        except (ValueError, UnicodeDecodeError, binascii.Error):
            return None, True
        stored = users.get(name)
        if stored is None:
            return None, True
        key = hashlib.sha256(f"{name}:{password}:{stored}".encode()).hexdigest()
        now = time.monotonic()
        with self._lock:
            if self._verified.get(key, 0) > now:
                return name, False
        if not check_password(password, stored):
            return None, True
        with self._lock:
            self._verified[key] = now + VERIFIED_FOR_S
        return name, False


authenticator = Authenticator(os.environ.get("KB_USERS_FILE") or None)
