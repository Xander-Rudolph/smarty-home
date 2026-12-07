# Things to know

## What gets deployed

| App | Hostname | Purpose | Notes |
|---|---|---|---|
| Home Assistant | `assistant.<domain>` | Home automation hub | Host network: also `http://<node-ip>:8123` on the LAN |
| Frigate | `nvr.<domain>` | Camera NVR with object detection | Routed to the authenticated port 8971 only |
| Intel GPU plugin | none | Gives Frigate the Intel iGPU, unprivileged | Only with `frigate.gpu.mode: devicePlugin` |
| Mosquitto | cluster-internal `mosquitto:1883` | MQTT broker | Password auth for every client (`mqtt-credentials`) |
| Matter Server | `matter.<domain>` (dashboard); HA uses `ws://localhost:5580/ws` | Matter controller | Host network (IPv6/mDNS) |
| ntfy | `ntfy.<domain>` | Push notifications to phones | Own accounts and tokens, no SSO (apps can't do browser login) |
| Keycloak + oauth2-proxy | `auth.<domain>` | Single sign-on in front of every app | Realm `smarty-home` (`global.sso.realm`, set before the first install), TOTP enrolment at first login |
| AdGuard Home | `adguard.<domain>` | DNS, smart-TV/IoT telemetry blocking, local hostnames | DNS on `<node-ip>:53` |
| NetAlertX | `netalertx.<domain>` | Device presence and new-device alerts | Host network (ARP scanning); own UI password; publishes devices to MQTT, alerts to ntfy |
| Homepage | `home.<domain>` | Landing page: every app with its status, cluster CPU/memory, device links | Widgets read AdGuard, NetAlertX and Frigate with the apps' own credentials |
| CrowdSec | none | Detects HA/Traefik brute force and router-log scans | Router syslog on UDP 514; records decisions, no bouncer (nothing is blocked) |
| cloudflared | none | Remote access through a Cloudflare Tunnel | Off until the tunnel exists |

Start at `https://home.<domain>`: it links every app. Every web app is
reached by name through Traefik; the only direct port left is Home
Assistant's `:8123`, for its phone app on the LAN.

Routes are host-based (`<subdomain>.<domain>`) on Traefik's `websecure`
entrypoint. Routes with `route.sso: true` pass Keycloak first. With
`k3s.manageTraefik: true` (install step 4), the chart configures k3s's
Traefik: it binds the node's ports 80/443 itself (hostPort), so apps see real
LAN client addresses, only pods (cloudflared) may set `X-Forwarded-For`,
plain HTTP redirects to HTTPS, and access logs feed CrowdSec. Without it,
k3s's stock Traefik sits behind ServiceLB, which shows every LAN client as
one internal address.

On the LAN, AdGuard answers the app hostnames with `global.lanIP`: a job
after every install/upgrade adds each `adguard.localHostnames` entry to
AdGuard's DNS rewrites. Its log stays until the next upgrade:
`kubectl -n smarty-home logs job/adguard-sync-rewrites`. The names have no
public DNS records, so they resolve only on the LAN until the Cloudflare
Tunnel serves them remotely.

## Upgrading from 0.0.x

- The old `/nvr` and `/assistant` path routes are gone. A path route matches
  every hostname, so behind the tunnel it would skip the SSO check.
- Helm now loads the subcharts from their folders. Delete the old packages
  in `charts/` (every `*.tgz` except `crowdsec-*.tgz`): Helm loads a leftover
  package as well as the folder and picks one of them at random.
- Home Assistant keeps the `configuration.yaml` the old chart seeded, which
  doesn't load the chart's packages (night mode, garage/lock/camera alerts).
  Add this to it (into the existing `homeassistant:` block if there is one;
  the file is in Home Assistant's config volume), then restart Home
  Assistant:

      homeassistant:
        packages: !include_dir_named packages

- Frigate keeps the old demo `config.yml` (a demo camera only, no MQTT or
  detector settings). Set `frigate.overwriteConfig: true` for one upgrade to
  replace it with the chart's (the old file is kept as `config.yml.bak`),
  then set it back to `false`.

## Local install on k3s

Keep your own values in a `values.local.yaml` next to `values.yaml`: files
named `*.local.*` are git-ignored. The commands below assume the node is the
machine you run them on. The examples use the LAN `192.168.1.0/24`, the node
`192.168.1.10` on interface `enp3s0`, the router `192.168.1.1` and a NAS at
`192.168.1.20`; put in your own.

1. Install k3s and open the firewall. From the repo root, with the node's LAN
   interface:

       sudo bash tools/k3s-node-setup.sh enp3s0

   It does steps 1 and 2 below, copies the kubeconfig for your user and
   prints its path, and installs helm with pacman if it's missing. By hand,
   install k3s (it includes Traefik, ServiceLB and local-path storage) and
   copy its kubeconfig (to `~/.kube/k3s.yaml` instead if `~/.kube/config`
   already belongs to another cluster):

       curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC="server --node-ip 192.168.1.10 --flannel-iface enp3s0" sh -
       mkdir -p ~/.kube && sudo cp /etc/rancher/k3s/k3s.yaml ~/.kube/config && sudo chown "$USER" ~/.kube/config

   Then make the node answer ARP only on the interface that owns the
   address, so its Docker/k3s bridges don't blur NetAlertX's ARP scans. The
   script does this too; it applies to every interface on the host:

       printf 'net.ipv4.conf.all.arp_ignore=1\nnet.ipv4.conf.all.arp_announce=2\n' | sudo tee /etc/sysctl.d/99-smarty-home-arp.conf
       sudo sysctl --load /etc/sysctl.d/99-smarty-home-arp.conf

2. Open the firewall (ufw). k3s needs its pod/service networks; the LAN needs
   Traefik (80/443), Home Assistant's port for its phone app, and the non-web
   protocols. Matter devices announce themselves with mDNS over IPv6, so mDNS
   is also opened from IPv6 link-local and ULA (Thread) addresses; skip those
   two rules if `/etc/default/ufw` has `IPV6=no`. 5540 is Matter's standard
   device port. The Matter.js controller itself talks from a random UDP port,
   and devices' replies to it get through as tracked connections.

       sudo ufw allow from 10.42.0.0/16 to any      # k3s pods
       sudo ufw allow from 10.43.0.0/16 to any      # k3s services
       sudo ufw allow from 192.168.1.0/24 to any port 53                       # AdGuard DNS
       sudo ufw allow from 192.168.1.0/24 to any port 80,443,8123 proto tcp    # Traefik, HA app
       sudo ufw allow from 192.168.1.0/24 to any port 5353,5540 proto udp      # mDNS, Matter
       sudo ufw allow from fe80::/10 to any port 5353,5540 proto udp           # mDNS, Matter (IPv6 link-local)
       sudo ufw allow from fd00::/8 to any port 5353,5540 proto udp            # mDNS, Matter (IPv6 ULA)
       sudo ufw allow from 192.168.1.1 to any port 514 proto udp               # router syslog

   Traffic to hostPort apps (Traefik 80/443, AdGuard 53, CrowdSec's syslog
   514) is forwarded to the pod rather than delivered to the host, so k3s's
   flannel rules admit it and ufw can't narrow it. The chart limits those
   itself where it matters: syslog senders through
   `crowdsecSyslog.sourceRanges` (set it to the router).
   The host-network apps (NetAlertX 20211/20212, Matter 5580) listen on the
   node's address. With no LAN rule, ufw blocks them from the LAN, but every
   pod and the node itself can still reach them directly, without the SSO
   login. Matter's WebSocket has no authentication of its own, so don't run
   untrusted workloads on this node.

   ufw also drops the unicast replies to UPnP/SSDP discovery, so Home
   Assistant won't auto-discover smart TVs and media players that announce
   themselves that way. Add those integrations by IP, or trust the whole LAN
   with `sudo ufw allow from 192.168.1.0/24`.

3. NFS share for Frigate's recordings (Synology example): create a shared
   folder `frigate` on Volume 1 (`/volume1/frigate`), without the recycle
   bin (Frigate deletes old recordings continuously). Under Edit > NFS
   Permissions, add the node (192.168.1.10) with read/write and Squash "No
   mapping". Under File Services > NFS, enable NFS with maximum protocol
   NFSv4.1.

4. Install. Point `KUBECONFIG` at the kubeconfig from step 1, for both
   kubectl and helm: `~/.kube/config`, or `~/.kube/k3s.yaml` when the
   script found another cluster's `~/.kube/config` (it prints the path).
   k3s's bundled `kubectl` otherwise reads the root-only
   `/etc/rancher/k3s/k3s.yaml`, and helm would use whatever `~/.kube/config`
   points at. fish: `set -Ux KUBECONFIG ~/.kube/config`; bash/zsh: add
   `export KUBECONFIG=~/.kube/config` to your shell rc. Then
   `kubectl config current-context` should print `default`, k3s's context.

   Put at least these in `values.local.yaml` (the other keys are under
   "Default values" below):

       global:
         domain: example.com            # apps at <app>.example.com
         lanIP: 192.168.1.10            # the node
         storageMode: hostPath          # app config on the node's disk ...
         hostPath: /var/lib/smarty-home
         nfs:
           server: 192.168.1.20         # ... recordings on the NAS (step 3)
         mediaPath: /volume1/frigate
       k3s:
         manageTraefik: true            # hostPorts 80/443, real client IPs, HTTP->HTTPS, access logs
       netalertx:
         scanSubnets:
           - 192.168.1.0/24 --interface=enp3s0
       crowdsecSyslog:
         sourceRanges: [192.168.1.1/32] # only the router sends syslog

   Then install:

       cd charts/smarty-home
       helm repo add crowdsec https://crowdsecurity.github.io/helm-charts   # once
       helm dependency update   # fetches only the crowdsec chart; the other subcharts load from their folders
       helm upgrade -i smartyhome . -n smarty-home --create-namespace -f values.local.yaml

   Edits to a subchart under `charts/<app>/` apply on the next
   `helm upgrade`; run `helm dependency update` again only when Chart.yaml's
   dependencies change.

5. DNS. Set the router's DHCP DNS server to the node IP (ASUS: LAN > DHCP
   Server > DNS Server 1, with "Advertise router's IP in addition to
   user-specified DNS" off). That puts every device behind AdGuard's
   blocklists and local hostnames, and the app names (`home.<domain>`, ...)
   resolve only through AdGuard. Give the node itself the router as a
   fallback, so it can still resolve while AdGuard restarts. `nmcli con mod`
   only changes the saved profile; `nmcli device reapply` applies it now
   without dropping the link:

       nmcli con mod "<connection>" ipv4.ignore-auto-dns yes ipv4.dns "192.168.1.10 192.168.1.1"
       nmcli device reapply enp3s0

   Devices that use their own encrypted DNS skip AdGuard, and the app names
   don't resolve there: Android's Private DNS set to a provider hostname
   (Automatic is fine), or a browser's Secure DNS with a custom provider.

6. Router log into CrowdSec: ASUS Administration > System > Remote Log Server
   = node IP (UDP 514). Set Firewall > General > "Logged packets type" to
   Dropped. `crowdsecSyslog.sourceRanges` (step 4) lets only the router
   send.

## First logins

Every credential is generated on install and kept across upgrades. The
generated Secrets also stay after `helm uninstall`
(`helm.sh/resource-policy: keep`), so a reinstall under the same release name
and namespace reuses them. They have to match what the apps stored on their
volumes (Keycloak's database and realm, AdGuard's admin hash), so to start over
delete the Secrets together with the apps' data under the config storage.
Deleting only a Secret gives the app new values it doesn't recognise. A helper
to read one, for bash/zsh:

    s() { kubectl -n smarty-home get secret "$1" -o jsonpath="{.data.$2}" | base64 -d; echo; }

or fish:

    function s; kubectl -n smarty-home get secret $argv[1] -o jsonpath="{.data.$argv[2]}" | base64 -d; echo; end

Then:

    s sso-credentials initial-user-password     # SSO user "homeowner" (change + TOTP at first login)
    s sso-credentials keycloak-admin-password   # Keycloak admin console, user "admin"
    s adguard-credentials admin-password        # AdGuard, user "admin"
    s ntfy-credentials admin-password           # ntfy app/web, user "admin"
    s mqtt-credentials homeassistant            # HA MQTT integration, user "homeassistant"
    s frigate-camera-credentials avigilon-password   # with an "avigilon" camera account (see Cameras)
    s netalertx-credentials ui-password         # NetAlertX UI (password only)

Frigate prints its admin password (user `admin`) in its log on the very
first start only, so read it right after the install:

    kubectl -n smarty-home logs deploy/frigate | grep -i password

Missed it? `auth.reset_admin_password: true` in Frigate's `config.yml`
makes Frigate set a new one and log it at every start, so add it, restart,
read the password, and remove it again:

    kubectl -n smarty-home exec deploy/frigate -- sed -i 's/^auth:$/&\n  reset_admin_password: true/' /config/config.yml
    kubectl -n smarty-home rollout restart deploy/frigate && kubectl -n smarty-home rollout status deploy/frigate
    kubectl -n smarty-home logs deploy/frigate | grep -i password
    kubectl -n smarty-home exec deploy/frigate -- sed -i '/^  reset_admin_password: true$/d' /config/config.yml

The first command expects the top-level `auth:` line the chart seeds; check
with `kubectl -n smarty-home exec deploy/frigate -- grep -A2 '^auth:' /config/config.yml`.

## Certificates

With `k3s.letsencrypt.enabled`, Traefik gets one Let's Encrypt wildcard
certificate, `*.<domain>`, and serves it for every route. It proves the
domain through a Cloudflare DNS record (DNS-01), so nothing has to be
reachable from the internet, and the wildcard keeps the app names out of the
public certificate logs. Until the token below exists, Traefik serves its
self-signed certificate and browsers warn on every app. It needs
`k3s.manageTraefik: true`: that's what lets the chart configure k3s's
Traefik (also the 80/443 hostPorts and the http to https redirect).

1. Cloudflare dashboard > My Profile > API Tokens > Create Token > "Edit zone
   DNS" template. Permissions: Zone / DNS / Edit, plus Zone / Zone / Read
   (lets Traefik look up the zone; harmless). Zone Resources: Include /
   Specific zone / your domain.
2. Store it and restart Traefik (renewals happen on their own):

       kubectl -n kube-system create secret generic cloudflare-api-token --from-literal=token=<token>
       kubectl -n kube-system rollout restart deploy/traefik

3. Check (a minute or two later): `echo | openssl s_client -connect <node-ip>:443 -servername home.<domain> 2>/dev/null | openssl x509 -noout -issuer -dates`
   should name Let's Encrypt. Errors show in `kubectl -n kube-system logs deploy/traefik | grep -i acme`.

`k3s.letsencrypt.staging: true` uses Let's Encrypt's test CA (untrusted
certificates, higher limits) while trying things out; its `acme.json` must
be cleared before switching back (`kubectl -n kube-system delete pvc traefik`
after scaling Traefik to 0, then upgrade).

## Landing page (Homepage)

`https://home.<domain>` lists every app with an up/down dot (from inside the
cluster), its pods' state and CPU/memory, and live numbers from AdGuard,
NetAlertX and Frigate. Device links (router, NAS) go in `homepage.bookmarks`.
For the Home Assistant widget, create a long-lived token (HA > your profile >
Security), then:

    kubectl -n smarty-home create secret generic homepage-homeassistant --from-literal=token=<token>
    helm upgrade smartyhome . -n smarty-home -f values.local.yaml

The Matter link pre-fills the dashboard's one-time server prompt with
`wss://matter.<domain>/ws`; press OK once per browser.

## Home Assistant setup checklist

- Settings > System > Network > HTTP server: turn on "Trust X-Forwarded-For"
  and add `10.42.0.0/16` to the trusted proxies. HA 2026.8+ keeps these
  settings in the UI, not `configuration.yaml`. Until they're set, requests
  through Traefik get HTTP 400; `http://<node-ip>:8123` keeps working.
- MQTT: broker `mosquitto`, port 1883, user `homeassistant`. Then restart
  Home Assistant once: the chart's camera-alert automation subscribes to
  Frigate's MQTT topic only at startup.
- Matter: `ws://localhost:5580/ws`.
- Frigate: install the Frigate integration from HACS, URL
  `http://frigate.smarty-home.svc.cluster.local:5000` (the cluster-internal
  port). It creates camera entities and snapshot/clip media in HA.
- Sun: set the home location during onboarding. (`homeassist.location` also
  works, but then all of Settings > System > General becomes read-only.)
  The chart's `smarty_night` package turns `input_boolean.night_mode` on at
  sunset and off at sunrise. While it is on, it pushes to ntfy topic
  `home-alerts` for any open garage door, unlocked lock or Frigate alert.
- Bluetooth: Home Assistant sees the node's adapters but can't scan unless
  `homeassist.bluetooth: true`, which mounts the host's D-Bus into the pod and
  gives it control of the host. Until then, ignore or delete the Bluetooth
  entries under Settings > Devices & services.
- Phone (HA companion app): server `http://<node-ip>:8123`. The app can't
  pass the SSO login in front of `assistant.<domain>`.
- Phone (ntfy): install the ntfy app, add server `https://ntfy.<domain>`, log
  in as `admin`, and subscribe to `home-alerts` and `home-security`. Needs
  the Let's Encrypt certificate (the app rejects self-signed ones) and the
  phone on AdGuard's DNS.

## Cameras (Frigate)

Cameras are listed under `frigate.cameras` in the values file. For each one,
the chart writes:
- a go2rtc stream for the main (record) stream;
- a go2rtc stream for the sub (detect) stream;
- the Frigate camera block, with detection and recording on and the sub
  stream as the default live view.

Logins come from `frigate.cameraAccounts`, which is empty by default: a
camera's `account` must name one of its entries. Each account's password is
generated into the Secret `frigate-camera-credentials` (key
`<account>-password`) and passed to Frigate as URL-encoded
`FRIGATE_<ACCOUNT>_USER` / `_PASSWORD` env vars, so it never appears in
`config.yml`. A generated password has upper and lower case, digits, and the
symbols `-` and `_`, which Avigilon's default password policy requires. For
example:

    frigate:
      cameraAccounts:
        accounts:
          avigilon:
            username: frigate      # password: s frigate-camera-credentials avigilon-password
      cameras:
        front_door:
          type: avigilon
          account: avigilon
          host: 192.168.1.50

### Avigilon camera settings (web UI at `https://<camera-ip>`)

1. **Setup > Users > Add new user**: username `frigate`, Security Group
   `User`, and the password from

       s frigate-camera-credentials avigilon-password

   If Frigate's log shows `401` for the camera with the right password, raise
   the group to `Operator`.
2. **Setup > Compression and Image Rate**, per stream:
   - Primary: H.264, 15 fps, Min Keyframe Interval 15. H.265 records fine,
     but not every browser plays it live.
   - Secondary: H.264, 1280x720 (or another 16:9 size; then change the
     camera's `detect` size), 5 fps, Min Keyframe Interval 5.
3. **Advanced** (same page): turn **HDSM SmartCodec off**. That also turns
   off Idle Scene Mode. In idle scenes, those modes drop the frame rate and
   stretch keyframes up to 254 frames apart, which stalls Frigate's streams.
4. Compare the page's **RTSP Stream URI** with the chart's paths
   (`/defaultPrimary?streamType=u`, `/defaultSecondary?streamType=u`). Newer
   firmware may add a `/rtsp` prefix. If yours differs, set `mainPath` and
   `subPath` on the camera in the values file.
5. Keep **Setup > General > Mode** on Full Feature. On some 4K Avigilons,
   High Framerate mode removes the secondary stream.
6. Give the camera a DHCP reservation on the router, so its address in the
   values file stays right.

If the camera is enrolled in Avigilon ACC or Unity, change the stream
settings there instead; the camera follows its VMS.

The camera answers RTSP logins with a Digest challenge that asks for
`qop="auth"`. go2rtc 1.9.14 (bundled with Frigate 0.18.4) answers without
qop, and many cameras accept that. If the log shows `wrong user/pass` with the
right password, set `pullWith: ffmpeg` on the camera: ffmpeg answers with
full qop support.

### Adding a camera later

Add it under `frigate.cameras` (an Avigilon needs only `type`, `account` and
`host`). `config.yml` is only seeded on first start, so the chart doesn't
overwrite masks and zones drawn in Frigate's UI. To apply chart changes,
either set `frigate.overwriteConfig: true` for one upgrade (the old file is
kept as `config.yml.bak`), or add the camera in Frigate's UI. A camera's
`extra` is merged into its block: maps merge with the chart's keys, lists
(such as `ffmpeg.inputs`) replace them. A change to `frigate.cameraAccounts`
restarts Frigate; after editing the `frigate-camera-credentials` Secret by
hand, run `kubectl -n smarty-home rollout restart deploy/frigate`.

To find the cameras on the LAN (ping sweep, ONVIF probe, camera ports and
banners; no logins are tried), from the repo root:

    python3 -I tools/find-cameras.py enp3s0 192.168.1.0/24 /usr/share/hwdata/oui.txt cameras.local.json

The output lists every device on the LAN; the `.local.` name keeps it out of
git.

### CPU or GPU

`frigate.gpu.mode`, `cpuDetector`, `detectors` and `model` reach `config.yml`
only on first start, while the pod's GPU access always follows `gpu.mode`. To
switch later, set `frigate.overwriteConfig: true` for one upgrade, or edit
`detectors`, `model` and `ffmpeg.hwaccel_args` in Frigate's config editor to
match.

By default (`frigate.gpu.mode: none`) Frigate needs no GPU. It decodes video
on the CPU and detects objects with OpenVINO on the CPU
(`frigate.cpuDetector: openvino`, x86-64 only). On an ARM board, set
`frigate.cpuDetector: cpu` (Frigate's slower TFLite detector). Decoding is
most of the CPU cost. Set each camera's detect (secondary) stream to the
detect rate, 5 fps, on the camera itself, so Frigate doesn't decode 30 fps
only to drop most of them.

With `frigate.gpu.mode: devicePlugin`, the chart deploys Intel's GPU device
plugin (DaemonSet `intel-gpu-plugin`). The Frigate pod requests
`gpu.intel.com/i915: 1`, so it gets only the Intel iGPU's `/dev/dri` nodes,
runs unprivileged, and can't see any other GPU. Video decoding uses VAAPI
(`preset-vaapi`). Detection uses OpenVINO with the SSDLite MobileNet v2
model bundled in the image, about 5 ms per frame on a recent Intel iGPU. If the Frigate
pod stays Pending with "Insufficient gpu.intel.com/i915", check the plugin's
pod log. `gpu.mode: privileged` is the fallback; it exposes every host device
to Frigate.

Recordings go to the NFS share mounted at `/media/frigate`.

## Default values

The main keys of `values.yaml`; its comments have the details. Each app's
own settings are in `charts/<app>/values.yaml`; set them under the app's key
(e.g. `frigate.cameras`).

| Key | Default | Meaning |
|---|---|---|
| `global.domain` | `YOUR_DOMAIN` | Apps are served at `<subdomain>.<domain>` |
| `global.lanIP` | `YOUR_NODE_IP` | The node's LAN address; AdGuard answers the app names with it |
| `global.podCIDR` | `10.42.0.0/16` | Pod network (k3s default), trusted for `X-Forwarded-*` headers |
| `global.enableTraefikRoutes` | `true` | Create the Traefik IngressRoutes |
| `global.traefik` | `traefik.io/v1alpha1`, `websecure`, TLS on | IngressRoute API version, entrypoints and TLS |
| `global.sso.enabled` | `true` | Keycloak login in front of routes with `route.sso: true`. Turn it off together with `sso.enabled` |
| `global.storageMode` | `nfs` | App config on NFS (`global.nfs.server`, under `global.configPath`) or `hostPath` (under `global.hostPath` on the node), one directory per app |
| `global.configCapacity` | `10Gi` | Size of each app's config volume (every app gets this much; NFS and hostPath don't enforce it) |
| `global.mediaPath`, `global.mediaCapacity` | `YOUR_MEDIA_PATH`, `15Ti` | NFS export for Frigate's recordings (on `global.nfs.server`) and its size |
| `global.timezone` | `Etc/UTC` | Time zone for every app |
| `global.PUID`, `global.PGID` | `0` | Env vars in the `<release>-configmap` ConfigMap. The Home Assistant and Frigate images ignore them (they run as root); Mosquitto sets its own (1883) |
| `debug.useLocalStore` | `false` | Recordings under `<global.hostPath>/media` instead of NFS, sized `debug.mediaCapacity` (`100Gi`) |
| `k3s.manageTraefik` | `false` | Configure k3s's bundled Traefik (see above); set it to `true` on k3s |
| `k3s.letsencrypt.enabled` | `false` | Let's Encrypt wildcard certificate (see Certificates) |
| `<app>.enabled` | `true`; `cloudflared`: `false` | Install the app |
| `netalertx.scanSubnets` | `YOUR_LAN_CIDR --interface=YOUR_NODE_INTERFACE` | Subnet and node interface NetAlertX scans |
| `crowdsecSyslog.sourceRanges` | `[]` (any sender) | Who may send syslog to CrowdSec on UDP 514 |
