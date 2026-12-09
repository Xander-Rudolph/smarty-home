#!/usr/bin/env python3
"""Render checks for the smarty-home chart that helm lint doesn't make.

Run from the repository root; ct lint runs it for every changed chart
(additional-commands in .github/workflows/config/workflowconfig.yaml):

    python3 tools/check-chart.py charts/smarty-home

Needs helm on PATH (or HELM=/path/to/helm), the chart's dependencies built
(helm dependency build) and PyYAML, which ct's own Python environment has.
It uses generic example values only (example.com, 192.168.1.x).

What it checks, for the LAN devices (global.lanDevices) and the names AdGuard
answers on the LAN:
  - helm lint passes with a devices values file (one and two pod CIDRs);
  - global.podCIDR is always among the refused pod networks, also when
    global.podCIDRs lists only another one;
  - each device has a Service, an EndpointSlice with the same port name, a
    ServersTransport and an IngressRoute, all named lan-<subdomain>;
  - LAN-only devices refuse the pod network twice: the main rule excludes it
    and a priority-10000 rule answers it through lan-only-deny (403), with
    noop@internal behind it, never the device;
    SSO devices carry the SSO middleware; published devices neither rule;
  - with global.lanCIDRs the LAN-only rules are an allow-list (the LAN, plus
    global.vpn.subnets for devices with vpn: true, never the pod network);
    without it they refuse the pod network and, unless vpn: true, the VPN
    subnets. The rendered rules are also evaluated the way Traefik picks a
    route (highest priority among the matching rules) for clients from the
    LAN, the VPN, the pod network and the internet: each lands on the
    device, Keycloak or the 403 route as intended;
  - cloudflared answers the LAN-only names 404 ahead of its wildcard rule;
  - the Host() names of all IngressRoutes plus adguard.extraHostnames are
    exactly the HOSTS of the <release>-lan-hostnames ConfigMap;
  - Homepage links every device as https://<subdomain>.<domain>, in a new
    tab in sidebar mode unless embed: true, and bookmarks stay empty;
  - Keycloak's own rule leaves the admin side from the pod network out
    (fail closed), next to the priority-10000 deny route;
  - without the sidebar, device links sit in homepage.devicesGroup in the
    same tab; with the SSO off, devices have no SSO middleware but stay
    LAN-only; the strings "false" (--set-string) switch nothing on;
  - invalid values stop the render with a clear message.
"""
import ipaddress
import json
import os
import re
import subprocess
import sys

import yaml

HELM = os.environ.get("HELM", "helm")
RELEASE, NAMESPACE, DOMAIN = "smartyhome", "smarty-home", "example.com"
# Only rendered, never parsed: the chart checks for the PEM header.
PEM = "-----BEGIN CERTIFICATE-----\nTUlJQmV4YW1wbGU=\n-----END CERTIFICATE-----\n"

DEVICES = [
    # LAN-only without SSO (a router with its own login).
    {"subdomain": "router", "name": "Router", "icon": "router.png",
     "address": "192.168.1.1", "sso": False},
    # LAN-only behind SSO, https with a self-signed certificate.
    {"subdomain": "nas", "name": "NAS", "icon": "synology-dsm.png",
     "address": "192.168.1.20", "scheme": "https", "port": 5001,
     "insecureSkipVerify": True},
    # LAN-only behind SSO, http, with an in-cluster monitor.
    {"subdomain": "media", "name": "Media server", "icon": "jellyfin.png",
     "address": "192.168.1.20", "port": 8096,
     "monitor": "http://lan-media.{{ .Release.Namespace }}.svc:8096/"},
    # Published through the tunnel (needs SSO), certificate pinned, framed.
    {"subdomain": "Printer", "address": "192.168.1.30", "scheme": "https",
     "serverName": "printer.example.com", "caCert": PEM, "lanOnly": False,
     "embed": True, "path": "/status"},
    # Switched off: renders nothing.
    {"subdomain": "old", "address": "192.168.1.40", "enabled": False},
]
# The same, with the media server open to VPN clients (needs vpn.subnets).
DEVICES_VPN = [dict(d, vpn=True) if d["subdomain"] == "media" else d for d in DEVICES]
EXTRA = ["Status"]
LAN, VPN = ["192.168.1.0/24"], ["10.8.0.0/24"]
# Client addresses for the route evaluation (Traefik's ClientIP).
CLIENTS = {"lan": "192.168.1.50", "vpn": "10.8.0.6", "pod": "10.42.3.4",
           "pod6": "2001:db8:42::5", "outside": "203.0.113.9"}

NOOP = {"name": "noop@internal", "kind": "TraefikService"}

failures = []


def check(cond, what):
    if cond:
        print(f"  ok: {what}")
    else:
        print(f"  FAIL: {what}")
        failures.append(what)


def values(devices=None, extra_global=None, **top):
    g = {"domain": DOMAIN, "lanIP": "192.168.1.10", "sidebar": {"enabled": True},
         "lanDevices": DEVICES if devices is None else devices}
    g.update(extra_global or {})
    v = {"global": g, "k3s": {"manageTraefik": True}, "cloudflared": {"enabled": True},
         "adguard": {"extraHostnames": EXTRA}}
    v.update(top)
    return v


def helm(args, vals):
    # JSON is YAML; "-f -" reads the values from stdin.
    return subprocess.run([HELM, *args, "-f", "-"], input=json.dumps(vals),
                          capture_output=True, text=True)


def render(chart, vals):
    r = helm(["template", RELEASE, chart, "-n", NAMESPACE], vals)
    if r.returncode:
        sys.exit(f"helm template failed:\n{r.stderr}")
    return [d for d in yaml.safe_load_all(r.stdout) if d]


def find(docs, kind, name):
    hits = [d for d in docs if d.get("kind") == kind and d["metadata"]["name"] == name]
    return hits[0] if hits else None


def pod_rule(cidrs):
    rules = [f"ClientIP(`{c}`)" for c in cidrs]
    return rules[0] if len(rules) == 1 else "(" + " || ".join(rules) + ")"


def lan_match(pods, lan, vpn, device_vpn):
    """(allow, deny) rule parts of a LAN-only route, as smarty.lanOnlyMatch."""
    p = pod_rule(pods)
    if lan:
        allow = f"{pod_rule(list(dict.fromkeys(lan + (vpn if device_vpn else []))))} && !{p}"
        return allow, f"!({allow})"
    deny = pod_rule(list(dict.fromkeys(pods + ([] if device_vpn else vpn))))
    return f"!{deny}", deny


def rule_matches(rule, host, ip, path="/", method="GET"):
    """Evaluates a Traefik rule the chart writes (Host, ClientIP, Path,
    PathPrefix, Method with &&, || and !) for one request."""
    def client_ip(cidr):
        net, addr = ipaddress.ip_network(cidr, strict=False), ipaddress.ip_address(ip)
        return addr.version == net.version and addr in net
    funcs = {"Host": lambda h: h.lower() == host, "ClientIP": client_ip,
             "PathPrefix": lambda p: path.startswith(p), "Path": lambda p: path == p,
             "Method": lambda m: method == m}
    expr = re.sub(r"\b(Host|ClientIP|PathPrefix|Path|Method)\(`([^`]*)`\)",
                  lambda m: f"{m.group(1)}({m.group(2)!r})", rule)
    expr = expr.replace("&&", " and ").replace("||", " or ").replace("!", " not ")
    return eval(expr, {"__builtins__": {}}, funcs)  # the chart's own rules only


def route_for(routes, host, ip, path="/"):
    """The route Traefik picks: the highest priority among the matching rules
    (a rule without one has its length as priority)."""
    hits = [r for r in routes if rule_matches(r["match"], host, ip, path)]
    if not hits:
        return None
    return max(hits, key=lambda r: r.get("priority") or len(r["match"]))


def expected_devices(devices):
    out = []
    for d in devices:
        if d.get("enabled") is False:
            continue
        sub = d["subdomain"].lower()
        scheme = d.get("scheme", "http")
        out.append({
            "sub": sub, "host": f"{sub}.{DOMAIN}", "obj": f"lan-{sub}", "scheme": scheme,
            "port": d.get("port", 443 if scheme == "https" else 80), "address": d["address"],
            "lanOnly": d.get("lanOnly", True), "vpn": d.get("vpn", False), "sso": d.get("sso", True),
            "embed": d.get("embed", False), "name": d.get("name", sub),
            "path": d.get("path", ""), "skip": d.get("insecureSkipVerify", False),
            "caCert": bool(d.get("caCert")), "serverName": d.get("serverName"),
        })
    return out


def check_render(chart, cidrs, extra_global, devices=None):
    devices = DEVICES if devices is None else devices
    lan = extra_global.get("lanCIDRs", [])
    vpn = extra_global.get("vpn", {}).get("subnets", [])
    vals = values(devices, extra_global)
    print(f"render with pod CIDRs {cidrs}, lanCIDRs {lan}, VPN subnets {vpn}:")
    r = helm(["lint", chart], vals)
    check(r.returncode == 0, "helm lint passes with the devices values")
    docs = render(chart, vals)
    routes = [d for d in docs if d.get("kind") == "IngressRoute"]
    devs = expected_devices(devices)

    for d in devs:
        o = d["obj"]
        svc = find(docs, "Service", o)
        eps = find(docs, "EndpointSlice", o)
        st = find(docs, "ServersTransport", o)
        ir = find(docs, "IngressRoute", o)
        check(all([svc, eps, st, ir]), f"{o}: Service, EndpointSlice, ServersTransport, IngressRoute")
        if not all([svc, eps, st, ir]):
            continue
        sp = svc["spec"]["ports"][0]
        check("selector" not in svc["spec"], f"{o}: Service has no selector")
        check(sp["name"] == eps["ports"][0]["name"] == d["scheme"]
              and sp["port"] == eps["ports"][0]["port"] == d["port"],
              f"{o}: EndpointSlice port {eps['ports'][0]} matches the Service's")
        lab = eps["metadata"]["labels"]
        check(lab.get("kubernetes.io/service-name") == o
              and lab.get("endpointslice.kubernetes.io/managed-by") == "smarty-home",
              f"{o}: EndpointSlice labels (service-name, managed-by)")
        check(eps["endpoints"][0]["addresses"] == [d["address"]], f"{o}: EndpointSlice address {d['address']}")
        ts = st["spec"]
        check(ts["forwardingTimeouts"]["dialTimeout"] == "5s", f"{o}: dialTimeout 5s")
        check(bool(ts.get("insecureSkipVerify")) == d["skip"], f"{o}: insecureSkipVerify {d['skip']}")
        check(ts.get("serverName") == d["serverName"], f"{o}: serverName {d['serverName']}")
        check(bool(ts.get("rootCAs")) == d["caCert"]
              and (not d["caCert"] or find(docs, "ConfigMap", f"{o}-ca")), f"{o}: rootCAs ConfigMap")
        main, *rest = ir["spec"]["routes"]
        allow, deny = lan_match(cidrs, lan, vpn, d["vpn"])
        want = f"Host(`{d['host']}`)" + (f" && {allow}" if d["lanOnly"] else "")
        check(main["match"] == want, f"{o}: main rule {main['match']}")
        svc0 = main["services"][0]
        check(svc0 == {"name": o, "port": d["port"], "scheme": d["scheme"], "serversTransport": o},
              f"{o}: backend {svc0}")
        mws = [m["name"] for m in main.get("middlewares", [])]
        check(("sso-forward-auth" in mws) == d["sso"], f"{o}: SSO middleware {d['sso']} ({mws})")
        check(("homepage-frame" in mws) == d["embed"], f"{o}: frame middleware {d['embed']}")
        if d["lanOnly"]:
            deny_rt = rest[0] if rest else {}
            check(deny_rt.get("match") == f"Host(`{d['host']}`) && {deny}" and deny_rt.get("priority") == 10000
                  and [m["name"] for m in deny_rt.get("middlewares", [])] == ["lan-only-deny"],
                  f"{o}: priority-10000 deny rule {deny_rt.get('match')}")
            check(deny_rt.get("services") == [NOOP], f"{o}: the deny rule's backend is noop@internal")
        else:
            check(not rest and d["sso"], f"{o}: published, behind SSO, no deny rule")

    check(not find(docs, "IngressRoute", "lan-old"), "a device with enabled: false renders nothing")
    deny_mw = find(docs, "Middleware", "lan-only-deny")
    check(deny_mw and deny_mw["spec"]["ipAllowList"]["sourceRange"] == ["127.0.0.1/32"],
          "Middleware lan-only-deny allows only 127.0.0.1/32")

    # AdGuard: the names served == the names AdGuard gets.
    served = set()
    for ir in routes:
        for rt in ir["spec"]["routes"]:
            served |= set(re.findall(r"Host\(`([^`]*)`\)", rt["match"]))
    cm = find(docs, "ConfigMap", f"{RELEASE}-lan-hostnames")
    hosts = set(cm["data"]["HOSTS"].split()) if cm else set()
    extra = {f"{e.lower()}.{DOMAIN}" for e in EXTRA}
    check(hosts and hosts == served | extra,
          f"lan-hostnames HOSTS ({len(hosts)}) == IngressRoute Host() names + extraHostnames"
          + ("" if hosts == served | extra else f": only HOSTS {sorted(hosts - served - extra)},"
             f" only routes {sorted(served - hosts)}"))
    check(cm and cm["data"]["ANSWER"] == "192.168.1.10" and cm["data"]["RETIRED"] == "",
          "lan-hostnames ANSWER is lanIP, RETIRED empty without a previous release")
    job = find(docs, "Job", "adguard-sync-rewrites")
    env_from = job["spec"]["template"]["spec"]["containers"][0].get("envFrom", []) if job else []
    check({"configMapRef": {"name": f"{RELEASE}-lan-hostnames", "optional": True}} in env_from,
          "AdGuard Job reads the lan-hostnames ConfigMap")

    # cloudflared: 404 for the LAN-only names, ahead of the wildcard.
    cf = find(docs, "ConfigMap", "cloudflared-config")
    ingress = yaml.safe_load(cf["data"]["config.yaml"])["ingress"] if cf else []
    wild = next((i for i, r in enumerate(ingress) if r.get("hostname") == f"*.{DOMAIN}"), None)
    for d in devs:
        idx = next((i for i, r in enumerate(ingress) if r.get("hostname") == d["host"]
                    and r.get("service") == "http_status:404" and "path" not in r), None)
        if d["lanOnly"]:
            check(idx is not None and wild is not None and idx < wild,
                  f"cloudflared: {d['host']} -> http_status:404 before *.{DOMAIN}")
        else:
            check(idx is None, f"cloudflared: published {d['host']} goes to the wildcard")

    # Homepage: links by name; sidebar mode puts non-embed ones in a new tab.
    hp = find(docs, "ConfigMap", "homepage")
    groups = yaml.safe_load(hp["data"]["services.yaml"]) if hp else []
    links = {}
    for g in groups:
        for gname, items in g.items():
            for it in items:
                for name, svc in it.items():
                    links[name] = (gname, svc)
    for d in devs:
        gname, svc = links.get(d["name"], (None, {}))
        href = f"https://{d['host']}{d['path']}"
        if d["embed"]:
            check(svc.get("href") == href and gname == "Devices" and "target" not in svc,
                  f"homepage: {d['name']} -> {href} in the frame (group {gname})")
        else:
            check(svc.get("href") == href and gname == "Opens in a new tab" and svc.get("target") == "_blank",
                  f"homepage: {d['name']} -> {href} in a new tab (group {gname})")
    media = links.get("Media server", (None, {}))[1]
    check(media.get("siteMonitor") == f"http://lan-media.{NAMESPACE}.svc:8096/", "homepage: device monitor templated")
    check(hp and yaml.safe_load(hp["data"]["bookmarks.yaml"]) == [], "homepage: no bookmarks")

    # Keycloak: the admin side from outside the LAN (never the VPN) never
    # reaches Keycloak.
    admin = f"(PathPrefix(`/admin`) || PathPrefix(`/realms/master`)) && {lan_match(cidrs, lan, vpn, False)[1]}"
    sso = find(docs, "IngressRoute", "sso")
    kc = [r for r in sso["spec"]["routes"] if r["services"][0]["name"] == "keycloak"] if sso else []
    check(kc and kc[0]["match"] == f"Host(`auth.{DOMAIN}`) && !({admin})" and kc[0].get("priority") == 1,
          "sso: Keycloak rule excludes the admin side from outside the LAN (priority 1)")
    lan_only = find(docs, "IngressRoute", "sso-admin-lan-only")
    rt = lan_only["spec"]["routes"][0] if lan_only else {}
    check(rt.get("match") == f"Host(`auth.{DOMAIN}`) && {admin}" and rt.get("priority") == 10000,
          f"sso-admin-lan-only: deny rule (priority 10000) {rt.get('match')}")
    check(rt.get("services") == [NOOP], "sso-admin-lan-only: backend noop@internal")

    return check_routing(routes, devs, cidrs, lan, vpn)


def check_routing(routes, devs, pods, lan, vpn):
    """Where Traefik sends each kind of client, from the rendered rules.
    Returns {client: "router=ok, nas=403, ..., admin=403"}."""
    def kind_of(ip):
        return [k for k, nets in (("pod", pods), ("lan", lan), ("vpn", vpn))
                if any(rule_matches(f"ClientIP(`{n}`)", "", ip) for n in nets)]

    def let_in(ip, device_vpn):
        kinds = kind_of(ip)
        if "pod" in kinds:
            return False
        if lan:
            return "lan" in kinds or (device_vpn and "vpn" in kinds)
        return device_vpn or "vpn" not in kinds

    rules = [rt for ir in routes for rt in ir["spec"]["routes"]]
    seen = {}
    for who, ip in CLIENTS.items():
        got = []
        for d in devs:
            rt = route_for(rules, d["host"], ip)
            backend = rt["services"][0]["name"] if rt else None
            want = d["obj"] if not d["lanOnly"] or let_in(ip, d["vpn"]) else "noop@internal"
            got.append(f"{d['sub']}={'ok' if backend == d['obj'] else 403 if backend == 'noop@internal' else backend}")
            if backend != want:
                check(False, f"{who} ({ip}) -> {d['host']}: {backend}, want {want}")
        auth = f"auth.{DOMAIN}"
        admin = route_for(rules, auth, ip, "/admin/master/console/")
        realm = route_for(rules, auth, ip, "/realms/smarty-home/account")
        want_admin = "keycloak" if let_in(ip, False) else "noop@internal"
        admin_to = admin["services"][0]["name"] if admin else None
        check(admin_to == want_admin and realm and realm["services"][0]["name"] == "keycloak",
              f"{who} ({ip}): {', '.join(got)}, Keycloak admin -> {admin_to}, household realm -> keycloak")
        got.append(f"admin={'ok' if admin_to == 'keycloak' else 403 if admin_to == 'noop@internal' else admin_to}")
        seen[who] = ", ".join(got)
    return seen


def expect(seen, want):
    """The route evaluation against a fixed table (independent of lan_match)."""
    for who, line in want.items():
        check(seen.get(who) == line, f"{who}: {line}" + ("" if seen.get(who) == line else f" (got {seen.get(who)})"))


def check_variants(chart):
    """Sidebar off, SSO off and quoted booleans."""
    devs = expected_devices(DEVICES)
    print("render without the sidebar:")
    docs = render(chart, values(extra_global={"sidebar": {"enabled": False}}))
    hp = find(docs, "ConfigMap", "homepage")
    groups = yaml.safe_load(hp["data"]["services.yaml"]) if hp else []
    links = {name: (gname, svc) for g in groups for gname, items in g.items()
             for it in items for name, svc in it.items()}
    for d in devs:
        gname, svc = links.get(d["name"], (None, {}))
        check(gname == "Devices" and svc.get("href") == f"https://{d['host']}{d['path']}" and "target" not in svc,
              f"homepage: {d['name']} in Devices, same tab (group {gname}, target {svc.get('target')})")
    ir = find(docs, "IngressRoute", "lan-printer")
    mws = [m["name"] for m in ir["spec"]["routes"][0].get("middlewares", [])] if ir else []
    check("homepage-frame" not in mws, "lan-printer: no frame middleware without the sidebar")

    print("render with the SSO off:")
    lan_only = [d for d in DEVICES if d.get("lanOnly", True)]
    docs = render(chart, values(lan_only, {"sso": {"enabled": False, "middleware": "sso-forward-auth"}},
                                sso={"enabled": False}))
    for d in expected_devices(lan_only):
        ir = find(docs, "IngressRoute", d["obj"])
        routes = ir["spec"]["routes"] if ir else []
        mws = [m["name"] for r in routes for m in r.get("middlewares", [])]
        check(len(routes) == 2 and "sso-forward-auth" not in mws and routes[0]["match"].endswith(
              " && !ClientIP(`10.42.0.0/16`)") and routes[1].get("priority") == 10000,
              f"{d['obj']}: no SSO middleware, still LAN-only ({mws})")

    print('render with the strings "false":')
    nas = dict(DEVICES[1], insecureSkipVerify="false", embed="false")
    docs = render(chart, values([nas]))
    st = find(docs, "ServersTransport", "lan-nas")
    ir = find(docs, "IngressRoute", "lan-nas")
    mws = [m["name"] for m in ir["spec"]["routes"][0].get("middlewares", [])] if ir else []
    check(st and "insecureSkipVerify" not in st["spec"], 'insecureSkipVerify: "false" checks the certificate')
    check(ir and "homepage-frame" not in mws, 'embed: "false" adds no frame middleware')


def check_routes_off(chart):
    print("render with global.enableTraefikRoutes: false:")
    docs = render(chart, values(extra_global={"enableTraefikRoutes": False}))
    check(not [d for d in docs if d["metadata"]["name"].startswith("lan-")], "no device objects")
    cm = find(docs, "ConfigMap", f"{RELEASE}-lan-hostnames")
    check(cm and cm["data"]["HOSTS"] == f"status.{DOMAIN}", "AdGuard gets only adguard.extraHostnames")


def dev(**kw):
    d = {"subdomain": "nas", "address": "192.168.1.20"}
    d.update(kw)
    return d


# (what, values, part of the expected error message)
NEGATIVE = [
    ("two-level subdomain", values([dev(subdomain="nas.lan")]), "must be one DNS label"),
    ("address is a host name", values([dev(address="nas.lan")]), "must be the device's IPv4 address"),
    ("address is loopback", values([dev(address="127.0.0.1")]), "must be the device's IPv4 address"),
    ("address is multicast", values([dev(address="239.1.2.3")]), "must be the device's IPv4 address"),
    ("address is the node's (lanIP)", values([dev(address="192.168.1.10")]), "is the node's own"),
    ("address in the pod network", values([dev(address="10.42.7.1")]), "is inside the pod network 10.42.0.0/16"),
    ("address in an extra pod network",
     values([dev(address="10.52.0.9")], {"podCIDRs": ["10.52.0.0/16"]}), "is inside the pod network 10.52.0.0/16"),
    ("sso: true with SSO off globally",
     values([dev(sso=True)], {"sso": {"enabled": False, "middleware": "sso-forward-auth"}}, sso={"enabled": False}),
     "sso: true asks for the Keycloak sign-in"),
    ("insecureSkipVerify not a boolean", values([dev(scheme="https", insecureSkipVerify="yes")]),
     'insecureSkipVerify must be true or false, not "yes"'),
    ("published without SSO", values([dev(lanOnly=False, sso=False)]), "lanOnly: false publishes the device"),
    ("published with SSO off globally",
     values([dev(lanOnly=False)], {"sso": {"enabled": False, "middleware": "sso-forward-auth"}}),
     "lanOnly: false publishes the device"),
    ("named like an app", values([dev(subdomain="home")]), "already an app's route.subdomain"),
    ("duplicate subdomain", values([dev(), dev(subdomain="NAS", address="192.168.1.21")]), "is used by another device"),
    ("insecureSkipVerify on http", values([dev(insecureSkipVerify=True)]), "for scheme: https only"),
    ("caCert on http", values([dev(caCert=PEM, serverName="nas.example.com")]), "for scheme: https only"),
    ("serverName on http", values([dev(serverName="nas.example.com")]), "for scheme: https only"),
    ("caCert without serverName", values([dev(scheme="https", caCert=PEM)]), "caCert needs serverName"),
    ("insecureSkipVerify with caCert",
     values([dev(scheme="https", caCert=PEM, serverName="nas.example.com", insecureSkipVerify=True)]),
     "either caCert"),
    ("unknown key", values([dev(lanonly=False)]), 'unknown key "lanonly"'),
    ("bad scheme", values([dev(scheme="ftp")]), "must be http or https"),
    ("pod CIDR not a CIDR", values([dev()], {"podCIDRs": ["10.42.0.0"]}), "is not a CIDR"),
    ("two-level extra hostname", values([], adguard={"extraHostnames": ["a.b"]}), "must be a single DNS label"),
    # LAN and VPN subnets (global.lanCIDRs, global.vpn.subnets).
    ("lanCIDRs not a list", values([dev()], {"lanCIDRs": "192.168.1.0/24"}),
     "global.lanCIDRs must be a list of CIDRs"),
    ("lanCIDRs entry not a CIDR", values([dev()], {"lanCIDRs": ["192.168.1.0"]}),
     'global.lanCIDRs: "192.168.1.0" is not a CIDR'),
    ("VPN subnet not a CIDR", values([dev()], {"vpn": {"subnets": ["10.8.0.0/33"]}}),
     'global.vpn.subnets: "10.8.0.0/33" is not a CIDR'),
    ("vpn not a map", values([dev()], {"vpn": ["10.8.0.0/24"]}), "global.vpn must be a map"),
    ("serviceCIDR not a CIDR", values([dev()], {"serviceCIDR": "10.43.0.0"}),
     'global.serviceCIDR: "10.43.0.0" is not a CIDR'),
    ("lanCIDRs overlaps the pod network", values([dev()], {"lanCIDRs": ["10.0.0.0/8"]}),
     "global.lanCIDRs: 10.0.0.0/8 overlaps the pod network (global.podCIDR / global.podCIDRs) 10.42.0.0/16"),
    ("VPN subnet inside the pod network", values([dev()], {"vpn": {"subnets": ["10.42.8.0/24"]}}),
     "global.vpn.subnets: 10.42.8.0/24 overlaps the pod network"),
    ("VPN subnet in an extra pod network",
     values([dev()], {"podCIDRs": ["10.52.0.0/16"], "vpn": {"subnets": ["10.52.0.0/24"]}}),
     "overlaps the pod network (global.podCIDR / global.podCIDRs) 10.52.0.0/16"),
    ("VPN subnet in the service network", values([dev()], {"vpn": {"subnets": ["10.43.8.0/24"]}}),
     "global.vpn.subnets: 10.43.8.0/24 overlaps the service network (global.serviceCIDR) 10.43.0.0/16"),
    ("VPN subnet inside the LAN",
     values([dev()], {"lanCIDRs": ["192.168.0.0/16"], "vpn": {"subnets": ["192.168.200.0/24"]}}),
     "global.vpn.subnets: 192.168.200.0/24 overlaps global.lanCIDRs 192.168.0.0/16"),
    ("lanIP outside lanCIDRs", values([dev()], {"lanCIDRs": ["192.168.2.0/24"]}),
     'global.lanIP "192.168.1.10" is not inside global.lanCIDRs'),
    ("vpn: true without VPN subnets", values([dev(vpn=True)]),
     "vpn: true lets VPN clients through, but global.vpn.subnets is empty"),
    ("vpn: true on a published device",
     values([dev(vpn=True, lanOnly=False)], {"vpn": {"subnets": VPN}}), "vpn: true is for LAN-only devices"),
    ("vpn not a boolean", values([dev(vpn="yes")], {"vpn": {"subnets": VPN}}), 'vpn must be true or false, not "yes"'),
    # IPv6 forms Traefik can't parse would drop the LAN-only routes and
    # Keycloak's catch-all; IPv4-mapped ones (::ffff:0:0/96) Traefik matches
    # as IPv4, past the IPv4 overlap checks.
    ("lanCIDRs IPv6 with too few groups", values([dev()], {"lanCIDRs": LAN + ["1:2:3/64"]}),
     'global.lanCIDRs: "1:2:3/64" is not a CIDR'),
    ("lanCIDRs IPv6 with ':::'", values([dev()], {"lanCIDRs": LAN + [":::/64"]}),
     'global.lanCIDRs: ":::/64" is not a CIDR'),
    ("lanCIDRs IPv6 with two '::'", values([dev()], {"lanCIDRs": LAN + ["1::2::3/64"]}),
     'global.lanCIDRs: "1::2::3/64" is not a CIDR'),
    ("VPN subnet IPv6 with nine groups", values([dev()], {"vpn": {"subnets": ["1:2:3:4:5:6:7:8:9/64"]}}),
     'global.vpn.subnets: "1:2:3:4:5:6:7:8:9/64" is not a CIDR'),
    ("serviceCIDR IPv6 with eight groups and '::'", values([dev()], {"serviceCIDR": "1:2:3:4:5:6:7:8::/112"}),
     'global.serviceCIDR: "1:2:3:4:5:6:7:8::/112" is not a CIDR'),
    ("lanCIDRs IPv4-mapped (every IPv4 address)", values([dev()], {"lanCIDRs": LAN + ["::ffff:0:0/96"]}),
     'global.lanCIDRs: "::ffff:0:0/96" is an IPv4-mapped IPv6 subnet'),
    ("lanCIDRs IPv4-mapped pod network, long form",
     values([dev()], {"lanCIDRs": LAN + ["0:0:0:0:0:FFFF:0a2a:0/112"]}),
     'global.lanCIDRs: "0:0:0:0:0:FFFF:0a2a:0/112" is an IPv4-mapped IPv6 subnet'),
    ("VPN subnet IPv4-mapped", values([dev()], {"vpn": {"subnets": ["::ffff:a08:0/120"]}}),
     'global.vpn.subnets: "::ffff:a08:0/120" is an IPv4-mapped IPv6 subnet'),
    ("pod CIDR IPv4-mapped", values([dev()], {"podCIDRs": ["0::ffff:a2a:0/112"]}),
     'global.podCIDR / global.podCIDRs: "0::ffff:a2a:0/112" is an IPv4-mapped IPv6 subnet'),
]

# IPv6 forms that must still render (each group spelled out, "::" at either
# end, upper case, and a /80 that only looks IPv4-mapped).
IPV6_OK = values(DEVICES_VPN, {
    "lanCIDRs": LAN + ["2001:DB8:1:0:0:0:0:0/64", "fd00:1::/64", "::ffff:0:0/80"],
    "vpn": {"subnets": VPN + ["fd00:8::/64"]}, "podCIDRs": ["2001:db8:42::/56"],
    "serviceCIDR": "10.43.0.0/16"})


def check_negative(chart):
    print("invalid values must stop the render:")
    for what, vals, msg in NEGATIVE:
        r = helm(["template", RELEASE, chart, "-n", NAMESPACE], vals)
        err = " ".join(r.stderr.split())
        check(r.returncode != 0 and msg in err,
              f"{what}: {'fails' if r.returncode else 'RENDERS'} ({err[err.find('error at'):][:160] or err[:160]})")
    r = helm(["template", RELEASE, chart, "-n", NAMESPACE], IPV6_OK)
    err = " ".join(r.stderr.split())
    check(r.returncode == 0 and "ClientIP(`2001:DB8:1:0:0:0:0:0/64`)" in r.stdout,
          f"valid IPv6 subnets render ({err[err.find('error at'):][:160] or 'ok'})")


def main():
    chart = sys.argv[1] if len(sys.argv) > 1 else "charts/smarty-home"
    if not os.path.exists(os.path.join(chart, "templates", "lan-devices.yaml")):
        print(f"{chart}: no LAN devices template, nothing to check")
        return
    pod4, pod46 = ["10.42.0.0/16"], ["10.42.0.0/16", "2001:db8:42::/56"]
    # Without lanCIDRs: everyone but the pod network.
    expect(check_render(chart, pod4, {}), {
        "lan": "router=ok, nas=ok, media=ok, printer=ok, admin=ok",
        "vpn": "router=ok, nas=ok, media=ok, printer=ok, admin=ok",
        "pod": "router=403, nas=403, media=403, printer=ok, admin=403",
        "outside": "router=ok, nas=ok, media=ok, printer=ok, admin=ok"})
    # podCIDR always counts: an extra list without it still refuses it.
    check_render(chart, pod46, {"podCIDRs": ["2001:db8:42::/56"]})
    check_render(chart, pod46, {"podCIDRs": ["10.42.0.0/16", "2001:db8:42::/56"]})
    # Without lanCIDRs but with VPN subnets: these only for vpn: true.
    expect(check_render(chart, pod4, {"vpn": {"subnets": VPN}}, DEVICES_VPN), {
        "vpn": "router=403, nas=403, media=ok, printer=ok, admin=403",
        "outside": "router=ok, nas=ok, media=ok, printer=ok, admin=ok"})
    # Allow-list: the LAN everywhere, the VPN for the media server only.
    expect(check_render(chart, pod4, {"lanCIDRs": LAN, "vpn": {"subnets": VPN}}, DEVICES_VPN), {
        "lan": "router=ok, nas=ok, media=ok, printer=ok, admin=ok",
        "vpn": "router=403, nas=403, media=ok, printer=ok, admin=403",
        "pod": "router=403, nas=403, media=403, printer=ok, admin=403",
        "pod6": "router=403, nas=403, media=403, printer=ok, admin=403",
        "outside": "router=403, nas=403, media=403, printer=ok, admin=403"})
    expect(check_render(chart, pod46, {"lanCIDRs": LAN + ["2001:db8:1::/64"], "podCIDRs": pod46[1:],
                                       "vpn": {"subnets": VPN + ["10.9.0.0/24"]}}, DEVICES_VPN), {
        "vpn": "router=403, nas=403, media=ok, printer=ok, admin=403",
        "pod6": "router=403, nas=403, media=403, printer=ok, admin=403"})
    check_variants(chart)
    check_routes_off(chart)
    check_negative(chart)
    if failures:
        sys.exit(f"{len(failures)} check(s) failed")
    print("all checks passed")


if __name__ == "__main__":
    main()
