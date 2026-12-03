#!/usr/bin/env python3
"""Validate the customer service URL supplied by the release operator."""
import os
import re
import sys
from urllib.parse import urlsplit


def public_origin(value):
    try:
        url = urlsplit(value)
        host = (url.hostname or "").lower()
        if (url.scheme != "https" or url.username is not None or url.password is not None
                or url.query or url.fragment or url.port not in (None, 443)
                or url.path not in ("", "/", "/account/v1", "/account/v1/")
                or not re.fullmatch(r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}", host)
                or any(word in host for word in ("staging", "placeholder"))
                or host.split(".")[-1] in ("test", "invalid", "localhost", "local", "example", "internal")
                or any(host == name or host.endswith("." + name) for name in ("example.com", "example.org", "example.net"))):
            return False
        return True
    except ValueError:
        return False


if __name__ == "__main__":
    if not public_origin(os.environ.get("HALLE_ACCOUNT_ORIGIN", "")):
        raise SystemExit("Customer builds require the public production HTTPS service in HALLE_ACCOUNT_ORIGIN.")
    if os.environ.get("ALLOW_PACKAGED_ACCOUNT_ORIGIN") != "1":
        raise SystemExit("Confirm the production service with ALLOW_PACKAGED_ACCOUNT_ORIGIN=1 before packaging.")
    if sys.argv[1:] == ["mac"] and not re.fullmatch(r"[A-Za-z0-9._-]+\.apps\.googleusercontent\.com",
                                                    os.environ.get("HALLE_GOOGLE_DESKTOP_CLIENT_ID", "")):
        raise SystemExit("Set the public HALLE_GOOGLE_DESKTOP_CLIENT_ID for customer Mac builds.")
