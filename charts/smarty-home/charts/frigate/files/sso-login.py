"""Applies route.ssoLogin to Frigate's live config.yml (init container).

The chart owns auth.enabled and, while ssoLogin is on, all of
proxy.header_map plus proxy.default_role and proxy.logout_url. They are set
on every start. The rest of config.yml keeps its values and comments (a
comment on a line or in a block the chart removes goes with it); a rewrite
uses Frigate's own YAML style, as a save in its UI does, and is undone if
the file then reads back with other values. While ssoLogin is on, proxy keys
that break it (auth_secret, separator) and unknown roles are logged as
warnings.

Values the chart replaces or removes are recorded in .chart-sso-login.json and
put back once the chart no longer owns the key, unless the chart's value was
changed since. A value that already equals the chart's counts as the chart's.
Earlier records are kept until the rewritten file has been checked, so a
failed start loses none of them. The file is copied to
config.yml.pre-sso-login.bak before the first change (kept from then on) and
to config.yml.sso-login.bak before every change.

If the settings can't be applied, the pod doesn't start while ssoLogin is off
(Frigate's own login can't be guaranteed); with ssoLogin on, Frigate starts
with the file as it is.

Usage: python3 sso-login.py <settings.json> [config.yml]
settings.json: [[["auth", "enabled"], false], [["proxy", "default_role"], "admin"], ...]
"""

import io
import json
import os
import shutil
import sys

MISSING = object()
# Frigate's defaults: a missing key that already means the wanted value is
# not added.
DEFAULTS = {("auth", "enabled"): True}
# The chart's in both states, so there is no earlier value to put back.
ALWAYS_OWNED = {("auth", "enabled")}
HEADER_MAP = ("proxy", "header_map")
BUILTIN_ROLES = {"admin", "viewer"}
NOTE = "Set by the chart on every start (frigate route.ssoLogin, proxyAuth)."


def log(msg):
    print(f"sso-login: {msg}", flush=True)


def plain(value):
    """ruamel's round-trip types as plain dicts/lists, for comparing."""
    if isinstance(value, dict):
        return {str(k): plain(v) for k, v in value.items()}
    if isinstance(value, list):
        return [plain(v) for v in value]
    return value


def canon(value):
    """plain() as text, for comparing whole documents (NaN, dates)."""
    return json.dumps(plain(value), sort_keys=True, default=str)


def to_node(value):
    from ruamel.yaml.comments import CommentedMap, CommentedSeq

    if isinstance(value, dict):
        node = CommentedMap()
        for k, v in value.items():
            node[k] = to_node(v)
        return node
    if isinstance(value, list):
        return CommentedSeq(to_node(v) for v in value)
    return value


def lookup(doc, path):
    node = doc
    for key in path:
        if not isinstance(node, dict) or key not in node:
            return MISSING
        node = node[key]
    return node


def same(current, value):
    """A node (or MISSING) against a plain value (or MISSING)."""
    if current is MISSING or value is MISSING:
        return current is value
    return plain(current) == value


# ruamel keeps the comment lines between two keys with the last value before
# them, so a comment about the next key goes wherever that value goes. The
# helpers below move such lines when a key is added, replaced or deleted, so
# they stay where they were in the file. Moving them is cosmetic: on any error
# they stay where ruamel has them.


def cosmetic(move, *args):
    try:
        return move(*args)
    except Exception as e:
        log(f"note: a comment near a changed key may have moved ({e!r})")
        return ""


def comment_slot(node, key):
    """(node, key, index) holding the comment lines after node[key]'s value."""
    value = node[key]
    if isinstance(value, (dict, list)) and value and hasattr(value, "fa") and not value.fa.flow_style():
        return comment_slot(value, list(value)[-1] if isinstance(value, dict) else len(value) - 1)
    return node, key, 0 if isinstance(node, list) else 2


def take_lines(node, key, outer_than=None, with_key=False):
    """Removes and returns the comment lines after node[key]'s value; with
    outer_than, only those from the first one indented less than that. With
    with_key, also the lines in front of the key (ruamel keeps them there
    after a flow-style value)."""
    lines = ""
    slots = node.ca.items.get(key)
    if with_key and slots and slots[1]:
        for token in slots[1]:
            text = token.value
            lines += text if text.startswith("\n") else " " * token.column + text
        slots[1] = None
    owner, k, i = comment_slot(node, key)
    slots = owner.ca.items.get(k)
    token = slots[i] if slots else None
    if token is None or "\n" not in token.value:
        return lines
    # The first line is the rest of the value's own line.
    head, rest = token.value.split("\n", 1)
    rest = rest.splitlines(keepends=True)
    cut = 0
    if outer_than is not None:
        cut = next(
            (n for n, line in enumerate(rest) if line.strip() and len(line) - len(line.lstrip(" ")) < outer_than),
            len(rest),
        )
        while cut and not rest[cut - 1].strip():
            cut -= 1
    kept = "".join(rest[:cut])
    if head or kept:
        token.value = head + "\n" + kept
    else:
        slots[i] = None
    return lines + "".join(rest[cut:])


def put_lines(node, key, lines, in_front=False):
    """Adds comment lines after node[key]'s value, or in front of the key."""
    from ruamel.yaml.error import CommentMark
    from ruamel.yaml.tokens import CommentToken

    if not lines.strip():
        return
    if in_front:
        slots = node.ca.items.setdefault(key, [None] * 4)
        slots[1] = [CommentToken(lines, CommentMark(0))] + (slots[1] or [])
        return
    owner, k, i = comment_slot(node, key)
    slots = owner.ca.items.setdefault(k, [None] * 4)
    if slots[i] is None:
        slots[i] = CommentToken("\n" + lines, CommentMark(0))
    else:
        text = slots[i].value
        slots[i].value = text + ("" if text.endswith("\n") else "\n") + lines


def assign(doc, path, value):
    """Sets path; missing (or non-mapping) parents become mappings. A new key
    goes after the existing ones, with the comment lines after the old last
    value that belong to an outer block moved below it."""
    node = doc
    for depth, key in enumerate(path[:-1]):
        if not isinstance(node.get(key), dict):
            break
        node = node[key]
    else:
        depth = len(path) - 1
    key = path[depth]
    for k in reversed(path[depth + 1 :]):
        value = {k: value}
    lines = ""
    if key in node:
        lines = cosmetic(take_lines, node, key)
    elif node:
        column = node.lc.col if node.lc.col is not None else 2 * depth
        lines = cosmetic(take_lines, node, list(node)[-1], column)
    node[key] = to_node(value)
    cosmetic(put_lines, node, key, lines)


def remove(doc, path):
    """Deletes path, with each parent mapping this leaves empty. The comment
    lines around the deleted block move to the value before it, or else in
    front of the next key."""
    chain = [doc]
    for key in path[:-1]:
        chain.append(chain[-1][key])
    depth = len(path) - 1
    while depth > 0 and len(chain[depth]) == 1:
        depth -= 1
    node, key = chain[depth], path[depth]
    keys = list(node)
    pos = keys.index(key)
    lines = cosmetic(take_lines, node, key, None, True)
    del node[key]
    if pos > 0:
        cosmetic(put_lines, node, keys[pos - 1], lines)
    elif pos + 1 < len(keys):
        cosmetic(put_lines, node, keys[pos + 1], lines, True)


def matches(doc, path, value):
    current = lookup(doc, path)
    if current is MISSING:
        return DEFAULTS.get(path, MISSING) == value
    return plain(current) == value


def read_pairs(path):
    with open(path) as f:
        return [(tuple(p), v) for p, v in json.load(f)]


def read_state(path):
    """{path: {"set": chart's value, "user": value it replaced}}; either may
    be absent (the chart removed the key / the key wasn't there)."""
    try:
        with open(path) as f:
            return {tuple(e["path"]): e for e in json.load(f)}
    except FileNotFoundError:
        return {}
    except (OSError, ValueError, TypeError, KeyError) as e:
        log(f"WARNING: ignored unreadable {path} ({e}); earlier values can't be put back")
        return {}


def write_state(path, entries):
    write_atomic(path, lambda f: json.dump(entries, f, default=str))


def write_atomic(path, write, mode_from=None):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        write(f)
    if mode_from:
        shutil.copymode(mode_from, tmp)
    os.replace(tmp, path)


def copy_atomic(src, dst):
    shutil.copy2(src, dst + ".tmp")
    os.replace(dst + ".tmp", dst)


def apply(wanted, config_file):
    from ruamel.yaml import YAML

    config_dir = os.path.dirname(config_file)
    state_file = os.path.join(config_dir, ".chart-sso-login.json")
    backup_file = config_file + ".sso-login.bak"
    original_file = config_file + ".pre-sso-login.bak"

    # Frigate's own round-trip settings, so a rewrite looks like one of its own.
    yaml = YAML()
    yaml.indent(mapping=2, sequence=4, offset=2)
    yaml.preserve_quotes = True
    yaml.width = 4096
    with open(config_file) as f:
        doc = yaml.load(f)
    if not isinstance(doc, dict):
        raise ValueError(f"{config_file} is not a YAML mapping")
    state = read_state(state_file)
    old_state = dict(state)

    # What the chart owns now: the settings and, with ssoLogin, every key in
    # proxy.header_map (MISSING: the key must go).
    sso_on = any(p[0] == "proxy" for p, _ in wanted)
    targets = dict(wanted)
    if sso_on:
        header_map = lookup(doc, HEADER_MAP)
        keys = list(header_map) if isinstance(header_map, dict) else []
        keys += [p[-1] for p in state if p[:-1] == HEADER_MAP]
        for key in keys:
            targets.setdefault(HEADER_MAP + (key,), MISSING)

    sets, dels, changes, new_state = [], [], [], []
    for path, target in targets.items():
        name = ".".join(map(str, path))
        current = lookup(doc, path)
        entry = state.pop(path, None)
        user = MISSING
        if entry is not None and same(current, entry.get("set", MISSING)):
            # Unchanged since the chart's last start.
            user = entry.get("user", MISSING)
        elif current is not MISSING and not same(current, target) and path not in ALWAYS_OWNED:
            user = plain(current)
            log(f"your {name} is set aside while route.ssoLogin is on and put back when it is off")
        if target is MISSING:
            if current is not MISSING:
                dels.append(path)
                changes.append(f"removed {name}")
        elif not matches(doc, path, target):
            sets.append((path, target))
            changes.append(f"set {name}: {json.dumps(target)}")
        entry = {"path": list(path)}
        if target is not MISSING:
            entry["set"] = target
        if user is not MISSING:
            entry["user"] = user
        if len(entry) > 1:
            new_state.append(entry)

    # Keys the chart owned on its last start but no longer does: its value
    # goes, and the value it replaced comes back.
    for path, entry in state.items():
        name = ".".join(map(str, path))
        current = lookup(doc, path)
        if not same(current, entry.get("set", MISSING)):
            if current is not MISSING:
                log(f"left {name} as it is: it was changed after the chart set it")
            continue
        if "user" in entry:
            sets.append((path, entry["user"]))
            changes.append(f"put back your earlier {name}")
        elif current is not MISSING:
            dels.append(path)
            changes.append(f"removed {name}")

    if sso_on:
        # Frigate compares it with the X-Proxy-Secret header, "" when absent.
        if lookup(doc, ("proxy", "auth_secret")) not in (MISSING, None, ""):
            log(
                "WARNING: proxy.auth_secret is set in config.yml: Frigate refuses every request "
                "without a matching X-Proxy-Secret header, which Traefik doesn't send, so SSO "
                "users get 401. Remove it to use route.ssoLogin."
            )
        role_map = targets.get(HEADER_MAP + ("role_map",), MISSING)
        if role_map is not MISSING and lookup(doc, ("proxy", "separator")) not in (MISSING, ","):
            log(
                "WARNING: proxy.separator is set in config.yml: Frigate splits "
                "X-Auth-Request-Groups on it, but the groups arrive comma-separated, so "
                "proxyAuth.roleMap won't match. Remove it to use roleMap."
            )
        roles = set(BUILTIN_ROLES)
        if isinstance(lookup(doc, ("auth", "roles")), dict):
            roles.update(str(r) for r in doc["auth"]["roles"])
        default_role = targets.get(("proxy", "default_role"))
        if isinstance(default_role, str) and default_role not in roles:
            log(
                f"WARNING: proxyAuth.defaultRole {default_role!r} is not admin, viewer or one "
                "of Frigate's auth.roles (names are case-sensitive); Frigate uses viewer."
            )
        fallback = default_role if default_role in roles else "viewer"
        for role in role_map if isinstance(role_map, dict) else []:
            if role not in roles:
                log(
                    f"WARNING: proxyAuth.roleMap role {role!r} is not admin, viewer or one of "
                    "Frigate's auth.roles (names are case-sensitive); Frigate ignores it, so its "
                    f"members get {fallback} unless another roleMap role matches them."
                )

    if not changes:
        write_state(state_file, new_state)
        log(f"{config_file} already matches")
        return

    had_proxy = "proxy" in doc
    for path, value in sets:
        assign(doc, path, value)
    for path in dels:
        if lookup(doc, path) is not MISSING:
            remove(doc, path)
    if not had_proxy and "proxy" in doc:
        doc.yaml_set_comment_before_after_key("proxy", before=NOTE)

    out = io.StringIO()
    yaml.dump(doc, out)
    text = out.getvalue()
    if not sso_on:
        # Read back, the note belongs to the key before it, so it stays
        # when proxy goes.
        text = "".join(
            line for line in text.splitlines(keepends=True) if line.strip() != f"# {NOTE}"
        )

    # Until the new file has been checked, the record keeps every earlier
    # entry (they describe the file as it is, or as it is restored to) plus
    # the new keys; a retry then still finds the values to put back.
    pending = {tuple(e["path"]): e for e in new_state}
    pending.update(old_state)
    write_state(state_file, list(pending.values()))
    if not os.path.exists(original_file):
        copy_atomic(config_file, original_file)
        log(f"file before the chart's first change kept as {original_file}")
    copy_atomic(config_file, backup_file)
    write_atomic(config_file, lambda f: f.write(text), mode_from=config_file)
    try:
        with open(config_file) as f:
            check = YAML().load(f)
        missed = [".".join(map(str, p)) for p, v in wanted if not matches(check, p, v)]
        problem = f"the rewritten file lacked {', '.join(missed)}" if missed else None
        if not problem and canon(check) != canon(doc):
            problem = "the rewritten file read back differently"
    except Exception as e:
        problem = f"the rewritten file could not be read back ({e})"
    if not problem:
        try:
            write_state(state_file, new_state)
        except Exception as e:
            problem = f"could not record the change in {state_file} ({e})"
    if problem:
        # The backup is the file as it was; moving it back needs no space.
        os.replace(backup_file, config_file)
        raise RuntimeError(f"{problem}; restored the file as it was")
    for change in changes:
        log(change)
    log(f"previous version kept as {backup_file}")


def main():
    settings_file = sys.argv[1]
    config_file = sys.argv[2] if len(sys.argv) > 2 else "/config/config.yml"
    try:
        wanted = read_pairs(settings_file)
    except Exception as e:
        # Without the settings, whether Frigate's login must be on is unknown.
        log(f"ERROR: could not read {settings_file}: {e}")
        sys.exit(1)
    own_login = dict(wanted).get(("auth", "enabled")) is True
    try:
        apply(wanted, config_file)
    except Exception as e:
        if own_login:
            log(f"ERROR: could not turn Frigate's own login back on in {config_file}: {e}")
            log("Frigate is not started until it can; fix the file and the pod retries.")
            sys.exit(1)
        log(f"WARNING: could not apply route.ssoLogin to {config_file}: {e}")
        log("Frigate starts with the file as it is (its own login, if that is on).")


if __name__ == "__main__":
    main()
