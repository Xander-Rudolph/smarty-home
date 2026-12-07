"""Camera-focused inventory of the home LAN (owner-run, read-only).

- Ping sweep, then the FULL neighbour table (catches ICMP-silent devices).
- ONVIF WS-Discovery Probe sent unicast to every host (unicast replies pass
  the local ufw's conntrack; multicast replies would be dropped).
- TCP connect check on camera ports; unauthenticated RTSP OPTIONS and HTTP
  GET / for identification banners only. No credentials are tried.
The output holds the LAN inventory (addresses, MACs, banners): keep it out of
git; *.local.* files are git-ignored.
Usage: python3 -I tools/find-cameras.py <iface> <cidr> <oui.txt> <out.json>
  e.g. python3 -I tools/find-cameras.py enp3s0 192.168.1.0/24 /usr/share/hwdata/oui.txt cameras.local.json
"""
import concurrent.futures as cf
import ipaddress
import json
import re
import socket
import ssl
import subprocess
import sys
import time
import urllib.request
import uuid

iface, cidr, oui_path, out_path = sys.argv[1:5]
hosts = [str(h) for h in ipaddress.ip_network(cidr, strict=False).hosts()]


def ping(ip):
    subprocess.run(["ping", "-c1", "-W1", ip], capture_output=True)

with cf.ThreadPoolExecutor(64) as ex:
    list(ex.map(ping, hosts))
time.sleep(1)

oui = {}
with open(oui_path, encoding="utf-8", errors="ignore") as fh:
    for line in fh:
        m = re.match(r"^([0-9A-F]{2}-[0-9A-F]{2}-[0-9A-F]{2})\s+\(hex\)\s+(.*)$", line.strip())
        if m:
            oui[m.group(1).replace("-", ":")] = m.group(2).strip()

devs = {}
for line in subprocess.run(["ip", "-4", "neigh", "show", "dev", iface], capture_output=True, text=True).stdout.splitlines():
    m = re.match(r"^(\S+) lladdr (\S+) .*?(\S+)$", line.strip())
    if m and m.group(3) not in ("FAILED", "INCOMPLETE"):
        mac = m.group(2).upper()
        devs[m.group(1)] = {"ip": m.group(1), "mac": mac, "state": m.group(3),
                            "vendor": "randomized" if int(mac[:2], 16) & 2 else oui.get(mac[:8], "unknown")}


def rdns(ip):
    try:
        return socket.gethostbyaddr(ip)[0]
    except OSError:
        return None

PORTS = [80, 443, 554, 8554, 8000, 8080, 8443]

def tcp_open(ip, port):
    try:
        with socket.create_connection((ip, port), timeout=1.5):
            return True
    except OSError:
        return False

def rtsp_options(ip, port):
    try:
        with socket.create_connection((ip, port), timeout=2) as s:
            s.sendall(f"OPTIONS rtsp://{ip}:{port}/ RTSP/1.0\r\nCSeq: 1\r\nUser-Agent: inventory\r\n\r\n".encode())
            s.settimeout(2)
            data = s.recv(4096).decode(errors="ignore")
        hdr = {k.strip().lower(): v.strip() for k, _, v in (l.partition(":") for l in data.split("\r\n")[1:]) if k}
        return {"status": data.split("\r\n", 1)[0], "server": hdr.get("server"), "public": hdr.get("public")}
    except OSError as e:
        return {"error": type(e).__name__}

CTX = ssl.create_default_context()
CTX.check_hostname = False
CTX.verify_mode = ssl.CERT_NONE

def http_banner(ip, port):
    scheme = "https" if port in (443, 8443) else "http"
    try:
        req = urllib.request.Request(f"{scheme}://{ip}:{port}/", headers={"User-Agent": "inventory"})
        with urllib.request.urlopen(req, timeout=3, context=CTX if scheme == "https" else None) as r:
            body = r.read(32768).decode(errors="ignore")
            server, final = r.headers.get("Server"), r.geturl()
    except urllib.error.HTTPError as e:
        body, server, final = e.read(8192).decode(errors="ignore"), e.headers.get("Server"), f"HTTP {e.code}"
    except Exception as e:  # noqa: BLE001 - inventory only
        return {"error": type(e).__name__}
    t = re.search(r"<title[^>]*>(.*?)</title>", body, re.I | re.S)
    return {"server": server, "title": t.group(1).strip()[:120] if t else None, "final": final}

def probe(ip):
    d = devs[ip]
    d["rdns"] = rdns(ip)
    d["open"] = [p for p in PORTS if tcp_open(ip, p)]
    for p in (554, 8554):
        if p in d["open"]:
            d[f"rtsp_{p}"] = rtsp_options(ip, p)
    for p in (80, 443, 8000, 8080, 8443):
        if p in d["open"]:
            d[f"http_{p}"] = http_banner(ip, p)
    return ip

with cf.ThreadPoolExecutor(32) as ex:
    list(ex.map(probe, list(devs)))

# ONVIF WS-Discovery: unicast Probe to every neighbour + one multicast.
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(0.5)
def probe_msg():
    return f"""<?xml version="1.0" encoding="UTF-8"?>
<e:Envelope xmlns:e="http://www.w3.org/2003/05/soap-envelope" xmlns:w="http://schemas.xmlsoap.org/ws/2004/08/addressing" xmlns:d="http://schemas.xmlsoap.org/ws/2005/04/discovery" xmlns:dn="http://www.onvif.org/ver10/network/wsdl">
<e:Header><w:MessageID>uuid:{uuid.uuid4()}</w:MessageID><w:To e:mustUnderstand="true">urn:schemas-xmlsoap-org:ws:2005:04:discovery</w:To><w:Action e:mustUnderstand="true">http://schemas.xmlsoap.org/ws/2005/04/discovery/Probe</w:Action></e:Header>
<e:Body><d:Probe><d:Types>dn:NetworkVideoTransmitter</d:Types></d:Probe></e:Body></e:Envelope>""".encode()
for ip in devs:
    s.sendto(probe_msg(), (ip, 3702))
s.sendto(probe_msg(), ("239.255.255.250", 3702))
end = time.time() + 5
while time.time() < end:
    try:
        data, (addr, _) = s.recvfrom(65535)
    except socket.timeout:
        continue
    txt = data.decode(errors="ignore")
    scopes = re.search(r"<[^>]*Scopes[^>]*>(.*?)</[^>]*Scopes>", txt, re.S)
    xaddrs = re.search(r"<[^>]*XAddrs[^>]*>(.*?)</[^>]*XAddrs>", txt, re.S)
    d = devs.setdefault(addr, {"ip": addr})
    d["onvif"] = {
        "xaddrs": xaddrs.group(1).split() if xaddrs else [],
        "scopes": [urllib.request.unquote(x) for x in (scopes.group(1).split() if scopes else [])
                   if "/type/" not in x],
    }

rows = sorted(devs.values(), key=lambda d: ipaddress.ip_address(d["ip"]))
json.dump(rows, open(out_path, "w"), indent=1)
print(f"{len(rows)} neighbours; ONVIF: {[d['ip'] for d in rows if d.get('onvif')]}; "
      f"RTSP open: {[d['ip'] for d in rows if 554 in d.get('open', []) or 8554 in d.get('open', [])]}")
