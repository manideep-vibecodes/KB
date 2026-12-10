"""Manage the users who can log in to the web app.

    python -m server.users --file <users file> add <name> [--password-stdin]
    python -m server.users --file <users file> remove <name>
    python -m server.users --file <users file> list

`add` makes a random password and prints it once, unless --password-stdin is given.
Adding an existing name changes that user's password. The server picks up changes
without a restart. On the VM, use deployment/kb-user.sh instead.
"""
from __future__ import annotations

import argparse
import os
import secrets
import sys
from pathlib import Path

from server.auth import hash_password, read_users, valid_name


def _write(path: Path, users: dict) -> None:
    lines = ["# Knowledge base users: name:pbkdf2 hash. Edit with python -m server.users."]
    lines += [f"{name}:{stored}" for name, stored in sorted(users.items())]
    tmp = path.with_name(path.name + ".tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o640)
    with os.fdopen(fd, "w") as f:
        f.write("\n".join(lines) + "\n")
    if path.exists() and hasattr(os, "chown"):
        st = path.stat()   # keep the owner and group, so the service can still read it
        try:
            os.chown(tmp, st.st_uid, st.st_gid)
        except PermissionError:
            pass
    os.replace(tmp, path)


def main() -> int:
    ap = argparse.ArgumentParser(description="Manage knowledge base logins.")
    ap.add_argument("--file", required=True, help="the users file (KB_USERS_FILE)")
    sub = ap.add_subparsers(dest="cmd", required=True)
    add = sub.add_parser("add", help="add a user, or change a user's password")
    add.add_argument("name")
    add.add_argument("--password-stdin", action="store_true", help="read the password from standard input")
    rm = sub.add_parser("remove", help="remove a user")
    rm.add_argument("name")
    sub.add_parser("list", help="list user names")
    args = ap.parse_args()

    path = Path(args.file)
    users = read_users(path) if path.exists() else {}

    if args.cmd == "list":
        print("\n".join(sorted(users)) or "(no users)")
        return 0
    if not valid_name(args.name):
        print("Names may use a-z, 0-9, dot, dash and underscore (up to 64 characters).", file=sys.stderr)
        return 2
    if args.cmd == "remove":
        if users.pop(args.name, None) is None:
            print(f"No user named {args.name}.", file=sys.stderr)
            return 1
        _write(path, users)
        print(f"Removed {args.name}.")
        return 0

    if args.password_stdin:
        password = sys.stdin.readline().rstrip("\n")
        if len(password) < 12:
            print("Use at least 12 characters.", file=sys.stderr)
            return 2
        generated = False
    else:
        password = secrets.token_urlsafe(15)   # 20 characters
        generated = True
    existed = args.name in users
    users[args.name] = hash_password(password)
    _write(path, users)
    print(f"{'Changed the password of' if existed else 'Added'} {args.name}.")
    if generated:
        print(f"Password (shown once): {password}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
