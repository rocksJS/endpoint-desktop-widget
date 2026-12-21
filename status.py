#!/usr/bin/env python3
"""Check whether the user is signed in to OpenCode in the desktop app and in Chrome.

Prints a small ASCII-only JSON object for the desktop widget:
    {"app": true, "browser": true, "source": "localstorage", "email": "..."}
"""

import json
import os
import re
import shutil
import sqlite3
import sys
import tempfile
import time
import urllib.parse


VISITOR_COOKIES = {
    "oc_locale",
    "oc_vid",
    "oc_sid",
    "oc_attr",
    "__stripe_mid",
    "__stripe_sid",
}
AUTH_COOKIE_RE = re.compile(r"(session|token|auth|__secure-|__host-|opencode)", re.I)


def sqlite_uri(path):
    p = os.path.abspath(path).replace("\\", "/")
    return "file:///" + urllib.parse.quote(p) + "?mode=ro"


# --------------------------------------------------------------------------- app

def get_app_account():
    home = os.path.expanduser("~")
    candidates = []
    xdg = os.environ.get("XDG_DATA_HOME")
    if xdg:
        candidates.append(os.path.join(xdg, "opencode", "opencode.db"))
    candidates.append(os.path.join(home, ".local", "share", "opencode", "opencode.db"))
    local = os.environ.get("LOCALAPPDATA")
    if local:
        candidates.append(os.path.join(local, "opencode", "opencode.db"))

    db = next((c for c in candidates if os.path.exists(c)), None)
    if not db:
        return None

    try:
        con = sqlite3.connect(sqlite_uri(db), uri=True, timeout=1.5)
        rows = con.execute(
            "select label, value from credential where integration_id='opencode' and active=1"
        ).fetchall()
        con.close()
    except Exception:
        return None

    now_ms = int(time.time() * 1000)
    for label, value in rows:
        try:
            data = json.loads(value)
        except Exception:
            continue
        if not isinstance(data, dict) or data.get("type") != "oauth":
            continue
        expires = data.get("expires")
        refresh = data.get("refresh")
        if isinstance(expires, (int, float)) and expires < now_ms and not refresh:
            continue
        meta = data.get("metadata") if isinstance(data.get("metadata"), dict) else {}
        return {
            "email": meta.get("email") or (label if "@" in label else None),
            "org": meta.get("orgID"),
            "account": meta.get("accountID"),
        }
    return None


# ----------------------------------------------------------------------- browser

def chrome_user_data():
    local = os.environ.get("LOCALAPPDATA")
    if not local:
        return None
    root = os.path.join(local, "Google", "Chrome", "User Data")
    return root if os.path.isdir(root) else None


def chrome_profiles(root):
    for name in sorted(os.listdir(root)):
        if name != "Default" and not name.startswith("Profile "):
            continue
        profile_dir = os.path.join(root, name)
        cookies = os.path.join(profile_dir, "Network", "Cookies")
        if os.path.exists(cookies):
            yield name, profile_dir, cookies


def cookie_is_valid(expires_utc):
    if not expires_utc:
        return True  # session cookie
    # Chrome/Chrome epoch: microseconds since 1601-01-01.
    unix = expires_utc / 1_000_000.0 - 11644473600.0
    return unix > time.time() - 60


def read_cookies_db(cookies_path):
    """Return rows or None when the database is locked by a running Chrome."""
    tmp = tempfile.mkdtemp(prefix="ocw-")
    try:
        dst = os.path.join(tmp, "Cookies")
        try:
            shutil.copy2(cookies_path, dst)
        except Exception:
            # Chrome holds the cookie DB with an exclusive lock while running.
            return None
        for suffix in ("-wal", "-shm"):
            src = cookies_path + suffix
            if os.path.exists(src):
                try:
                    shutil.copy2(src, dst + suffix)
                except Exception:
                    pass
        con = sqlite3.connect(dst, timeout=1.0)
        rows = con.execute(
            "select host_key, name, expires_utc from cookies "
            "where host_key = 'opencode.ai' or host_key like '%.opencode.ai'"
        ).fetchall()
        con.close()
        return rows
    except Exception:
        return None
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def cookies_indicate_login(rows):
    for host, name, expires in rows:
        if name in VISITOR_COOKIES:
            continue
        if not AUTH_COOKIE_RE.search(name):
            continue
        if cookie_is_valid(expires):
            return True
    return False


def localstorage_needles(account):
    needles = [
        b"opencode-console.org-id",
        b"opencode-console.workspace-hint",
    ]
    if account:
        for raw in (account.get("org"), account.get("account")):
            if not raw:
                continue
            parts = [raw, raw.split("_", 1)[-1]]
            for part in parts:
                for n in (12, 16, 22):
                    if len(part) >= n:
                        needles.append(part[-n:].encode("ascii", "ignore"))
    # unique, non-empty, long enough to be meaningful
    seen = []
    for n in needles:
        if len(n) >= 10 and n not in seen:
            seen.append(n)
    return seen


def localstorage_indicates_login(profile_dir, account):
    ls_dir = os.path.join(profile_dir, "Local Storage", "leveldb")
    if not os.path.isdir(ls_dir):
        return False
    needles = localstorage_needles(account)
    try:
        for name in os.listdir(ls_dir):
            if not (name.endswith(".ldb") or name.endswith(".log")):
                continue
            path = os.path.join(ls_dir, name)
            try:
                with open(path, "rb") as fh:
                    data = fh.read()
            except Exception:
                continue
            if b"opencode" not in data:
                continue
            if any(n in data for n in needles):
                return True
    except Exception:
        return False
    return False


def get_browser_status(account):
    root = chrome_user_data()
    if not root:
        return False, "no-chrome"

    found_needle = False
    for name, profile_dir, cookies_path in chrome_profiles(root):
        rows = read_cookies_db(cookies_path)
        if rows is not None:
            if cookies_indicate_login(rows):
                return True, "cookie"
        else:
            # Chrome keeps the cookie DB locked while running; fall back to its
            # Local Storage markers written for opencode.ai when signed in.
            if localstorage_indicates_login(profile_dir, account):
                return True, "localstorage"
            found_needle = True

    return False, ("localstorage-miss" if found_needle else "no-session")


def main():
    account = get_app_account()
    browser_ok, source = get_browser_status(account)
    out = {
        "app": bool(account),
        "browser": bool(browser_ok),
        "source": source,
        "email": account.get("email") if account else None,
    }
    sys.stdout.write(json.dumps(out, ensure_ascii=True))


if __name__ == "__main__":
    main()
