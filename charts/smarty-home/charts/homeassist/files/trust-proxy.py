"""Trust the reverse proxy in Home Assistant's HTTP settings (trustProxy).

Home Assistant 2026.8+ keeps its HTTP settings in /config/.storage/http
(Settings > System > Network > HTTP server) and answers HTTP 400 to every
request that carries X-Forwarded-For until "Trust X-Forwarded-For" is on and
the proxy is listed. Runs in the init container, before Home Assistant starts:
  - no store yet: write Home Assistant's default settings plus both keys, but
    only when this image's Home Assistant uses the store version written here;
  - settings with neither key (never set in the UI): add both, in the stable
    settings of a 2.x/3.x store or in a flat 1.x store (Home Assistant 2026.7
    and older), which Home Assistant migrates on start.
Anything else is left alone, including a pending change and a "trust off"
saved in the UI. TRUSTED_PROXY is the network to trust (global.podCIDR).
"""

import ast
from datetime import UTC, datetime
import importlib.util
import ipaddress
import json
import os

PATH = "/config/.storage/http"

# Home Assistant 2026.12's default HTTP settings, store version 3.2. Home
# Assistant reads the store without filling in missing keys, so all of them
# are needed.
VERSION = (3, 2)
NAMES = ("STORAGE_VERSION", "STORAGE_MINOR_VERSION")
DEFAULTS = {
    "server_port": 8123,
    "ssl_peer_certificate_remote": False,
    "cors_allowed_origins": ["https://cast.home-assistant.io"],
    "login_attempts_threshold": -1,
    "ip_ban_enabled": True,
    "ssl_profile": "intermediate_v6",
    "use_x_frame_options": True,
}


def log(msg):
    print(f"trust-proxy: {msg}", flush=True)


def image_version():
    """(STORAGE_VERSION, STORAGE_MINOR_VERSION) of this image's http store.

    Parsed from homeassistant/components/http/config.py, not imported, so
    no Home Assistant code runs here. None if the file or a value is missing.
    """
    spec = importlib.util.find_spec("homeassistant")
    if spec is None or not spec.submodule_search_locations:
        return None
    path = os.path.join(
        spec.submodule_search_locations[0], "components", "http", "config.py"
    )
    try:
        with open(path, encoding="utf-8") as f:
            tree = ast.parse(f.read())
    except (OSError, SyntaxError, ValueError):
        return None
    found = {}
    for node in tree.body:
        if isinstance(node, ast.AnnAssign):
            targets = [node.target]
        elif isinstance(node, ast.Assign):
            targets = node.targets
        else:
            continue
        for target in targets:
            if isinstance(target, ast.Name) and target.id in NAMES:
                try:
                    found[target.id] = ast.literal_eval(node.value)
                except ValueError:
                    pass
    version = tuple(found.get(name) for name in NAMES)
    return None if None in version else version


def write(store, owner=None):
    """Replace the store atomically: mode 0600, the old file's owner."""
    tmp = f"{PATH}.trust-proxy.tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            os.fchmod(f.fileno(), 0o600)
            if owner is not None:
                os.fchown(f.fileno(), owner.st_uid, owner.st_gid)
            json.dump(store, f, indent=2, ensure_ascii=False)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, PATH)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def new_store(trust, owner):
    """Write default settings plus trust, if the image reads this version."""
    version = image_version()
    if version != VERSION:
        found = "unknown" if version is None else "%s.%s" % version
        log(
            f"this image's HTTP store version is {found}, not "
            f"{VERSION[0]}.{VERSION[1]}; no settings written. Home Assistant "
            "writes its own on start: restart the pod once after that, or "
            "set them in the UI"
        )
        return
    stable = {
        **DEFAULTS,
        "created_at": datetime.now(UTC).isoformat(),
        "error": None,
        "error_message": None,
        **trust,
    }
    os.makedirs(os.path.dirname(PATH), exist_ok=True)
    # yaml_migration_done false, as on Home Assistant's own first start:
    # it then migrates an http: block in configuration.yaml, if any.
    write(
        {
            "version": VERSION[0],
            "minor_version": VERSION[1],
            "key": "http",
            "data": {
                "stable": stable,
                "pending": None,
                "yaml_migration_done": False,
            },
        },
        owner,
    )
    proxy = trust["trusted_proxies"][0]
    log(f"new HTTP settings trust X-Forwarded-For from {proxy}")


def main():
    try:
        proxy = os.environ.get("TRUSTED_PROXY", "")
        proxy = str(ipaddress.ip_network(proxy, strict=False))
    except ValueError as err:
        log(f"TRUSTED_PROXY: {err}; HTTP settings left alone")
        return
    trust = {"use_x_forwarded_for": True, "trusted_proxies": [proxy]}

    try:
        with open(PATH, encoding="utf-8") as f:
            owner = os.fstat(f.fileno())
            store = json.load(f)
    except FileNotFoundError:
        new_store(trust, None)
        return
    except ValueError as err:
        log(
            f"{PATH} is not valid JSON ({err}); left alone. Home Assistant "
            "sets it aside and writes defaults on start: restart the pod once "
            "after that"
        )
        return
    if store == {}:
        # Home Assistant treats an empty store as no store.
        new_store(trust, owner)
        return

    data = store.get("data") if isinstance(store, dict) else None
    version = store.get("version") if isinstance(store, dict) else None
    pending = None
    if version == 1 and isinstance(data, dict) and "stable" not in data:
        # Home Assistant 2026.7 or older: data is the settings themselves.
        settings = data
    elif version in (2, 3) and isinstance(data, dict):
        settings = data.get("stable")
        pending = data.get("pending")
    else:
        settings = None
    if not isinstance(settings, dict):
        log(f"{PATH} has an unknown format; left alone")
        return
    if "use_x_forwarded_for" in settings or "trusted_proxies" in settings:
        log("X-Forwarded-For already set in the HTTP settings; left alone")
        return
    settings.update(trust)
    write(store, owner)
    log(f"HTTP settings now trust X-Forwarded-For from {proxy}")
    if pending is not None:
        log("pending HTTP change left alone; Home Assistant tries it first")


main()
