#!/usr/bin/env python3
"""Provision and preflight the guest's separate Hermes webapp credentials."""

import getpass
import os
from pathlib import Path
import re
import secrets
import stat
import sys
import tempfile

from plugins.dashboard_auth.basic import hash_password, validate_password_hash


HOME = Path("/var/lib/hermes/.hermes")
AUTH_FILE = HOME / "webapp-auth.env"
PUBLIC_URL = "https://alphanix.tail6cb4.ts.net"
PREFIX = "HERMES_DASHBOARD_BASIC_AUTH_"
KEYS = (PREFIX + "USERNAME", PREFIX + "PASSWORD_HASH", PREFIX + "SECRET")
USERNAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\Z", re.ASCII)
HASH = re.compile(r"scrypt\$16384\$8\$1\$[A-Za-z0-9+/]{22}==\$[A-Za-z0-9+/]{43}=\Z", re.ASCII)
SECRET = re.compile(r"[0-9a-f]{64}\Z", re.ASCII)


def fail(message):
    raise ValueError(message)


def read_credentials():
    # Refuse symlinks, shared files, and permissions exposing credentials.
    fd = os.open(AUTH_FILE, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid()
                or stat.S_IMODE(info.st_mode) != 0o600 or info.st_nlink != 1):
            fail("webapp credentials must be a private 0600 regular file owned by the service user")
        raw = stream.read(4097)
    if len(raw) > 4096:
        fail("webapp credential file is too large")
    lines = raw.decode("ascii").splitlines()
    if len(lines) != len(KEYS):
        fail("malformed webapp credential file")
    values = {}
    for key, line in zip(KEYS, lines):
        if not line.startswith(key + "="):
            fail("malformed webapp credential file")
        values[key] = line[len(key) + 1:]
    if (not USERNAME.fullmatch(values[KEYS[0]])
            or not HASH.fullmatch(values[KEYS[1]])
            or not SECRET.fullmatch(values[KEYS[2]])
            or not validate_password_hash(values[KEYS[1]])):
        fail("malformed webapp credentials")
    return values


def provision():
    if not sys.stdin.isatty() or not sys.stderr.isatty():
        fail("provisioning requires an interactive terminal")
    if not HOME.is_dir() or HOME.is_symlink():
        fail("Hermes home is missing or is a symlink")
    # Keep the signing key on password rotation. An invalid existing file is
    # never silently replaced; remove it deliberately to reset all sessions.
    try:
        old = read_credentials()
    except FileNotFoundError:
        old = None
    username = input("Webapp username (letters, digits, . _ -): ").strip()
    if not USERNAME.fullmatch(username):
        fail("invalid username")
    password = getpass.getpass("Webapp password (at least 16 characters): ")
    if len(password) < 16:
        fail("password must contain at least 16 characters")
    if password != getpass.getpass("Confirm password: "):
        fail("passwords do not match")
    values = (username, hash_password(password), old[KEYS[2]] if old else secrets.token_hex(32))
    del password
    content = "".join(f"{key}={value}\n" for key, value in zip(KEYS, values))
    fd, temporary = tempfile.mkstemp(prefix=".webapp-auth-", dir=HOME)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="ascii") as stream:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, AUTH_FILE)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    print("Webapp credentials saved. Restart the guest hermes-agent service to apply them.")


def preflight():
    values = read_credentials()
    if any(os.environ.get(key) != value for key, value in values.items()):
        fail("service environment does not match the webapp credential file")
    if os.environ.get(PREFIX + "PASSWORD"):
        fail("plaintext webapp password environment override is forbidden")
    from gateway.webapp_listener import webapp_settings
    from hermes_cli.web_server_boundary import public_hosts_engage_gate, public_url_hosts
    from hermes_cli.plugins import discover_plugins
    from hermes_cli.dashboard_auth.registry import list_provider_entries

    settings = webapp_settings(HOME)
    if (not settings.enabled or settings.host != "127.0.0.1" or settings.port != 9120
            or settings.public_url != PUBLIC_URL or not public_hosts_engage_gate(public_url_hosts(PUBLIC_URL))):
        fail("webapp listener or public URL does not match the required gated configuration")
    discover_plugins()
    entries = list_provider_entries()
    if len(entries) != 1 or entries[0].name != "basic":
        fail("expected exactly the bundled basic dashboard authentication provider")
    provider = entries[0].provider
    source = Path(sys.modules[type(provider).__module__].__file__).resolve()
    bundled = (Path(os.environ["HERMES_BUNDLED_PLUGINS"]) / "dashboard_auth/basic/__init__.py").resolve()
    if (source != bundled or getattr(provider, "_username", None) != values[KEYS[0]]
            or getattr(provider, "_password_hash", None) != values[KEYS[1]]
            or not getattr(provider, "supports_password", False)):
        fail("registered basic provider does not match the bundled credential configuration")
    print("Hermes webapp authentication preflight passed.")


def main():
    if sys.argv[1:] == ["provision"]:
        provision()
    elif sys.argv[1:] == ["preflight"]:
        preflight()
    else:
        fail("usage: hermes-webapp-auth provision|preflight")


if __name__ == "__main__":
    try:
        main()
    except (OSError, UnicodeError, ValueError, KeyError) as exc:
        print(f"hermes-webapp-auth: {exc}", file=sys.stderr)
        sys.exit(1)