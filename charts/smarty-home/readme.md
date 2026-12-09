# Things to know

## What gets deployed

| App | Hostname | Purpose | Notes |
|---|---|---|---|
| Home Assistant | `assistant.<domain>` | Home automation hub | Host network: also `http://<node-ip>:8123` on the LAN; optionally the SSO login signs you in (`homeassist.route.ssoLogin`, off by default) |
| Frigate | `nvr.<domain>` | Camera NVR with object detection | Routed to port 8971 only, behind the SSO; SSO users are signed in to Frigate (`frigate.route.ssoLogin`) |
| Intel GPU plugin | none | Gives Frigate the Intel iGPU, unprivileged | Only with `frigate.gpu.mode: devicePlugin` |
| Mosquitto | cluster-internal `mosquitto:1883` | MQTT broker | Password auth for every client (`mqtt-credentials`); each user only reaches the topics `mosquitto.auth.acl` allows it (see MQTT) |
| Matter Server | `matter.<domain>` (dashboard); HA uses `ws://localhost:5580/ws` | Matter controller | Host network (IPv6/mDNS) |
| ntfy | `ntfy.<domain>` | Push notifications to phones | Own accounts and tokens, no SSO (apps can't do browser login); its web app keeps its own login too |
| Keycloak + oauth2-proxy | `auth.<domain>` | Single sign-on in front of every app | Realm `smarty-home` (`global.sso.realm`, set before the first install), TOTP enrolment at first login, logins last up to 7 days; sign-in pages styled like Homepage (`sso.keycloak.loginTheme`); the admin console is a separate admin login (realm `master`) |
| AdGuard Home | `adguard.<domain>` | DNS, smart-TV/IoT telemetry blocking, local hostnames | DNS on `<node-ip>:53`; the SSO login signs you in as AdGuard's admin (`adguard.route.ssoLogin`) |
| NetAlertX | `netalertx.<domain>` | Device presence and new-device alerts | Host network (ARP scanning); the route signs SSO users in (`netalertx.route.ssoLogin`), the node's port `:20211` keeps its own UI password; publishes devices to MQTT, alerts to ntfy |
| Homepage | `home.<domain>` | Landing page: every app with its status, cluster CPU/memory, device links | Widgets read AdGuard, NetAlertX and Frigate with the apps' own credentials; optionally a sidebar that opens the apps in the same window (`global.sidebar.enabled`) |
| CrowdSec | none | Detects HA/Traefik brute force and router-log scans | Router syslog on UDP 514; records decisions; with `k3s.crowdsecBouncer.enabled`, Traefik answers 403 to banned addresses on every HTTPS route, never to clients that reach it directly on the LAN or VPN (see Blocking banned IPs); otherwise nothing is blocked |
| cloudflared | none | Remote access through a Cloudflare Tunnel | Off until the tunnel exists |
| LAN devices | `<subdomain>.<domain>` (e.g. `router`, `nas`, `media`) | The router, a NAS and the like, served by name with the certificate | None by default (`global.lanDevices`); LAN-only unless published, behind the SSO unless `sso: false` (see LAN devices) |

Start at `https://home.<domain>`: it links every app. Every web app is
reached by name through Traefik; the only direct port left is Home
Assistant's `:8123`, for its phone app on the LAN (or over a VPN, see Away
from home (VPN)).

Routes are host-based (`<subdomain>.<domain>`) on Traefik's `websecure`
entrypoint. Routes with `route.sso: true` pass Keycloak first. Behind it,
Frigate, AdGuard and NetAlertX sign you in as well (`route.ssoLogin`, see
"Signing in to Frigate" and "Signing in to AdGuard and NetAlertX"), and so
does Home Assistant with `homeassist.route.ssoLogin: true` (off by default,
see "Signing in to Home Assistant"); otherwise it has its own login. ntfy
and Keycloak's admin console keep separate logins on purpose (see "Which
logins the SSO covers"). With `k3s.manageTraefik: true` (install
step 4), the chart configures k3s's Traefik: it binds the node's ports
80/443 itself (hostPort), so apps see real LAN client addresses, only pods
(cloudflared) may set `X-Forwarded-For`, plain HTTP redirects to HTTPS,
access logs (JSON) feed CrowdSec, and every HTTPS response carries
`Cloudflare-CDN-Cache-Control: no-store`. That header stops Cloudflare
caching anything (the tunnel or proxied DNS). Cloudflare caches by file
extension and ignores cookies, so a file fetched by a signed-in user, such as
a camera snapshot, would otherwise be served to anyone without the sign-in.
Browsers ignore the header. Without it, k3s's stock Traefik sits behind
ServiceLB, which shows every LAN client as one internal address. With
`k3s.crowdsecBouncer.enabled` as well, Traefik blocks the addresses CrowdSec
bans (see Blocking banned IPs).

On the LAN, AdGuard answers every name the release serves with
`global.lanIP`: each app's route and each LAN device (with
`global.enableTraefikRoutes`), plus `adguard.extraHostnames`. The chart
works the list out (ConfigMap `<release>-lan-hostnames`; there is no list to
keep by hand), and a job after every install, upgrade and rollback adds the
missing names to AdGuard's DNS rewrites. It removes only the (name, answer)
pairs it added for names it no longer serves, or for a former
`global.lanIP`, so turning `global.enableTraefikRoutes` off removes the app
names as well. Entries added or changed in AdGuard's UI are left alone; a
name of the chart that points elsewhere there (instead of the node, or as
well) is logged as a WARNING, since LAN clients then skip Traefik for it.
Its log stays until the next upgrade:
`kubectl -n smarty-home logs job/adguard-sync-rewrites`. Two limits:

- The job can't tell a pair it added from the same pair made by hand. A
  name the release once served stays the chart's: an entry for it at
  `global.lanIP` (or a former one) is removed at every upgrade. To keep
  such a name, list it in `adguard.extraHostnames`.
- Which names the release served before, and the former `global.lanIP`,
  come from the previous `<release>-lan-hostnames` ConfigMap, which
  `helm install`/`upgrade` read. After deleting that ConfigMap, or when
  deploying from `helm template` (Argo CD, `kubectl apply`), the job removes
  nothing: remove old entries by hand in AdGuard.

After `helm rollback` the job brings back the names of the revision rolled
back to; names that only the newer release added stay in AdGuard, pointing
at the node (harmless). Without the Cloudflare Tunnel the names resolve
only on the LAN; with it, its wildcard DNS record makes every name resolve
publicly as well (to Cloudflare).

## Upgrading from 0.2.x

- `adguard.localHostnames` is gone: the chart now works out AdGuard's names
  itself (see above). A list you set yourself is still read; move any names
  served outside the chart to `adguard.extraHostnames`. The first upgrade
  removes nothing: the existing entries are logged as `present` and new
  names are added. From then on the job also removes the pairs it added for
  names the release no longer serves.
- The chart is now under the GNU GPL version 3 or later (its `LICENSE`);
  0.2.0 and earlier were under the Apache License 2.0. It bundles the
  CrowdSec bouncer plugin, which vendors a GPL-3.0 module. Installing and
  running the chart is unaffected; redistributing it, or a fork, follows
  the GPL.
- Keycloak gets the chart's login theme (`sso.loginTheme: smarty-home`,
  and with `sso.loginThemeMaster` the admin console's sign-in too): every
  upgrade sets it, replacing a login theme picked in the admin console.
  `loginTheme: ""` keeps Keycloak's stock theme (see Sign-in page look).
- Homepage shows who is signed in and a Sign out button
  (`homepage.account.enabled`, on by default; see Signing out).
- Keycloak's admin console is now a LAN-only route: clients outside the
  LAN (the tunnel, the VPN, the pods) get 403 or 404 (see LAN devices).
- Device links in `homepage.bookmarks` can move to `global.lanDevices`,
  which serves them by name with the certificate (see LAN devices).
- With `k3s.manageTraefik`, Traefik restarts once: its access log switches
  to JSON and also records the 403s of the LAN-only routes. Blocking banned
  IPs explains why, and how long the apps are unreachable during a restart.
- With `crowdsec.enabled`, CrowdSec's LAPI restarts once and registers the
  bouncer `traefik` with a newly generated key, whether
  `k3s.crowdsecBouncer` is on or not. Nothing is blocked until you turn the
  bouncer on. Installs without `k3s.manageTraefik`, where the bouncer can't
  be turned on, get the registration too; it stays unused and is harmless.
- The ConfigMap `<release>-lan-hostnames` stays after `helm uninstall`
  (`helm.sh/resource-policy: keep`), so a reinstall under the same release
  name still knows which names the old one added. To start over, delete it
  with `kubectl -n smarty-home delete configmap smartyhome-lan-hostnames`;
  the job then forgets the names it added, so remove those in AdGuard by
  hand.

## Upgrading from 0.1.x

The first upgrade from 0.1.x or earlier has these one-time effects:

- Most users have to log in again (password and TOTP) at their first request
  after the upgrade. Their Keycloak sessions were created under Keycloak's
  old 30-minute idle limit, and oauth2-proxy now re-checks them (see Sessions
  and revoking access).
- Keycloak and oauth2-proxy restart once. Then the `sso-sync-sessions` Job
  writes the new session timeouts into the existing realm.
- ntfy restarts and creates the read-only `phone` user (it restarts once
  more at the next upgrade). Phones logged in as `admin` keep working;
  switch them to `phone` (see "Phone (ntfy)" in the Home Assistant setup
  checklist).
- Mosquitto restarts (a few seconds without MQTT) and from then on enforces
  per-user topic rules (`mosquitto.auth.acl`, see MQTT). Before, any MQTT
  user could read and write every topic. If you added users to
  `mosquitto.auth.users` in your own values, give them rules in
  `mosquitto.auth.acl`, or they lose access. If you removed a default user
  from `mosquitto.auth.users`, also set `mosquitto.auth.acl.<user>: null`.
  A user name may now only use ASCII letters, digits, `-` and `_`; the
  upgrade stops with an error on any other.
- Frigate, NetAlertX and Home Assistant restart once. On that start Frigate's
  `sso-login` init container turns Frigate's own login off in `config.yml`
  (see Signing in to Frigate). AdGuard doesn't restart, but from then on
  `adguard.<domain>` signs SSO users in, as `netalertx.<domain>` does.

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

   With a VPN server on the router (see Away from home (VPN)), also let its
   clients reach Home Assistant's phone app port (the script does this with
   `sudo VPN_SUBNETS=10.8.0.0/24 bash tools/k3s-node-setup.sh enp3s0`; the
   app needs a setting too, see there):

       sudo ufw allow from 10.8.0.0/24 to any port 8123 proto tcp              # HA app over the VPN

   Traffic to hostPort apps (Traefik 80/443, AdGuard 53, CrowdSec's syslog
   514) is forwarded to the pod rather than delivered to the host, so k3s's
   flannel rules admit it and ufw can't narrow it. The chart limits those
   itself where it matters: syslog senders through
   `crowdsecSyslog.sourceRanges` (set it to the router).
   The host-network apps (NetAlertX 20211/20212, Matter 5580) listen on the
   node's address. With no LAN rule, ufw blocks them from the LAN, but every
   pod and the node itself can still reach them directly, without the SSO
   login (NetAlertX's UI still asks for its password there, and its API for
   the token). Matter's WebSocket has no authentication of its own, so don't run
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
         lanCIDRs: [192.168.1.0/24]     # the LAN: LAN-only routes become an allow-list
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

5. DNS. In the router's DHCP settings, set the DNS server handed to clients
   to the node IP, and turn off any option that also hands out the router
   itself as a DNS server. That puts every device behind AdGuard's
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

6. Router log into CrowdSec: in the router's system log settings, set the
   remote log (syslog) server to the node IP, UDP 514, and have its firewall
   log dropped packets. `crowdsecSyslog.sourceRanges` (step 4) lets only the
   router send.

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
    s adguard-credentials admin-password        # AdGuard, user "admin" (adguard.<domain> signs you in through SSO; needed for direct access)
    s ntfy-credentials phone-password           # ntfy phone apps, user "phone" (read-only)
    s ntfy-credentials admin-password           # ntfy web UI/admin, user "admin" (not for phones)
    s mqtt-credentials homeassistant            # HA MQTT integration, user "homeassistant"
    s frigate-camera-credentials avigilon-password   # with an "avigilon" camera account (see Cameras)
    s netalertx-credentials ui-password         # NetAlertX's own password (SSO users don't need it): the route with route.ssoLogin off, or :20211 from the node

Frigate needs no login of its own while `frigate.route.ssoLogin` applies
(the default; it applies only while Frigate's route has SSO, see Signing in
to Frigate): the SSO login signs you in. Its local `admin` user only matters
otherwise. Frigate creates it, and prints its password in its log, on the
first start with its own login on: right after the install if ssoLogin is
off or doesn't apply, otherwise on the first start after turning ssoLogin
off (an install that already has the user keeps its password). Read it then:

    kubectl -n smarty-home logs deploy/frigate | grep -i password

Missed it? While Frigate's own login is on,
`auth.reset_admin_password: true` in Frigate's `config.yml` makes Frigate
set a new one and log it at every start, so add it, restart, read the
password, and remove it again (while ssoLogin applies, Frigate skips this):

    kubectl -n smarty-home exec deploy/frigate -- sed -i 's/^auth:$/&\n  reset_admin_password: true/' /config/config.yml
    kubectl -n smarty-home rollout restart deploy/frigate && kubectl -n smarty-home rollout status deploy/frigate
    kubectl -n smarty-home logs deploy/frigate | grep -i password
    kubectl -n smarty-home exec deploy/frigate -- sed -i '/^  reset_admin_password: true$/d' /config/config.yml

The first command expects the top-level `auth:` line the chart seeds; check
with `kubectl -n smarty-home exec deploy/frigate -- grep -A2 '^auth:' /config/config.yml`.

## Which logins the SSO covers

One sign-in (Keycloak, realm `global.sso.realm`) opens Homepage and every
app behind it in the same browser, in the sidebar's frame and in new tabs.
Homepage's Sign out ends it for all of them (see Signing out).

- Frigate, AdGuard and NetAlertX sign you in too (`route.ssoLogin`, on by
  default; see Signing in to Frigate, and to AdGuard and NetAlertX).
- Home Assistant signs you in too with `homeassist.route.ssoLogin: true`
  (off by default; see Signing in to Home Assistant). Otherwise it asks for
  its own login once per browser.
- Matter's dashboard has no login of its own.
- LAN devices (`global.lanDevices`, see LAN devices) keep their own login
  after the sign-in; a device with `sso: false` has only its own.
- "My account" (`https://auth.<domain>/realms/<realm>/account`, Keycloak's
  account console: password, authenticator, signed-in devices) uses the same
  Keycloak session, so it opens without a password. It needs the realm's
  default roles (`default-roles-<realm>`, no admin rights). Charts before
  0.3.0 imported the initial user (`sso.initialUser.username`) without
  them, and My account showed "Something went wrong" for it; after an
  upgrade the `sso-sync-sessions` Job gives them to that user if it lacks
  them (its log says `updated:` or `unchanged:`; see Sessions and revoking
  access). Users created in the admin console get them anyway. If the Job
  logs a WARNING, assign them by hand: admin console > realm > Users > the
  user > Role mapping > Assign role > `default-roles-<realm>`.
- A sign-in lasts across browser restarts, for the apps and for My account
  alike: the realm has Keycloak's "Remember me" on, and the chart's sign-in
  page ticks it and hides it (see Sign-in page look), so Keycloak's own
  cookie lasts as long as the session (`sso.session`, 7 days), like
  oauth2-proxy's. Keycloak then also fills in the last username on the
  sign-in page of this browser (for up to a year, also after Sign out; type
  another name to switch). It is only a name, not a sign-in. The admin
  console (realm master) has no Remember me: it asks again after a browser
  restart.

Two logins stay separate on purpose:

- ntfy keeps its own users (`admin` for the web app, `phone` for phones;
  see First logins and "Phone (ntfy)"), and its route has no SSO: the
  phone apps talk to it directly and can't pass a browser login, and ntfy
  has no way to take the user from the SSO.
- Keycloak admin (`https://auth.<domain>/admin/`, the "Keycloak admin"
  link) is the master realm's admin login (user `admin`, see First logins),
  isolated from the household sign-in. The chart gives household users
  (realm `global.sso.realm`) no admin or realm-management roles, so their
  sign-in can't manage Keycloak; keep it that way in the admin console.
  Signing in or out of the household realm doesn't touch the admin
  console's session, nor the other way round: Keycloak keeps each realm's
  session and cookies apart. With `global.enableTraefikRoutes`, Traefik
  also refuses `/admin` and `/realms/master` to clients inside the pod
  network, which includes everything that comes through the Cloudflare
  Tunnel, and to VPN clients (`global.vpn.subnets`). Every other address
  gets in; with `global.lanCIDRs`, only those subnets do (the safer mode,
  see LAN devices > LAN-only or published). That needs Traefik to see LAN
  clients' own addresses (`k3s.manageTraefik: true` on k3s); without it
  they arrive from a pod address too and get 403 as well.

## Signing out

With the SSO on (`global.sso.enabled`), Homepage shows who is signed in and
a Sign out button at the top right of the dashboard
(`homepage.account.enabled`, on by default); it is also the first thing Tab
reaches on the page. In sidebar mode, while an app is open, they head the
sidebar (Sign out at its left). With the sidebar hidden or in a narrow
window, a sign-out icon sits at the right of the app's toolbar instead,
before New tab, away from the sidebar toggle, and asks "Sign out <name>?"
first. The name is the Keycloak username (or the email address), as
oauth2-proxy reports it at `https://home.<domain>/oauth2/userinfo`.

Sign out ends the household sign-in (realm `global.sso.realm`) in this
browser for every app behind it, then shows the sign-in page:

1. It closes the app open in the sidebar, and asks the apps listed in
   `global.sso.signOut.clearStorage` (default: Home Assistant, see below)
   to forget this browser's login.
2. oauth2-proxy clears its cookie and ends the login's Keycloak session
   (`https://auth.<domain>/oauth2/sign_out`, with Keycloak's logout as
   `rd`).
3. Keycloak returns, without asking to confirm, to `https://home.<domain>/`
   (`global.sso.signOut.returnTo`), which asks for the password and TOTP
   again (with the last username filled in, see Which logins the SSO
   covers).

`https://home.<domain>/#sign-out` runs the same Sign out for the whole
window, also when it opens inside the sidebar's frame. Frigate's logout
button opens it (`frigate.proxyAuth.logoutUrl`); use it for a bookmark or a
link of your own too. The bare sign-out address does steps 2 and 3 only,
without step 1 (`<realm>` = `global.sso.realm`):

    https://auth.<domain>/oauth2/sign_out?rd=https%3A%2F%2Fauth.<domain>%2Frealms%2F<realm>%2Fprotocol%2Fopenid-connect%2Flogout%3Fclient_id%3Doauth2-proxy%26post_logout_redirect_uri%3Dhttps%253A%252F%252Fhome.<domain>%252F

Any site can link to either address and so sign you out (like most sites'
sign-out links); that is all it can do.

Pages still open in other tabs (an app, say) start sign-ins of their own
once the login has ended. oauth2-proxy keeps one CSRF cookie per sign-in
(`_smarty_sso_<id>_csrf`, the newest 10, each for 15 minutes), so they
don't spoil the one on the sign-in page. If a burst of them still does,
signing in ends on oauth2-proxy's "403 Forbidden" page: open
`https://home.<domain>/` again, Keycloak has signed you in already.

Keycloak returns only to addresses that its client `oauth2-proxy` lists
under "Valid post logout redirect URIs". New installs import the realm with
that entry; after an upgrade, the `sso-sync-sessions` Job adds it to an
existing realm (its log says `updated:` or `unchanged:`; see Sessions and
revoking access). If the Job logs a WARNING, add
`https://home.<domain>/` there by hand: admin console > realm > Clients >
oauth2-proxy > Valid post logout redirect URIs. Until then Keycloak shows
"Invalid redirect uri" after signing out (the login has ended anyway).
`/oauth2/sign_out` without `rd` leaves the Keycloak session, so the next
visit signs you straight back in. When oauth2-proxy's cookie has already
gone (the browser deleted it) but Keycloak's session hasn't, Keycloak asks
"Do you want to log out?" first. oauth2-proxy also ends the session from
the server (`OAUTH2_PROXY_BACKEND_LOGOUT_URL`, with the login's ID token in
the address). If Keycloak can't be reached then, signing out takes longer,
and oauth2-proxy's log may show that address, ID token included: it can't
sign anyone in, but keep that log to yourself.

What it doesn't end:

- Other browsers and devices stay signed in: each has its own Keycloak
  session. To end those, sign out there, or see Sessions and revoking
  access.
- The Keycloak admin console (realm master) stays signed in, and its own
  sign-out leaves the household's login alone (see Which logins the SSO
  covers).
- ntfy's web app keeps its own login (its own Logout).
- Frigate, AdGuard and NetAlertX keep cookies of their own, but every
  request to them passes the SSO check first, and they give every SSO user
  the same rights, so the next person gets nothing more than their own
  sign-in gives them.

Home Assistant is different: its web page keeps the login in the browser
(with `homeassist.route.ssoLogin`, or "Keep me logged in" at its own
login), and the next person to use the browser would get it. So with
`assistant` in `global.sso.signOut.clearStorage` (the default), step 1
POSTs `https://assistant.<domain>/.smarty-home/forget`. The chart routes
that, behind the SSO check, to oauth2-proxy, or with `ssoLogin` to Home
Assistant, which then also ends every login the SSO login made for that
user: in every browser (the others sign in again by themselves while their
own SSO login lasts), so a Home Assistant page still open in another tab
loses its connection and control; for 5 seconds (a cookie) this browser
then gets no new Home Assistant login for that user, so such a page can't
sign in again before oauth2-proxy's cookie is gone. Either way the answer
carries `Clear-Site-Data: "storage"`: the browser deletes everything
`assistant.<domain>` stored (the login, and Home Assistant's per-browser
settings such as the theme). Only a signed-in POST gets there, and
browsers send the SSO cookie with a POST only from pages of the same site,
so another site can't trigger it. It never clears cookies: browsers clear
those for the whole domain, the admin console's included. What remains:

- With `ssoLogin`, when the SSO user changes without Sign out's step 1 (the
  bare sign-out address, an SSO login that expired), Home Assistant ends
  the previous user's login as soon as the browser uses it for the new SSO
  user: a page that loads, reconnects or makes a request (see Signing in to
  Home Assistant). A page left open that does none of these keeps the
  previous user's control until it does.
- Without `ssoLogin`, a Home Assistant tab already open elsewhere in the
  browser keeps its open connection, and with it the previous user's
  control, until it is closed or reloaded or the connection drops (see
  Sessions and revoking access); close those tabs before signing out. And
  when step 1 didn't run (as above), or the browser lacks
  `Clear-Site-Data` (Safari before 17), the stored login stays until
  someone uses Home Assistant's own Log out: once someone signs in to the
  SSO again, it is renewed for the previous user.
- If that request takes more than 3 seconds, Sign out goes on without it.

Shared browser: sign out with Homepage's Sign out (or `#sign-out`).
`clearStorage` takes the `route.subdomain` of other apps of this chart that
keep a login in the browser; not Matter (its dashboard stores only the
server address, and has no login). Each entry needs that app's route behind
the SSO (`route.sso: true`).

## Sessions and revoking access

An SSO login lasts up to 7 days. Keycloak ends it after 7 days without use or
7 days after logging in, whichever comes first. The next visit then asks for
the password and TOTP again.

To sign out earlier, use Homepage's Sign out (see Signing out).

While someone is logged in, oauth2-proxy re-checks their login with Keycloak
at their first request made 4 minutes or more after the last check. Removing
access therefore takes effect within about 4 minutes for someone using an
app, and at the next visit for anyone else. Connections that are already
open, such as Home Assistant's or Frigate's live view in an open tab, are not
re-checked. To cut them off, wait 4 minutes (`refreshInterval`) after
removing access, then restart the app
(`kubectl -n smarty-home rollout restart deploy/<app>`): the reconnect is
then checked with Keycloak and refused. Restarting sooner doesn't help, since
a session checked less than 4 minutes ago reconnects on its cookie alone.
Restarting Traefik (`kubectl -n kube-system rollout restart deploy/traefik`)
does the same for every app at once, but with `k3s.manageTraefik` the old pod stops before the new
one starts, so every app is offline for up to about half a minute.

Spacing the checks this way needs Traefik 3 (k3s ships it). oauth2-proxy renews the SSO
cookie at each check, and Traefik passes that cookie on to the browser only
with ForwardAuth's `addAuthCookiesToResponse`, which Traefik 2 doesn't have.
Without it, every request after the first `refreshInterval` checks with
Keycloak again.

To remove someone's access, open the Keycloak admin console
(`https://auth.<domain>/admin/`, user `admin`, see First logins) and go to
realm `smarty-home` (`global.sso.realm`):

- **Disable the user**: Users > the user > Enabled off. They stay out until
  you turn it back on.
- **Sign out their sessions**: Sessions > ⋮ next to each of the user's
  sessions > Sign out. They can log in again while they still have the
  password and TOTP, so also disable them or reset those.
- With `sso.oauth2proxy.allowedGroups` set, removing the user from those
  groups also takes effect at the next check.

Each check needs Keycloak. If Keycloak can't be reached, the user keeps
access for up to about a minute more (until the 5-minute token from their
last check expires), and each request in that time tries again. After that
they are sent to Keycloak's login page until it is back.

The SSO cookie is `SameSite=Lax`. Browsers send it with any kind of request
from pages on the same site: any host under the registered domain (all of
`example.com`, also when `<domain>` is `home.example.com`), every
`<app>.<domain>` included. Those pages are trusted with your login, so don't
serve untrusted pages there. From other sites, browsers send it only with
top-level GET navigations (a link, a GET form, a script that opens a URL),
not with POSTs or with embedded and background requests (frames, images,
scripts, fetches). So another site can't post changes to an app as you or
show an app logged in inside its own page. But a link or GET form there can
open an app logged in, so anything an app changes on a plain GET request
could be triggered that way (for AdGuard and NetAlertX, see Signing in to
AdGuard and NetAlertX).

To change the durations, set them in `values.local.yaml` and upgrade:

    sso:
      session:
        idleTimeout: 168h     # signed out after this long without use
        maxLifespan: 168h     # and at the latest this long after logging in
        refreshInterval: 4m   # how often oauth2-proxy re-checks with Keycloak

Durations use `h`, `m` and `s` (`12h`, `1h30m`). `refreshInterval` may be at
most half of `idleTimeout`, and `idleTimeout` at most `maxLifespan`; the
chart refuses other combinations. Keep `refreshInterval` under 5 minutes
(Keycloak's access token lifespan), or any failed check signs the user out.

Keycloak imports the realm, with these timeouts, only on the first install.
After every upgrade, the `sso-sync-sessions` Job writes them (and Remember
me and the login themes, see Which logins the SSO covers and Sign-in page
look) into the existing realm. In the admin console they are Realm
settings > Sessions > SSO Session Idle and SSO Session Max, the same two
for Remember me (the realm uses the longer of each pair), and Realm
settings > Login > Remember me; edits made there are reset at the next
upgrade. Turning Remember me off there signs out every sign-in made with
it. The Job doesn't run on install. So after reinstalling over existing
Keycloak data (Secrets and config volume kept), run the `helm upgrade`
command once more to apply them. The Job's log says what it did and stays
until the next upgrade:

    kubectl -n smarty-home logs job/sso-sync-sessions

The Job logs in as the bootstrap admin (`sso.keycloak.adminUser`, password in
Secret `sso-credentials`, key `keycloak-admin-password`). If you replaced
that admin, took away its admin rights or changed its password, the Job only
logs WARNINGs and changes nothing. They list what to set by hand in the
admin console (the session timeouts, also for Remember me, Remember me
itself, the login theme, the initial user's default roles and the sign-out
return address); or point `sso.keycloak.adminUser` and that Secret key at a
master-realm admin.

The Job's time limit includes the wait for its image. If an upgrade pulls a
new Keycloak image after other large ones (a new Frigate, say), Helm may
report the `sso-sync-sessions` hook as failed though everything else was
applied; run the same `helm upgrade` again.

## Sign-in page look

Keycloak's sign-in pages (login, authenticator setup, password change,
sign-out and error pages) use the chart's theme `smarty-home`: dark slate
like Homepage, with Homepage's font (Manrope, under the SIL Open Font
License; the licence is next to the font in
`charts/sso/files/theme/login/resources/fonts/`). It restyles Keycloak's
default login theme with CSS, plus one small script that ticks "Remember
me" and hides it (the household's sign-in always lasts across browser
restarts; see Which logins the SSO covers): the pages, texts and fields
stay Keycloak's own. The account console ("My account") and the admin
console itself keep Keycloak's look. With `loginTheme: ""` the stock
sign-in page shows "Remember me" unticked: tick it, or the sign-in ends
with the browser.

    sso:
      keycloak:
        loginTheme: smarty-home   # "" = Keycloak's stock theme
        loginThemeMaster: true    # also the admin console's sign-in (realm master)

- The theme's files go into the `keycloak-theme` ConfigMap, mounted in
  Keycloak at `/opt/keycloak/themes/smarty-home`. Keycloak caches themes,
  so changing the files or turning the theme on or off restarts Keycloak
  (also the upgrade that first brings the theme).
- A new realm gets the theme from the realm import. After every upgrade,
  the `sso-sync-sessions` Job sets it on the existing realm and, with
  `loginThemeMaster`, on the master realm, replacing a login theme picked in
  the admin console (Realm settings > Themes). The Job doesn't run on
  install, so on a new install the admin console's sign-in changes at the
  first upgrade.
- With `loginTheme: ""`, the Job sets a realm back to Keycloak's stock
  theme only if it still uses `smarty-home`, so a theme picked in the admin
  console stays. `loginThemeMaster: false` does the same for the master
  realm alone. To use a theme of your own, set `loginTheme: ""` and pick it
  in the admin console.
- A realm whose login theme is no longer mounted still works, but shows
  Keycloak's stock pages and logs `Failed to find LOGIN theme smarty-home`
  on each one. That happens if the Job warns instead of resetting (its log
  shows a WARNING) after you set `loginTheme: ""`, or after `helm rollback`
  to a chart version without the theme (that Job doesn't run on a
  rollback). Then set Realm settings > Themes > Login theme to none in both
  the app realm and master; before a rollback, upgrade with
  `loginTheme: ""` first.
- The admin console's sign-in (realm master) shows "Keycloak" without the
  house icon, so it is told apart from the household's sign-in at a glance.
- The theme is for Keycloak 26 only. It extends Keycloak's `keycloak.v2`
  login theme (PatternFly 5), which Keycloak 27 removed; with a Keycloak 27
  or later `sso.keycloak.image.tag` the chart refuses to render
  `loginTheme: smarty-home` (so the install test of a Dependabot pull
  request for Keycloak 27 fails) until the theme is ported to `keycloak.v3`
  (PatternFly 6). `loginTheme: ""` lets the upgrade go ahead with the stock
  pages.
- The CSS relies on the class and variable names of Keycloak's login pages,
  which Keycloak releases sometimes change. After upgrading Keycloak, look
  at the sign-in page; if something looks wrong, `loginTheme: ""` brings
  back the stock pages.

## Signing in to AdGuard and NetAlertX

Neither app has SSO of its own. With `adguard.route.ssoLogin` and
`netalertx.route.ssoLogin` on (the default; each applies only while the
app's route exists and sits behind the SSO), a second Middleware runs after
the SSO check and signs the request in to the app as its admin:

- `adguard-sso-login` sends the admin login from `adguard-credentials` as
  HTTP Basic auth, so `adguard.<domain>` opens straight on the dashboard.
- `netalertx-sso-login` sends `Authorization: Bearer <api-token>` from
  `netalertx-credentials`. NetAlertX has no user-header login, but it accepts
  its API token as one, so `netalertx.<domain>` opens straight on Devices.

Everyone who can pass the SSO (any realm user unless
`sso.oauth2proxy.allowedGroups` is set) is then admin of both. In NetAlertX
they can read the API token, the MQTT password and the ntfy token in its
Settings, and change the plugin commands NetAlertX runs in its host-network
container. Set `allowedGroups` if the realm has users who shouldn't have
that. Direct access still asks for each app's own login: AdGuard's through
`adguard.webHostPort`, `kubectl port-forward` or `http://adguard:3000` from a
pod; NetAlertX's UI password at `http://<node-ip>:20211` (from the node or a
pod; ufw blocks it from the LAN, see install step 2), and the token on its
API at port 20212.

Neither app's logout ends the SSO login: AdGuard's Logout link only reloads
the dashboard, and NetAlertX's Log out signs you straight back in. Sign out
of the SSO instead (see Signing out).

Another site can't use your SSO session to change either app: its POSTs,
frames, images, scripts and fetches arrive without the SSO cookie and stop
at the SSO check. Only a top-level GET from elsewhere (a link, a GET form)
opens them signed in. AdGuard changes nothing on a GET request (apart from
its Logout, which only reloads the dashboard). NetAlertX's settings changes
need a POST with its CSRF token, and its API (`/server/`) answers only
NetAlertX's own pages; a link could already open NetAlertX signed in while
you had a NetAlertX session (its own cookie is also Lax).

Requests from pages on the same site (any host under the registered domain,
including ones this chart doesn't serve; see Sessions and revoking access)
do carry the SSO cookie. NetAlertX's CSRF tokens and its same-origin check
on API calls still apply to them. AdGuard has no such check: a script on any
of those pages, one injected into another app for example, could change
AdGuard with POSTs that have no body (turn off Safe Browsing, clear the query
log or statistics). Don't serve untrusted pages there.

The Middlewares hold AdGuard's admin password and NetAlertX's API token in
plain text, and they are not Secrets: tools that hide Secret values
(`helm diff`, `kubectl describe`, dashboards, backups of custom resources)
show them. Anyone who can read Traefik Middlewares in the namespace can see
them (cluster admins and Traefik by default). Anyone who can create an
Ingress in any namespace can attach one to a backend of their own
(`smarty-home-adguard-sso-login@kubernetescrd` or
`smarty-home-netalertx-sso-login@kubernetescrd`) and receive the header.
Traefik's `providers.kubernetesingress.crossProviderNamespaces` option stops
that, but Traefik then drops every Ingress outside the listed namespaces
that references a Middleware or TLS option. Traefik also prints the headers
at debug log level, and its API/dashboard would show them if you exposed
them.

If AdGuard's user or password no longer matches `adguard-credentials`
(changed outside the chart), `adguard.<domain>` stops working. AdGuard's own
login can't work there while `ssoLogin` is on (the Middleware drops AdGuard's
cookie), and AdGuard blocks Traefik's address after the failed logins. Set
`adguard.route.ssoLogin: false` and upgrade. Then wait up to 15 minutes
(AdGuard's `block_auth_min`) or restart AdGuard
(`kubectl -n smarty-home rollout restart deploy/adguard`; DNS is down while
it restarts).

NetAlertX's `API_TOKEN` is written into its `app.conf` from the Secret at
every start, so don't change it in NetAlertX's Settings. The route would keep
sending the Secret's token, which breaks NetAlertX there even after a
password login, and Homepage's widget too. To rotate the token:

    kubectl -n smarty-home patch secret netalertx-credentials --type=json -p '[{"op":"remove","path":"/data/api-token"}]'
    helm upgrade smartyhome . -n smarty-home -f values.local.yaml   # new token in the Secret and the Middleware; NetAlertX restarts with it
    kubectl -n smarty-home rollout restart deploy/homepage          # Homepage reads the token at start

The UI password rotates the same way with the key `ui-password`, without the
Homepage restart.

With `route.ssoLogin: false`, the app's route shows its own login page
behind the SSO. A browser already signed in to NetAlertX stays signed in
until NetAlertX's Log out, a browser restart or a NetAlertX restart.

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
2. Store it and restart Traefik (renewals happen on their own). Paste the
   token at the hidden prompt, which keeps it out of the shell history and
   the process list (`--from-literal=token=...` would put it in both). The
   command works as it is in bash, zsh and fish:

       bash -c 'read -rsp "Cloudflare API token: " t && echo && printf %s "$t" | kubectl -n kube-system create secret generic cloudflare-api-token --from-file=token=/dev/stdin'
       kubectl -n kube-system rollout restart deploy/traefik

   Or keep it in the repository's git-ignored `.env` as
   `CLOUDFLARE_DNS_API_TOKEN` (see `.env.example`) and run
   `bash tools/apply-env-secrets.sh`, which stores it (and the tunnel token)
   through stdin and also replaces an existing one.

   To replace the token later, store it with this instead, then restart
   Traefik the same way:

       bash -c 'read -rsp "Cloudflare API token: " t && echo && printf %s "$t" | kubectl -n kube-system create secret generic cloudflare-api-token --from-file=token=/dev/stdin --dry-run=client -o yaml | kubectl apply -f -'

3. Check (a minute or two later): `echo | openssl s_client -connect <node-ip>:443 -servername home.<domain> 2>/dev/null | openssl x509 -noout -issuer -dates`
   should name Let's Encrypt. Errors show in `kubectl -n kube-system logs deploy/traefik | grep -i acme`;
   success logs nothing at Traefik's default log level, so go by `openssl`.

Set `k3s.letsencrypt.email` too (an address you read). While it is empty,
Traefik registers a new Let's Encrypt account at every attempt, and Let's
Encrypt allows only 10 new accounts per IP address in 3 hours, so a few
failed attempts (before the token exists, say) block it for hours.

`k3s.letsencrypt.staging: true` uses Let's Encrypt's test CA (untrusted
certificates, higher limits) while trying things out; its `acme.json` must
be cleared before switching back (`kubectl -n kube-system delete pvc traefik`
after scaling Traefik to 0, then upgrade).

## LAN devices

Devices outside the cluster that have a web page, such as the router, a NAS
or a media server on it, can be served by name like the apps:
`https://<subdomain>.<domain>`, with Traefik's certificate (the Let's Encrypt
wildcard, see Certificates) instead of the device's self-signed certificate
or plain HTTP at a raw address. List them in `global.lanDevices`; the fields
are described in `values.yaml`. Devices need Traefik 3 (k3s ships it): they
use EndpointSlices and the `ipAllowList` middleware, which Traefik 2
doesn't have.

    global:
      lanDevices:
        - subdomain: router              # https://router.<domain>
          name: Router
          icon: router.png
          address: 192.168.1.1           # give it a DHCP reservation
          sso: false                     # only the router's own login
        - subdomain: nas
          name: NAS
          icon: synology-dsm.png
          address: 192.168.1.20
          scheme: https                  # how Traefik talks to the device
          port: 5001
          insecureSkipVerify: true       # its self-signed certificate (this device only)
        - subdomain: media
          name: Media server
          icon: jellyfin.png
          address: 192.168.1.20
          port: 8096

For each device the chart creates:

- A Service without a selector, an EndpointSlice with the device's address,
  a ServersTransport (5 second dial timeout and the device's TLS settings)
  and an IngressRoute, all named `lan-<subdomain>`. Traefik passes the
  browser's `Host` header on unchanged, which device pages that compare it
  with the `Referer` need: don't add header rewrites.
- An AdGuard DNS rewrite to `global.lanIP` (see the start of this readme).
- A link on Homepage, in the "Devices" group (`homepage.devicesGroup`, or the
  device's `group`). In sidebar mode it opens in a new tab, since most device
  pages refuse to be framed; `embed: true` opens it next to Homepage. That
  replaces the device's own `Content-Security-Policy` with the sidebar's
  and removes its `X-Frame-Options`, which can weaken its protection
  against script injection and clickjacking: keep it off for a device with
  admin pages or a policy of its own.

The device's certificate: with `scheme: https`, Traefik checks it unless
`insecureSkipVerify: true` (for that device only; someone on the LAN between
the node and the device could then pose as it). To check it instead, give
the device a certificate with a name in its SAN and set `caCert` (that
certificate or its CA, PEM) and `serverName` (that name). Prefer the
device's HTTPS port when it has one: on plain HTTP its password crosses the
LAN unencrypted between the node and the device.

`sso: true` (the default) puts the Keycloak sign-in first; the device's own
login follows. Any user of the realm gets past the sign-in
(`sso.oauth2proxy.allowedGroups` limits every app at once). A per-device
group check (only admins for a NAS, say) is a possible follow-up. With
`global.sso.enabled: false` there is no sign-in to put first: devices then
have only their own login, and a device that says `sso: true` stops the
render rather than lose it quietly.

Nothing contacts a device until someone opens its page; there are no health
checks. A device that is off answers 502 or 504 after the dial timeout. While
the node is off, every name is down (Traefik, AdGuard and Keycloak run
there), but the devices' own addresses still work.

### LAN-only or published

A device is LAN-only unless it says `lanOnly: false`. Who counts as LAN
depends on `global.lanCIDRs`:

- Set, the route is an allow-list (the safer mode): only clients from
  those subnets get through, plus the VPN's clients (`global.vpn.subnets`,
  see Away from home (VPN)) for a device with `vpn: true`. Every other
  address gets 403, so an accidental port forward or UPnP mapping to the
  node, or a second proxy in front of Traefik from outside the LAN, fails
  closed.
- Empty, the route refuses the pod network (`global.podCIDR`, plus any
  extra networks in `global.podCIDRs`) and, unless the device says
  `vpn: true`, the subnets in `global.vpn.subnets`. Every other address
  gets through, from wherever it comes, including VPN clients from a
  subnet that isn't listed.

For example, the allow-list with a VPN:

    global:
      lanCIDRs: [192.168.1.0/24]     # the LAN; global.lanIP must be inside
      vpn:
        subnets: [10.8.0.0/24]       # the VPN server's clients

In both modes the pod network is refused, and so is everything that comes
through the Cloudflare Tunnel, which arrives from the cloudflared pods;
cloudflared also answers the name 404 as a first filter. The main rule
matches only the clients let in, so anything that goes wrong ends in 404,
and a second rule answers everyone else 403 (its backend is Traefik's
`noop@internal`, never the device). Keycloak's admin console follows the
same rule, without the VPN. The chart refuses LAN or VPN subnets that
overlap the pod network or the service network (`global.serviceCIDR`),
VPN subnets that overlap the LAN's, and IPv4-mapped IPv6 subnets
(`::ffff:...`, which Traefik matches as IPv4: write the IPv4 form).
Overlaps are compared for IPv4; IPv6 subnets are only checked for their
form.

LAN clients get through only if Traefik sees their own addresses: on k3s
that takes `k3s.manageTraefik: true` (Traefik on the node's ports itself).
Without it, k3s's stock Traefik sits behind ServiceLB, every LAN client
arrives from a pod address, and LAN-only devices answer 403 to everyone
(as does Keycloak's admin console); the install notes say so. With it, LAN
clients and the node get through. Containers on the node in Docker bridge
networks (or kind and k3d clusters) don't: on the way to Traefik's host
port, Docker usually masquerades them behind cni0's address, in the pod
network, so they get 403 on the LAN-only names and Keycloak's admin
console. Use the node's own browser, or `--network host`.

VPN clients from a subnet listed in `global.vpn.subnets` get through only
on devices with `vpn: true`. A VPN subnet that isn't listed counts as LAN
everywhere without `global.lanCIDRs`, and gets 403 everywhere with it.
Both hold only while the VPN server routes its clients with a subnet of
their own: a VPN server that bridges them into the LAN or hides them
behind its own LAN address (or one running as an ordinary pod in this
cluster, behind a pod address) makes them LAN clients (or pods) here.

This rests on three rules (also in `charts/cloudflared/values.yaml`): never
run cloudflared with `hostNetwork`; never point a second connector (one on a
NAS, say) or another internet-facing proxy at Traefik over the LAN; never
forward internet traffic into Traefik from a host-network pod. Each of them
would make tunnel traffic look like a LAN client, which opens the LAN-only
devices and Keycloak's admin console to the internet; `global.lanCIDRs`
doesn't help there, since that traffic comes from a LAN address. On a
dual-stack cluster, list the IPv6 pod network in `global.podCIDRs`
(`global.podCIDR` always counts). Traefik's `forwardedHeaders` and the
apps' trusted proxies still use `global.podCIDR` alone.

`lanOnly: false` publishes the device through the tunnel as well. The chart
refuses that without the SSO in front (`sso: true` and `global.sso.enabled`).
Before publishing one:

- Video: Cloudflare's terms for the Free, Pro and Business plans don't allow
  serving mostly video through it, and Cloudflare may limit the whole zone.
  Don't publish a media server; reach it over a VPN (`vpn: true`).
- Uploads through the tunnel stop at 100 MB per request (Cloudflare's Free
  and Pro plans). It doesn't apply on the LAN.
- Close the device's own ways in from the internet (port forwards, UPnP, the
  vendor's relay service), or the SSO in front of the tunnel name protects
  nothing. That applies to LAN-only devices that must not be reachable from
  the internet too.

### Limits and side effects

- Large uploads: Traefik's entry points stop reading a request after 60
  seconds by default, which can cut off a big upload to a NAS on the LAN.
  The chart has no value for it: raising it means adding Traefik's
  `ports.websecure.transport.respondingTimeouts.readTimeout` to
  `templates/k3s-traefik.yaml`. It applies to every app, and changing it
  restarts Traefik.
- Cookies: the device names are under `<domain>`, the same site as every
  SSO app, so the trust goes both ways:
  - Browsers send the SSO cookie to every device, also one with
    `sso: false`. The device's web server (its firmware, logs and add-ons)
    receives a credential that works for every SSO app, from anywhere
    through the tunnel, until the login ends (`sso.session`). Traefik has
    no setting to strip that one cookie.
  - A script on a device page (a flaw in the device's web UI) can send
    same-site requests that carry it, for example to AdGuard and
    NetAlertX, which sign SSO users in (see Sessions and revoking access).
  - The other way round, a flaw in any app or host under `<domain>`
    (including ones without the SSO, such as ntfy) can send same-site
    requests to the device pages: the devices' own `SameSite` cookies no
    longer stop those.

  Add only devices whose web UI you trust like the apps.
- In-cluster clients (Home Assistant integrations, Homepage monitors) must
  use the device's address or the `lan-<subdomain>` Service
  (`<scheme>://lan-<subdomain>.<namespace>.svc:<port>`, so `https://` for
  a device with `scheme: https`, accepting its certificate), never
  `<subdomain>.<domain>`: pods get 403 there, or the SSO sign-in.
- The device sees every request through Traefik coming from the node's
  address, and so does every pod that opens the device's address directly
  (k3s masquerades pod traffic leaving the node). An allow-list on the
  device that names the node therefore admits every LAN client (through
  Traefik, after the SSO if the device has it) and every pod (directly,
  past the LAN-only rule and the SSO). See the device notes below.
- The LAN-only rule covers the names through Traefik only. Whoever reaches
  the LAN, VPN clients included, can still open a device's own address (the
  router's or the NAS's admin page by IP): limit those on the device itself
  (see Away from home (VPN)).
- Names are single labels (`router`, not `router.lan`): the certificate
  covers `*.<domain>` only. An app's `route.subdomain` can't be reused.

### Device notes

Router:

- LAN-only without the SSO (`sso: false`): its page then works whenever
  Traefik does, even while Keycloak is down, and the router's own address
  is reachable on the LAN anyway.
- Router admin pages often check that the `Referer` matches the `Host`
  header. Traefik passes `Host` through unchanged; never rewrite it (or
  `Referer`, `Origin`) for the router. If the login loops anyway, the
  router doesn't accept the name: look for a host name setting in its
  admin page, or keep using its own address and drop the device entry.
- Many routers allow one logged-in admin address at a time. Through Traefik
  every browser has the node's address, so a login from the router's phone
  app or another address can end the session in the browser, and the other
  way round.
- If the router limits which addresses may open its admin page, adding the
  node's address lets every LAN client in through Traefik (the router has
  no SSO in front) and every pod on the node in directly. Either keep
  using the router's own address for admin access, or set `sso: true` on
  the device before allowing the node, and don't run workloads you don't
  trust on this node. Keep its web access from the internet (WAN) off, and
  if a VPN server runs on it, keep its admin page from the VPN's clients
  (see Away from home (VPN)).

NAS (for example Synology DSM, on HTTPS port 5001 with its self-signed
certificate: `scheme: https`, `port: 5001`, `insecureSkipVerify: true`):

- Keep DSM's "Do not allow DSM to be embedded with iFrame" on, and the
  device's `embed` off.
- Every browser reaches DSM from the node's address. Put that address on
  the Auto Block allow list, or one blocked user blocks everyone. Leave
  Trusted Proxies empty, so DSM sees one stable address (no random
  logouts).
- With the node on the allow list, DSM no longer locks out password
  guessing from it: from any pod on the node (directly, without the SSO)
  or from any SSO user. Turn on 2-factor authentication for every account,
  not only admins, keep the default `admin` account disabled, and don't
  run workloads you don't trust on this node.
- If the NAS must not be reachable from the internet: QuickConnect off, DSM's
  router configuration (UPnP) off, no port forwards to it on the router, and
  UPnP on the router off (or limited). The Synology phone apps can't pass
  the SSO sign-in; use the NAS's own address on the LAN, or over a VPN
  where the NAS lets the VPN's clients in.

Media server (for example Jellyfin or Emby, on HTTP port 8096: `port: 8096`):

- In Emby's network settings: Secure connection mode "Handled by reverse
  proxy" (or off), never "Required for all remote connections"; External
  domain blank; Automatic port mapping off. LAN networks: the LAN subnet,
  plus a VPN's client subnet if you use one, and never the pod network
  (tunnel clients would count as local).
- TV and phone apps and casting can't pass the SSO sign-in: point them at
  the server's own address on the LAN (`http://<address>:8096`), also over
  the VPN (see Away from home (VPN)).

## Away from home (VPN)

The Cloudflare Tunnel serves the apps behind the SSO. The media server, its
apps and Home Assistant's phone app are reached from outside over the
router's own VPN server; the router's and the NAS's admin pages and
Keycloak's admin console stay LAN-only. The router does the VPN, so it
keeps working while the node is off; the chart only needs the VPN's client
subnet. Configure the router by hand; the steps below are generic, the
menu names differ per router.

How it works, with OpenVPN:

- The VPN server gives its clients addresses in a subnet of their own (often
  `10.8.0.0/24`) and routes them into the LAN. Use its routed mode (TUN),
  not bridged (TAP): bridged clients get LAN addresses, and everything
  LAN-only opens to them. Let it send only the LAN through the tunnel
  ("local network only", a split tunnel), not all traffic.
- The router exports a profile file (`.ovpn`) that each phone or laptop
  imports into OpenVPN Connect or a similar app. Export it once the server
  settings are final, again after any change. It holds keys: keep it off
  chat and mail, and out of git (`.gitignore` covers `*.ovpn`).
- One VPN account per person, never the router's admin login (some routers
  use it by default), so a lost phone costs only its account. Turn on the
  extra TLS/HMAC key if offered (tls-auth or tls-crypt): the server then
  ignores packets without it, so scans get no answer.
- DNS: give the VPN clients the node (AdGuard) as their only DNS server, so
  `<name>.<domain>` resolves to Traefik as on the LAN. Use the server's
  DNS setting if it pushes a server of your choice, or a custom
  configuration line such as `push "dhcp-option DNS 192.168.1.10"` (the
  node), and turn off any option that also gives the clients the router as
  DNS server (as in install step 5). A phone's Private DNS set to a
  hostname, or a browser's Secure DNS, skips the node too. A name answered
  by public DNS goes to the tunnel, where `media.<domain>` answers 404. The
  client app's log shows what it received.
- Endpoint: the router's dynamic DNS name (its DDNS setting), never a
  record in the Cloudflare zone of `<domain>`, which would publish the
  house's address next to the app names. Turn the DDNS name on before
  exporting the profile, and check that the profile's `remote` line names
  it, not today's address.
- WireGuard works the same for the chart: list its client subnet as well
  (its peers get keys and profiles of their own instead of accounts).

Then, in `values.local.yaml`:

    global:
      lanCIDRs: [192.168.1.0/24]
      vpn:
        subnets: [10.8.0.0/24]   # the VPN server's client subnet
      lanDevices:
        - subdomain: media
          # ...
          vpn: true              # the media server: LAN and VPN

What VPN clients reach:

- Yes: every app as on the LAN (the names resolve to the node), and LAN
  devices with `vpn: true`, such as the media server.
- No (403): LAN devices without `vpn: true` (keep it off for the router and
  NAS admin pages) and Keycloak's admin console, always. That takes the VPN
  subnet in `global.vpn.subnets`: without `global.lanCIDRs`, a subnet that
  isn't listed gets through everywhere.
- The chart only guards the names. The VPN reaches the whole LAN, so limit
  the devices' own addresses on the devices: restrict the router's admin
  page to the LAN subnet if it has such a setting (keep its access from the
  internet off), and in the NAS's firewall allow the LAN, and from the VPN
  subnet only the media server's port.
- Home Assistant's phone app: `http://<node-ip>:8123` once ufw lets the VPN
  subnet in (install step 2). Since version 2025.11 the app opens a plain
  HTTP address only on the home network, unless its connection security
  level is lowered: on Android, count a VPN connection as the home network
  (it can't tell which VPN); iOS can't, so choose the less secure level
  there, and connect the VPN before opening the app (see the next part).

Media server (Jellyfin or Emby; the settings below are Emby's names):

- Point the apps at the NAS's address, `http://<nas-ip>:8096`, as on the
  LAN; the SSO sign-in is for browsers (`https://media.<domain>`).
- Network settings: LAN networks = the LAN subnet and the VPN subnet, and
  remote connections off, so VPN clients count as local and remote clients
  are refused (a second line of defence: still keep UPnP and port forwards
  off). Local clients get no bitrate limit; on a slow home upload, set the
  quality in each app. (The other way, leaving the VPN subnet out and
  setting a remote bitrate limit, needs remote connections on.)
- Connect the VPN before opening the app (or keep it always on): without
  it, or on a foreign network that uses the same subnet as home, the app
  sends its login in plain HTTP to whatever answers at that address. A LAN
  subnet other than `192.168.0.x` or `192.168.1.x` avoids most clashes.

With the node off: the VPN and the media server by its address keep
working. The names don't (Traefik, AdGuard and Keycloak run on the node),
and while connected the phone has no DNS at all (its DNS server is the
node): disconnect to browse.

Keep the house closed:

- Never forward ports 80/443 to the node: with `global.lanCIDRs` the LAN-only
  routes still refuse that traffic, but every app would be on the internet
  without Cloudflare in front, and without `global.lanCIDRs` the LAN-only
  devices would be too.
- UPnP (automatic port mapping) off on the router, Emby's automatic port
  mapping off, the NAS's relay or remote-access service and its own router
  configuration (UPnP) off, and the router's own remote-access features
  (cloud or file access from the internet, web admin from the WAN) off.
  Only the VPN's port is forwarded.

Test from mobile data (Wi-Fi off):

1. VPN off: `https://media.<domain>` answers 404 (the tunnel), the apps
   show the SSO sign-in, and the router's dynamic DNS name answers nothing
   except on the VPN's port: try 80, 443, 8096, 8123, the NAS's admin ports
   (such as 5000/5001) and the router's web admin port
   (`curl -m 5 http://<ddns-name>:8096/` times out).
2. VPN on: `https://media.<domain>` shows the SSO sign-in, then the media
   server; `https://router.<domain>`, `https://nas.<domain>` and
   `https://auth.<domain>/admin/` answer 403. Traefik's access log shows
   the phone with its VPN address:
   `kubectl -n kube-system logs deploy/traefik | grep '"ClientHost":"10\.8\.0\.'`. If
   the router, the NAS or `/admin` open over the VPN, or the log shows a
   LAN address instead, the server is bridging (TAP) or hiding its clients
   behind its own address: switch it to routed mode (TUN) with a subnet of
   its own, or keep the VPN off.
3. VPN on: the media app plays from `http://<nas-ip>:8096`; the router's and
   the NAS's admin pages by address don't open.

## Blocking banned IPs (CrowdSec bouncer)

CrowdSec only records its decisions; blocking is a bouncer's job. With
`k3s.crowdsecBouncer.enabled: true` (it needs `k3s.manageTraefik` and
`crowdsec.enabled`), Traefik runs CrowdSec's bouncer plugin
([crowdsec-bouncer-traefik-plugin](https://github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin)
v1.8.3) on its `websecure` entry point, so every HTTPS route answers 403 to
an address CrowdSec bans: bans from its own detection (4 hours, the
`duration: 4h` of the profiles in `values.yaml`'s
`crowdsec.config.profiles.yaml`), bans added with `cscli`, and
CrowdSec's community blocklist, tens of thousands of addresses seen
attacking other CrowdSec users. The plugin fetches new and lifted bans every
`k3s.crowdsecBouncer.updateIntervalSeconds` (30) and answers from memory, so
requests never wait for CrowdSec.

- Which address it checks. Through the Cloudflare Tunnel: the last
  `X-Forwarded-For` entry outside `global.podCIDR`. Cloudflare appends the
  visitor's address to whatever the visitor sent, so that entry is the
  visitor's, never one the client picked. CrowdSec's Traefik parser takes the
  same entry from the access log, which is JSON for that reason: in the
  common log format a client could write the start of a made-up log line
  into `X-Forwarded-For` and have CrowdSec blame any address it likes. From
  the LAN: the connection's own address, since Traefik drops forwarded
  headers from anyone outside the pod network.
- Clients that reach Traefik directly on the LAN or VPN are never blocked:
  addresses in `k3s.crowdsecBouncer.clientTrustedIPs` pass without a check,
  even if someone bans one by hand. By default that's the private ranges:
  the LAN, VPN clients that reach it with a private address, and the pods.
  CrowdSec already ignores private addresses in what it detects.
- House devices that come in through the tunnel are judged like any
  visitor, by the address Cloudflare sees: the house's public address (or,
  with iCloud Private Relay, the relay's). A device does that when it looks
  the app names up somewhere other than AdGuard: a browser using DNS over
  HTTPS, Android's Private DNS, iCloud Private Relay, or an app set up with
  only the public URL. One ban on the house's public address then blocks
  all of those devices on every app until it expires (4 hours for
  CrowdSec's own).
  Such a ban can come from a few failed Home Assistant logins on one of
  them (Home Assistant logs the address Cloudflare reports), or from a
  community-blocklist entry left on a reused dynamic address. Ways to avoid
  it: keep the devices on AdGuard (for example, have AdGuard block
  `use-application-dns.net`, which turns off Firefox's default DNS over
  HTTPS, and `mask.icloud.com` and `mask-h2.icloud.com`, which turn off
  iCloud Private Relay on the network); if the house's public address is
  static, add it to `clientTrustedIPs` in `values.local.yaml` (keeping the
  private ranges), or to a CrowdSec allowlist (`cscli allowlists create`,
  then `cscli allowlists add`; it also keeps the address out of the
  community blocklist); if it changes, a CrowdSec postoverflow whitelist
  (`crowdsec.config.postoverflows`) with the expression
  `evt.Overflow.Alert.Source.IP in LookupHost("<your DDNS name>")` keeps
  CrowdSec's own detection from banning it.
- What it doesn't cover: plain HTTP (it only redirects to HTTPS), Home
  Assistant's port 8123, DNS, MQTT and the other ports that don't go through
  Traefik, and tunnel hostnames that `cloudflared.extraIngress` sends
  somewhere other than Traefik (they're public, and unprotected by the
  bouncer). Bans are matched address by address, as CrowdSec writes them:
  Range bans (`default_range_remediation`) and AS or Country decisions
  aren't enforced, and an IPv6 visitor banned on one address passes from
  any other address in its /64.
- CrowdSec's Traefik scenarios never see a request whose access-log line is
  over 16 KiB, for example one with a padded User-Agent or a long URL:
  containerd splits longer container log lines (at 16 KiB by default), and
  CrowdSec doesn't join the pieces, so neither parses. A deliberate attacker
  can avoid CrowdSec's own Traefik-based bans that way. Home Assistant's
  login detection, which reads Home Assistant's log, and the community
  blocklist still apply.
- A remote visitor whose address is on the community blocklist (shared
  mobile and VPN addresses can be) gets 403 too.
  `cscli decisions list -a --ip <address>` shows why;
  `cscli decisions delete --ip <address>` lifts it, though the next
  blocklist download may bring it back.

Turning it on, in `values.local.yaml`:

    k3s:
      crowdsecBouncer:
        enabled: true

The upgrade restarts Traefik in place, as does each later change to a
`k3s.crowdsecBouncer` setting, since Traefik reads them only when it starts.
Every app is unreachable meanwhile: for about a second on the LAN, and for
10 to 20 seconds through the tunnel (cloudflared goes through Traefik's
Service, which waits until the new pod is ready). Turning the bouncer off,
or `helm rollback` to 0.3.0, also gives 404 on every HTTPS route, the LAN
included, for 5 to 10 seconds before that restart: Helm deletes the
Middleware at once, while the running Traefik still uses it until k3s
restarts Traefik. The plugin comes with the chart
(`files/crowdsec-bouncer-plugin`, handed to Traefik in a ConfigMap), so
Traefik never downloads it and starts the same without internet access. It
adds some 20 to 40 microseconds of CPU per request, and about 1.3 KiB of
memory per ban Traefik holds (some 30 MiB for 24,000 bans, a typical
community blocklist): leave room for that if you give Traefik a memory
limit.

Check that Traefik fetches from CrowdSec:

    kubectl -n smarty-home exec deploy/smartyhome-lapi -- cscli bouncers list

One row shows Type `Crowdsec-Bouncer-Traefik-Plugin`, Version `v1.8.3`,
Traefik's pod address and a Last API pull at most `updateIntervalSeconds`
old. It's `traefik` at first (until the first pull, only Name, Valid and
Auth Type are filled in); each Traefik pod has a new address, for which
CrowdSec adds a row `traefik@<address>` with the same key. The rows of
earlier pods stay, with an old Last API pull; they're harmless.
`cscli bouncers prune -d 1h` deletes the rows idle for an hour, `traefik`
too once it's idle (the LAPI adds it back at its next start); the current
pod's row keeps working.

To try it, ban a test address and send a request the way cloudflared does,
from a throwaway pod: pods are in the pod network, so Traefik takes their
`X-Forwarded-For`. `203.0.113.7` stands for the visitor, `198.51.100.1` for
a fake entry the visitor sent.

    kubectl -n smarty-home exec deploy/smartyhome-lapi -- cscli decisions add --ip 203.0.113.7 -d 2m -R "bouncer test"
    # after up to updateIntervalSeconds, this prints 403:
    kubectl run bouncer-test --rm -i --restart=Never --image=curlimages/curl:8.11.1 -- \
      curl -sk -o /dev/null -w '%{http_code}\n' -H 'X-Forwarded-For: 198.51.100.1, 203.0.113.7' \
      --connect-to home.<domain>:443:traefik.kube-system.svc.cluster.local:443 https://home.<domain>/
    # lift the ban (otherwise it ends after 2 minutes); the request then gets the sign-in redirect (302) again
    kubectl -n smarty-home exec deploy/smartyhome-lapi -- cscli decisions delete --ip 203.0.113.7

Or ban the public address of a phone on mobile data (it comes through the
tunnel): every app answers 403 on the phone, while the LAN keeps working.

While CrowdSec is down (stopped, restarting, or not up yet after a reboot,
when Traefik often starts first), Traefik keeps serving and never blocks a
clean address. Bans it already fetched stay in force until they expire; new
and lifted bans wait until CrowdSec answers again. A Traefik that started
while CrowdSec was down has no bans until its first successful fetch. Each
failed fetch logs a warning:
`kubectl -n kube-system logs deploy/traefik | grep -i crowdsec`.

What does take every HTTPS route down (Traefik answers 404 on all of them,
the LAN included, as the bouncer is part of every route) is a bouncer that
can't be built: its Middleware `crowdsec-bouncer` in kube-system deleted
(the routes come back when it's recreated), a plugin option the plugin
refuses (the chart checks the values it takes from you), or a plugin
Traefik can't load. That last one can come with a k3s upgrade: it brings
its own Traefik, while the chart's plugin stays the same (it was checked
with Traefik 3.7.19). After each k3s upgrade, check the plugin loaded:

    kubectl -n kube-system logs deploy/traefik | grep -i -E 'plugins (loaded|are disabled)'

`Plugins loaded.` is fine. `Plugins are disabled because an error has
occurred` means every HTTPS route is down until you set
`k3s.crowdsecBouncer.enabled: false` and upgrade, or bring in a plugin
release that works with that Traefik
(`bash tools/update-crowdsec-bouncer-plugin.sh <tag>`) and upgrade.

Traefik's pod needs the ConfigMap `crowdsec-bouncer-plugin` and the Secret
`crowdsec-bouncer-key` in kube-system: a running Traefik carries on without
them, but a new Traefik pod doesn't start (ports 80 and 443 stay closed)
until they're back. They come with the chart, as does the Middleware, and
`helm upgrade` restores them.

The key: the chart generates it once into the Secret `crowdsec-bouncer-key`
in the release namespace (kept on uninstall) and copies it to kube-system,
where Traefik reads it from a mounted file. CrowdSec's LAPI registers the
bouncer `traefik` with it when it starts (`BOUNCER_KEY_traefik` in
`crowdsec.lapi.env`). The key is in no value, Middleware or log. That
entry and the Secret are there whenever CrowdSec is on, so the bouncer is
registered before you turn it on, and the upgrade that brings them restarts
the LAPI once, bouncer on or not. If you set `crowdsec.lapi.env` in your own
values, keep that entry: the chart refuses to render without it while the
bouncer is on.

The LAPI registers a name only once and keeps that first key. The key in
the Secrets changes if both copies are deleted before an upgrade, or if a
render made without the cluster (`helm template`, a client-side
`--dry-run`, which draws a new key every time) is applied. Nothing shows at
first: the running Traefik keeps the key it read when it started. At its
next restart (a reboot, a k3s upgrade, a `k3s.crowdsecBouncer` change) it
reads the new key, which the LAPI refuses: its log shows `403` for
`/v1/decisions/stream`, Traefik's shows a warning with `updateFailure`
every `updateIntervalSeconds`, and `cscli bouncers list` shows no recent
pull. From then on Traefik has no bans at all, the community blocklist
included, and lets everyone through until you register the current key
(deleting `traefik` also deletes its `traefik@<address>` rows):

    kubectl -n smarty-home exec deploy/smartyhome-lapi -- cscli bouncers delete traefik
    kubectl -n smarty-home rollout restart deploy/smartyhome-lapi
    kubectl -n kube-system rollout restart deploy/traefik   # Traefik reads the key only when it starts

## Cluster DNS

On k3s, pods resolve names outside the cluster through k3s's CoreDNS, which
forwards them to the nameservers listed in the node's resolv.conf **as they
were when the CoreDNS pod started**. If the node listed only the router at
that moment, every pod depends on the router's DNS, and with a single
upstream each refusal or timeout reaches the app as a failed lookup ("DNS
server returned general failure", SERVFAIL). Check where CoreDNS forwards:

    P=$(kubectl -n kube-system get pod -l k8s-app=kube-dns -o jsonpath='{.items[0].metadata.name}')
    kubectl get --raw "/api/v1/namespaces/kube-system/pods/$P:9153/proxy/metrics" \
      | grep -E '^coredns_proxy_request_duration_seconds_count'

`k3s.clusterDNS.enabled: true` sets the upstreams in the ConfigMap
`kube-system/coredns-custom`, which k3s's Corefile imports ahead of its own
`forward . /etc/resolv.conf` (k3s v1.32.10, v1.33.6, v1.34.2 or later) and
leaves alone on restarts and upgrades. No root and no restart: CoreDNS
reloads it within about a minute.

- Internet names go to `k3s.clusterDNS.upstreams` (1.1.1.1 and 9.9.9.9;
  when one fails, CoreDNS asks the other), not through AdGuard. AdGuard's
  blocklists change daily, and AdGuard answers a blocked name with 0.0.0.0,
  which CoreDNS can't tell from a real answer: an app's cloud connection
  would break silently.
- With `adguard.privateResolvers` set, the router's DHCP domains
  (`adguard.localDomains`) and the reverse lookups of `global.lanCIDRs` go
  to AdGuard, which asks the router, so pods name LAN devices as the LAN
  does. They get no public fallback: public DNS would answer any name under
  your domain with its wildcard record.
- Names under `global.domain` resolve as they do outside the house: apps
  call each other through Services, not these names.

Don't list an address of the cluster (`global.podCIDR`,
`global.serviceCIDR`) or a loopback address as an upstream: the render
stops, because CoreDNS would query itself, detect the loop at its next start
and stop, taking down every lookup in the cluster. Don't add your own
`cache`, `loop` or `errors` lines to `coredns-custom`, for the same reason.
To check it took effect, run the metrics command above: requests now go to
the new upstreams, and the old one's counters stop growing. To go back, set
`k3s.clusterDNS.enabled: false` and upgrade; CoreDNS reloads k3s's own
forward.

## Landing page (Homepage)

`https://home.<domain>` lists every app with an up/down dot (from inside the
cluster), its pods' state and CPU/memory, and live numbers from AdGuard,
NetAlertX and Frigate. Devices on the LAN (router, NAS) go in
`global.lanDevices` (see LAN devices); other links in `homepage.bookmarks`.
For the Home Assistant widget, create a long-lived token (HA > your profile >
Security), then paste it at the hidden prompt (as for the Cloudflare token
under Certificates, it stays out of the shell history):

    bash -c 'read -rsp "Home Assistant token: " t && echo && printf %s "$t" | kubectl -n smarty-home create secret generic homepage-homeassistant --from-file=token=/dev/stdin'
    helm upgrade smartyhome . -n smarty-home -f values.local.yaml

The Matter link pre-fills the dashboard's one-time server prompt with
`wss://matter.<domain>/ws`; press OK once per browser.

With the SSO on, the top right shows who is signed in and Sign out (see
Signing out); `homepage.account.enabled: false` leaves them out.

## Homepage as a sidebar

Off by default. With `global.sidebar.enabled: true`, clicking an app on
`https://home.<domain>` loads it next to Homepage in the same window, and
Homepage shrinks to a sidebar on the left (only the links; the widgets come
back with `homepage.sidebar.widgets: true`):

    global:
      sidebar:
        enabled: true

- **Shown in the page:** Home Assistant, Frigate, Matter, AdGuard and
  NetAlertX (`embed: true` in `homepage.groups`). They keep their dashboard
  groups.
- **Opens in a new tab:** everything else, gathered in one last group,
  "Opens in a new tab" (`homepage.sidebar.newTabGroup`), with a new-window
  icon after each name and a tooltip. That is "My account" and "Keycloak
  admin" (Keycloak refuses to be framed, and the address bar should show
  `auth.<domain>` where passwords are typed), ntfy (browsers refuse the
  notification prompt inside a frame), the LAN devices without
  `embed: true` (most device pages refuse to be framed) and every bookmark
  (an `http://` device can't be shown inside an `https://` page, and a
  device with a self-signed certificate or its own login doesn't work in a
  frame either).
  Bookmarks are shown as cards in that group instead of the bookmark list;
  an `abbr` without an `icon` is dropped there.
- **Toolbar above the app:** hide/show the sidebar, the app's name and
  loading state, open the app in a new tab, reload it (back to its start
  page), close it (back to the full dashboard). Ctrl/Cmd/middle-click on a
  link still opens a new tab. Quick Launch (start typing on the dashboard)
  opens apps in the page too; an address typed there that isn't one of
  these apps opens in a new tab.
- **Address bar:** `https://home.<domain>/#app=Frigate` reopens that app, so
  a reload or a bookmark keeps it; the browser's Back button closes it.
- **Slow or blank app:** after `homepage.sidebar.loadTimeout` seconds (20)
  without the app loading, a notice offers to open it in a new tab.
- **Narrow windows** (under 48rem, phones): the dashboard stays as it is;
  an app opens over the whole window, with the same toolbar.
- **Sign out:** while an app is open, the strip at the top of the sidebar
  shows Sign out and who is signed in; with the sidebar hidden or in a
  narrow window, the sign-out icon at the right of the toolbar does the
  same after asking first (see Signing out).
- **Sign-in:** an app whose SSO login has ended would be sent to Keycloak's
  sign-in page, which refuses to be framed. When an app opens or loads, or
  the window gets the focus back, the page asks Homepage (same session)
  whether the login is still valid. If not, it reloads itself, so the
  sign-in happens in the window, and reopens the app afterwards. It does so
  at most once a minute; after that it shows "Your sign-in has expired".

How the apps allow it: browsers only show a page in another site's frame
if the page allows it. With the sidebar on, the routes with
`route.embed: true` (Home Assistant, Frigate, Matter, AdGuard, NetAlertX;
each app's own values) send `Content-Security-Policy: frame-ancestors 'self'
https://home.<domain>` through a Traefik Middleware (`homepage-frame`,
`global.sidebar.middleware`): only Homepage and the app itself may frame
them. Before, any page could frame the apps that sent no such header; now
only Homepage can. The Middleware also removes `X-Frame-Options`, which only
Home Assistant sends (`SAMEORIGIN`, its "Send X-Frame-Options" setting) and
which can't name another site. Home Assistant's own setting stays on, so
`http://<node-ip>:8123` keeps the header. The Middleware replaces an app's
own `Content-Security-Policy`, so routes leave it off on the paths in
`route.ownCspPaths` (Home Assistant: `/api/indi_allsky/media/`, which sends
`sandbox`). Keycloak's route (`auth.<domain>`) never gets it. The SSO cookie
stays `SameSite=Lax`: Homepage and the apps are the same site, so the
browser sends it inside the frame.

First use inside the frame:

- Home Assistant: with `homeassist.route.ssoLogin: true` the SSO login
  signs you in (see Signing in to Home Assistant). Otherwise, or without a
  Home Assistant user for your Keycloak username, tick "Keep me logged in"
  at its login, or it asks again at every reload of the frame.
- Matter: if the dashboard's one-time server prompt doesn't appear inside
  the frame, open Matter once in a new tab (toolbar) and press OK there;
  the frame then uses the saved address.
- Frigate's logout button, inside the frame, opens Homepage's
  `#sign-out` there, which signs the whole window out as Sign out does (see
  Signing out). With a `frigate.proxyAuth.logoutUrl` of your own that
  leaves Homepage, the frame turns blank instead (Keycloak's sign-in page
  refuses to be framed) until the sign-in check above reloads the window,
  within a few seconds.
- Microphone (Home Assistant Assist, Frigate two-way talk): add
  `microphone` to `homepage.sidebar.allow`.

Changing which links open where: `embed` on an app in `homepage.groups`
(Helm replaces lists whole, so copy the list from
`charts/homepage/values.yaml` into your values), together with
`<app>.route.embed` for apps of this chart; `embed: true` on a bookmark
for an `https://` page under `<domain>` that allows Homepage to frame it.
Turning the sidebar on or off restarts Homepage (its config changes).

## Home Assistant setup checklist

- Owner first: on a new install, create the owner (onboarding) right away at
  `http://<node-ip>:8123`. Onboarding needs no login, so until the owner
  exists anyone who gets through `assistant.<domain>` can create it: only SSO
  users while the route has SSO (`homeassist.route.sso` and
  `global.sso.enabled`, the default), but anyone without SSO, and the
  internet too with `cloudflared` on.
- Reverse proxy: Home Assistant 2026.8+ answers requests through Traefik with
  HTTP 400 until Settings > System > Network > HTTP server has "Trust
  X-Forwarded-For" on and the pod network (`global.podCIDR`, `10.42.0.0/16`)
  as a trusted proxy. It keeps both there, not in `configuration.yaml`. While
  the route is on (`homeassist.route.enabled` and `global.enableTraefikRoutes`)
  and `homeassist.trustProxy` is `true` (the default), the chart's init
  container sets both each time the pod starts (a restart from Home
  Assistant's UI doesn't run it), unless one of them is already set: a choice
  saved in the UI, "off" included, is kept. So on an existing install that
  already has either one set, check on that page that trust is on and
  `10.42.0.0/16` is listed. A new install only gets them written when the
  image uses the settings format the chart knows (Home Assistant 2026.12's).
  Otherwise the init container's log says so: restart the pod once after
  Home Assistant's first start, and if the log then says "unknown format",
  set them by hand. With `trustProxy: false`, always set them by hand. Do
  that at `http://<node-ip>:8123`, which works either way.
- Client IPs: on k3s, Home Assistant sees real client IPs only with
  `k3s.manageTraefik: true`. Without it, every request through Traefik, the
  Cloudflare Tunnel included, arrives from a pod IP and counts as local
  network: "local network only" users and `local_only` webhooks then work
  from the internet. Either way every pod is a trusted proxy, so don't add
  Home Assistant's `trusted_networks` login.
- SSO login (optional): to have the SSO login sign people in to Home
  Assistant, set `homeassist.route.ssoLogin: true` and give each person's
  Home Assistant user (Settings > People > Users) the same username as
  their Keycloak username, or map the names with `homeassist.route.ssoUsers`
  (see Signing in to Home Assistant). Others keep Home Assistant's login.
  Check it: signed in to Homepage, open Home Assistant; it should show your
  user without a login page. If it asks for a login, see why in its log
  (`kubectl -n smarty-home logs deploy/homeassist | grep smarty_sso`):
  "SSO login off (...)" or "SSO user ... has no active Home Assistant
  user". A working one logs nothing there but the custom-integration
  warning (its "SSO login on" line is at INFO, which Home Assistant doesn't
  log by default).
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
  pass the SSO login in front of `assistant.<domain>`. Over a VPN, the app
  needs its connection security level set (see Away from home (VPN)).
- Phone (ntfy): install the ntfy app, add server `https://ntfy.<domain>`, log
  in as `phone` with the password from the `phone-password` key, and subscribe
  to `home-alerts` and `home-security`. That login can only read the `home-*`
  topics. Don't use the admin password on phones: an admin can publish to every
  topic, so a lost phone could send fake security alerts. A phone already
  logged in as `admin`: Settings > Manage users (Android) or Settings > Users
  (iPhone), tap the `ntfy.<domain>` user and change it to `phone` with the
  phone password. Needs the Let's Encrypt certificate (the app rejects
  self-signed ones) and the phone on AdGuard's DNS.

  Lost a phone: delete the phone keys from the Secret and upgrade. The upgrade
  generates a new phone password and restarts ntfy, which then refuses the
  old one (the next upgrade restarts ntfy once more). Enter the new
  `phone-password` on the other phones.

      kubectl -n smarty-home patch secret ntfy-credentials --type=json -p '[{"op":"remove","path":"/data/phone-password"},{"op":"remove","path":"/data/phone-hash"}]'
      helm upgrade smartyhome . -n smarty-home -f values.local.yaml

  The same works for the admin (`admin-password`, `admin-hash`). A password
  change doesn't end logins made in the ntfy web app, which are tokens: list
  them with `kubectl -n smarty-home exec deploy/ntfy -- ntfy token list phone`
  and delete one with `kubectl -n smarty-home exec deploy/ntfy -- ntfy token remove phone <token>`.

## Signing in to Home Assistant

Home Assistant has no single sign-on of its own, and unlike Frigate it can't
take the user from a proxy header. With `homeassist.route.ssoLogin: true`
(off by default) the chart adds that, and the SSO login also signs you in to
Home Assistant at `https://assistant.<domain>` and in the sidebar: no second
login page. It applies only while Home Assistant's route exists and sits
behind the SSO (`homeassist.route.enabled`, `homeassist.route.sso`,
`global.sso.enabled`, `global.enableTraefikRoutes`). In `values.local.yaml`:

    homeassist:
      route:
        ssoLogin: true
        ssoUsers:             # only for people whose names differ
          jane: jane.doe      # Keycloak username: Home Assistant username

You are signed in as the Home Assistant user whose username (Settings >
People > Users) is your Keycloak username, or the one `ssoUsers` maps it
to. The names must match exactly (both are lower case).

- An SSO user without an active Home Assistant user of that name gets Home
  Assistant's own login page, behind the SSO as before, and Home Assistant
  logs a warning naming that SSO user once (until it restarts). The chart
  never creates or changes Home Assistant users; admin rights stay as set
  there.
- A user who turned on Home Assistant's own two-step verification (Profile >
  Security) is still asked for its code.
- The phone app and `http://<node-ip>:8123` keep Home Assistant's login.
- Home Assistant's Log out signs you straight back in. Use Homepage's Sign
  out instead, which also clears Home Assistant's login stored in the
  browser (see Signing out).
- On the LAN, Home Assistant keeps the login in the browser ("Keep me logged
  in" is preselected for local addresses). From the internet (Cloudflare
  Tunnel, with `k3s.manageTraefik: true`) it doesn't, so every load of the
  page signs in again, silently, and adds a login to the user's list under
  Profile > Security (each expires after 90 days unused).
- A login made this way works through the route only while the same SSO
  user is signed in. Homepage's Sign out ends that user's logins made this
  way (see Signing out), so the next person starts afresh. If someone else
  signs in to the SSO in the same browser without it (after the bare
  sign-out address, or an SSO login that expired), Home Assistant ends the
  previous user's login the moment the browser uses it for the new SSO user
  (a page that loads, reconnects or makes a request, or the renewal every 30
  minutes) and signs the new user in; that also closes the previous user's
  pages still open in the browser once they reconnect. A page left open
  that does none of that keeps the previous user's control until it does.
  Home Assistant counts each login ended this way, also by Sign out for
  the user's other browsers, as a failed login attempt: a warning "Login
  attempt or request with invalid authentication" in its log and a "Login
  attempt failed" notification, from the household's own address.
- Keycloak users can't change their own username (realm setting "Edit
  username", off by default). Keep it off: the username decides which Home
  Assistant user someone becomes.
- Needs Home Assistant 2026.11 or later. With an older
  `homeassist.image.tag`, Home Assistant logs an error and keeps its own
  login.

How it works: the chart ships a small Home Assistant integration,
`smarty_sso` (`charts/homeassist/files/custom_components/smarty_sso`,
written for this chart under its GPL 3.0 (or later) licence, built on Home
Assistant's login provider API). It is mounted read-only at
`/config/custom_components/smarty_sso` and configured by the chart's
package `packages/smarty/smarty_sso.yaml`, so `configuration.yaml` needs no
change as long as it loads the chart's packages: the one the chart seeds
does (`homeassistant: packages: !include_dir_named packages`); an older one
needs that line (see Upgrading from 0.0.x). Turning it on or changing
`ssoUsers` restarts Home Assistant. Home Assistant then logs a warning at
every start that it loaded a custom integration.

After the SSO check, Traefik passes oauth2-proxy's
`X-Auth-Request-Preferred-Username` (replacing any copy the browser sends;
see Signing in to Frigate), and the `homeassist-sso-login` Middleware adds a
generated secret (Secret `homeassist-sso`, key `proxy-secret`, also given to
Home Assistant). Home Assistant's login page offers the SSO login, first and
without a form, only to a request that comes straight from the pod network
(`global.podCIDR`; the connection's address, not `X-Forwarded-For`),
carries that secret and names an existing user. No other request sees it,
and Home Assistant refuses to start it for them.

Why the secret: every pod is in the pod network, and a process on the node
can connect from it too. Without the secret, any of them could claim any
Home Assistant user, as on Frigate's internal port, but here with Home
Assistant's rights (locks, garage doors, admin). With it, they also need
the secret. Like the AdGuard and NetAlertX Middlewares,
`homeassist-sso-login` holds it in plain text, with the same exposure (see
Signing in to AdGuard and NetAlertX). To rotate it, delete the key and
upgrade (Home Assistant restarts with the new one):

    kubectl -n smarty-home patch secret homeassist-sso --type=json -p '[{"op":"remove","path":"/data/proxy-secret"}]'
    helm upgrade smartyhome . -n smarty-home -f values.local.yaml

Why off by default: Frigate, AdGuard and NetAlertX sign SSO users in with
features of their own, but here the chart puts code of its own into Home
Assistant's login, the app that opens locks and doors, and it relies on
internals of Home Assistant that a release may change (then the SSO login
quietly stays off and Home Assistant's own login is back). Why not an
existing integration: `hass-auth-header` is archived and fails every login
on Home Assistant 2026.12, the password login included; the OpenID Connect
integrations move the phone app and `http://<node-ip>:8123` off Home
Assistant's normal login.

Turning it off (`ssoLogin: false`, or the route without the SSO) keeps the
integration loaded but off while Secret `homeassist-sso` exists (it is kept,
also on uninstall): it signs no one in, and the browsers it signed in get
Home Assistant's login page at their next renewal. To remove it completely,
delete that Secret and upgrade again. Browsers it signed in then get errors
from Home Assistant until their site data for `assistant.<domain>` is
cleared: Homepage's Sign out does that (with `assistant` in
`global.sso.signOut.clearStorage`), or the browser's site settings.
(`helm template`, which can't see the Secret, leaves the off integration
out.)

## MQTT (Mosquitto)

Every client logs in as its own user (`mosquitto.auth.users`) with a
generated password from the `mqtt-credentials` Secret (key = user name). It
may only use the topics that `mosquitto.auth.acl` lists for that user. A
user without rules can log in but can't publish or receive anything. The
defaults:

| User | Rules | Why |
|---|---|---|
| `homeassistant` | `readwrite #` | The controller: reads every device and sends commands such as `frigate/<camera>/detect/set` |
| `frigate` | `readwrite frigate/#` | Publishes, and takes commands, only under its `topic_prefix` |
| `netalertx` | `write` on `homeassistant/sensor/#`, `homeassistant/binary_sensor/#`, `homeassistant/device_tracker/#` and `system-sensors/#` | Only publishes: Home Assistant discovery and device states |
| `ratgdo` | `write ratgdo/+/status/#`, `read ratgdo/+/command/#`, `write` on `homeassistant/cover/#`, `/light/#`, `/lock/#` and `/binary_sensor/#` | Garage-door board on the MQTT firmware (see below) |

A rule is `"<access> <topic filter>"`. The access is `read`, `write`,
`readwrite` or `deny` (deny wins over the others). `+` matches one whole
topic level and `#` matches all the levels after it. Quote every rule:
YAML reads an unquoted ` #` as a comment. A malformed rule stops the
install with an error, and the broker restarts when the rules change.

The broker drops a publish the user isn't allowed without logging it (only
`log_type debug` shows it), and never delivers what the user may not read.
A device that connects but whose entities don't appear, or stay unknown or
unavailable, in Home Assistant is probably missing a rule. NetAlertX
doesn't re-send a discovery config it has already sent, so after adding
its rule use NetAlertX's Integrations > Plugins > MQTT > Objects > Delete
all.

To add a device, put its user and rules in `values.local.yaml`. `users` is
a list, so repeat the default users. `acl` is merged by user name: list only
the users you add or change; a user's list replaces its default rules as a
whole:

    mosquitto:
      auth:
        users: [homeassistant, frigate, netalertx, ratgdo, mydevice]
        acl:
          mydevice:
            - "readwrite mydevice/#"           # its own topics
            - "write homeassistant/sensor/#"   # Home Assistant discovery, if it uses it
            - "read homeassistant/status"      # if it re-sends discovery when HA restarts

Then run `helm upgrade smartyhome . -n smarty-home -f values.local.yaml`.
Read the password with `s mqtt-credentials mydevice` (see First logins) and
enter the broker, port 1883, the user and the password in the device. A user
name may only use ASCII letters, digits, `-` and `_`. Devices outside the
cluster reach the broker at `<node-ip>:1883`, which needs
`mosquitto.lan.enabled: true`.

To remove a default user (e.g. `ratgdo` if no board runs the MQTT
firmware), leave it out of `users` and drop its rules with a null,
otherwise the install stops with an error:

    mosquitto:
      auth:
        users: [homeassistant, frigate, netalertx]
        acl:
          ratgdo: null

ratgdo with the MQTT firmware: set `mosquitto.lan.enabled: true`, then fill
in the board's setup page:

- MQTT server IP: `<node-ip>`
- MQTT server port: 1883
- MQTT server username: `ratgdo`
- MQTT server password: `s mqtt-credentials ratgdo`
- MQTT Topic Prefix: `ratgdo/` (with the trailing slash)
- Device Name (also the web config username): letters, digits, - or _
  only, and different for each board, e.g. `garage`
- Home Assistant Discovery Prefix: leave it at `homeassistant`

If you use another prefix, change `mosquitto.auth.acl.ratgdo` to match.
With the ESPHome firmware the board doesn't use MQTT.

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

## Signing in to Frigate

With `frigate.route.ssoLogin: true` (the default), the SSO login at
`https://nvr.<domain>` also signs you in to Frigate: no second login page.
Frigate uses its proxy authentication. After the SSO check, Traefik passes
oauth2-proxy's `X-Auth-Request-*` headers to Frigate, and replaces any copy a
browser sends of the ones listed in the sso chart's ForwardAuth
`authResponseHeaders`. Frigate takes the username from
`X-Auth-Request-Preferred-Username` (your Keycloak username) and gives every
SSO user the `admin` role, since every SSO user is a household member.
Frigate's logout button opens `https://home.<domain>/#sign-out`, which runs
Homepage's Sign out for the whole window, also from the sidebar's frame
(see Signing out). That needs Homepage's Sign out
(`homepage.account.enabled`, Homepage behind the SSO; the chart's notes
after an install or upgrade say when it's missing): otherwise, or to go
elsewhere, set `frigate.proxyAuth.logoutUrl`, for example to the bare
sign-out address in Signing out.

It applies only while Frigate's route exists and sits behind the SSO
(`frigate.route.enabled`, `frigate.route.sso`, `global.sso.enabled`,
`global.enableTraefikRoutes`). Otherwise Frigate keeps its own login.

To give some users less access, use Keycloak groups:

    frigate:
      proxyAuth:
        defaultRole: viewer          # live view and recordings, no settings
        roleMap:
          admin: ["/household"]      # Keycloak group, full path

Role names are lowercase and case-sensitive: `admin`, `viewer` or a custom
role from Frigate's `auth.roles`. Frigate quietly ignores an unknown role:
an unknown `defaultRole` becomes `viewer`, and a `roleMap` entry with an
unknown role is skipped, so its members get `defaultRole` (unless another
entry matches them). The init container's log warns about either.

What changes inside the cluster: port 8971 (`frigate:8971`, the pod IP) no
longer asks for a login either. Any pod, host-network pod or process on the
node is let in there as whatever user and role it claims in these headers
(`defaultRole` if it sends none), just as it already gets admin on the
internal port 5000. Neither port is published on the LAN (the Service is
ClusterIP), but a LAN device that routes the pod network through the node
could reach both; a NetworkPolicy would close both. Home Assistant and
Homepage keep using port 5000 unchanged.

How it reaches the live `config.yml`: Frigate's UI owns `config.yml` after
the first start, so an init container (`sso-login`) sets `auth.enabled` and
the chart's `proxy` keys at every start. While ssoLogin is on, the chart owns
all of `proxy.header_map` plus `proxy.default_role` and `proxy.logout_url`.
Values of yours it replaces or removes are recorded and put back when
ssoLogin is turned off (unless you changed the chart's value in the
meantime). Changes to these keys in Frigate's UI last only until the pod
restarts. The rest of the file keeps its values and comments (a comment on a
line, or inside a block, that the chart removes goes with it); when the file is rewritten,
its layout is normalised the way a save in Frigate's UI does it. Before its
first change the file is copied to `/config/config.yml.pre-sso-login.bak`
(kept from then on), and before every change to
`/config/config.yml.sso-login.bak`. The log also warns about a non-empty
`proxy.auth_secret` (Frigate would then refuse every SSO request) and, with
`roleMap`, a `proxy.separator` other than `,` in `config.yml`. See what it
did:

    kubectl -n smarty-home logs deploy/frigate -c sso-login

To turn it off, set `frigate.route.ssoLogin: false` and upgrade: the next
start sets `auth.enabled: true`, removes the chart's proxy keys and puts back
proxy values of yours it had replaced, so Frigate's own login (user `admin`,
see First logins) is back, still behind the SSO. If `config.yml` can't be
read at that point, the pod waits until the file is fixed rather than start
Frigate without its login. Do this before rolling back to 0.1.x or earlier
or removing the `sso-login` init container: older charts never turn
Frigate's login back on, so the live file would keep `auth.enabled: false`.

Frigate's own browser (web push) notifications are registered for its
`admin` user while ssoLogin is on. On a new install that user doesn't exist
until Frigate has started once with its own login on, so until then they
fail silently. Start once with ssoLogin off (see First logins), or use the
ntfy and Home Assistant alerts the chart sets up.

## Default values

The main keys of `values.yaml`; its comments have the details. Each app's
own settings are in `charts/<app>/values.yaml`; set them under the app's key
(e.g. `frigate.cameras`).

| Key | Default | Meaning |
|---|---|---|
| `global.domain` | `YOUR_DOMAIN` | Apps are served at `<subdomain>.<domain>` |
| `global.lanIP` | `YOUR_NODE_IP` | The node's LAN address; AdGuard answers the app names with it |
| `global.lanCIDRs` | `[]` | The LAN's subnets. Set, the LAN-only routes (LAN devices, Keycloak's admin console) let in only these, an allow-list (the safer mode); empty, everyone except the pod network and, on devices without `vpn: true` and on Keycloak's admin console, `global.vpn.subnets`. `global.lanIP` must be inside (see LAN devices > LAN-only or published) |
| `global.vpn.subnets` | `[]` | Client subnets of the router's VPN server: let in by LAN devices with `vpn: true`, refused by the other LAN-only routes. A VPN subnet left out counts as LAN without `global.lanCIDRs` (see Away from home (VPN)) |
| `global.podCIDR` | `10.42.0.0/16` | Pod network (k3s default), trusted for `X-Forwarded-*` headers |
| `global.podCIDRs` | `[]` | Extra pod networks (the IPv6 one on a dual-stack cluster), refused by the LAN-only routes (LAN devices, Keycloak's admin console) together with `global.podCIDR`, which always counts |
| `global.serviceCIDR` | `10.43.0.0/16` | Service network (k3s default); the LAN and VPN subnets must not overlap it |
| `global.enableTraefikRoutes` | `true` | Create the Traefik IngressRoutes |
| `global.traefik` | `traefik.io/v1alpha1`, `websecure`, TLS on | IngressRoute API version, entrypoints and TLS. With Traefik 2, every SSO request after `refreshInterval` checks with Keycloak (see Sessions and revoking access) |
| `global.sso.enabled` | `true` | Keycloak login in front of routes with `route.sso: true`. Turn it off together with `sso.enabled` |
| `global.sso.signOut.returnTo`, `global.sso.signOut.clearStorage` | `home`, `[assistant]` | Signing out: the subdomain Keycloak returns to (Homepage's), and the apps whose browser storage Sign out clears (see Signing out) |
| `global.sidebar.enabled` | `false` | Homepage as a sidebar: apps open next to it in the same window (see Homepage as a sidebar). Needs `homepage.enabled` |
| `global.lanDevices` | `[]` | Devices on the LAN served as `https://<subdomain>.<domain>` with the certificate, an AdGuard name and a Homepage link; LAN-only by default (VPN clients too with `vpn: true`), behind the SSO unless `sso: false` (see LAN devices) |
| `global.storageMode` | `nfs` | App config on NFS (`global.nfs.server`, under `global.configPath`) or `hostPath` (under `global.hostPath` on the node), one directory per app |
| `global.configCapacity` | `10Gi` | Size of each app's config volume (every app gets this much; NFS and hostPath don't enforce it) |
| `global.mediaPath`, `global.mediaCapacity` | `YOUR_MEDIA_PATH`, `15Ti` | NFS export for Frigate's recordings (on `global.nfs.server`) and its size |
| `global.timezone` | `Etc/UTC` | Time zone for every app |
| `global.PUID`, `global.PGID` | `0` | Env vars in the `<release>-configmap` ConfigMap. The Home Assistant and Frigate images ignore them (they run as root); Mosquitto sets its own (1883) |
| `debug.useLocalStore` | `false` | Recordings under `<global.hostPath>/media` instead of NFS, sized `debug.mediaCapacity` (`100Gi`) |
| `k3s.manageTraefik` | `false` | Configure k3s's bundled Traefik (see above); set it to `true` on k3s |
| `k3s.letsencrypt.enabled` | `false` | Let's Encrypt wildcard certificate (see Certificates) |
| `k3s.crowdsecBouncer.enabled` | `false` | CrowdSec's bouncer in Traefik: banned addresses get 403 on every HTTPS route (see Blocking banned IPs). Needs `k3s.manageTraefik` and `crowdsec.enabled`; turning it on restarts Traefik |
| `k3s.crowdsecBouncer.updateIntervalSeconds`, `k3s.crowdsecBouncer.clientTrustedIPs` | `30`, the private ranges | How often the bouncer fetches bans from CrowdSec; the addresses it never blocks (keep the LAN and VPN subnets in it) |
| `k3s.clusterDNS.enabled`, `k3s.clusterDNS.upstreams` | `false`, `[1.1.1.1, 9.9.9.9]` | Set k3s's CoreDNS upstreams (kube-system/coredns-custom) instead of the node's resolvers as of CoreDNS's start; LAN names and reverse lookups go to AdGuard (see Cluster DNS) |
| `<app>.enabled` | `true`; `cloudflared`: `false` | Install the app |
| `homeassist.trustProxy` | `true` | Trust Traefik's `X-Forwarded-For` from `global.podCIDR` in Home Assistant's HTTP settings (set when the pod starts, unless already set in the UI) |
| `homeassist.route.ssoLogin`, `homeassist.route.ssoUsers` | `false`, `{}` | Sign SSO users in to Home Assistant as the user with their Keycloak username, or the one `ssoUsers` maps it to (see Signing in to Home Assistant); the phone app and the node's port keep Home Assistant's login |
| `frigate.route.ssoLogin` | `true` | Sign SSO users in to Frigate through its proxy auth, with roles from `frigate.proxyAuth` (see Signing in to Frigate); `false` shows Frigate's own login behind SSO |
| `mosquitto.auth.users`, `mosquitto.auth.acl` | `homeassistant`, `frigate`, `netalertx`, `ratgdo` and their rules | MQTT users (one generated password each) and the topics each may use (see MQTT) |
| `sso.session.idleTimeout`, `sso.session.maxLifespan` | `168h`, `168h` | An SSO login ends after this long without use, or this long after logging in (see Sessions and revoking access) |
| `sso.session.refreshInterval` | `4m` | How often oauth2-proxy re-checks a login with Keycloak, i.e. how soon removing access takes effect; keep it under 5m |
| `sso.keycloak.loginTheme` | `smarty-home` | Keycloak's sign-in pages in the chart's theme, styled like Homepage; `""` for Keycloak's stock theme (see Sign-in page look) |
| `sso.keycloak.loginThemeMaster` | `true` | The admin console's sign-in (realm master) gets `loginTheme` too |
| `adguard.route.ssoLogin` | `true` | Sign SSO users in to AdGuard as its admin (Traefik adds the admin login after the SSO check); `false` shows AdGuard's own login behind SSO. `adguard.credentials.adminUser` must not contain `:` |
| `adguard.extraHostnames` | `[]` | Extra single labels AdGuard answers with `global.lanIP`, besides the routes and LAN devices it works out itself |
| `netalertx.scanSubnets` | `YOUR_LAN_CIDR --interface=YOUR_NODE_INTERFACE` | Subnet and node interface NetAlertX scans |
| `netalertx.route.ssoLogin` | `true` | After the SSO check, Traefik signs the user in to NetAlertX with its API token (every SSO user is its admin); the node's port keeps the UI password |
| `crowdsecSyslog.sourceRanges` | `[]` (any sender) | Who may send syslog to CrowdSec on UDP 514 |
| `homepage.account.enabled` | `true` | With the SSO on, Homepage shows who is signed in and Sign out (see Signing out) |
| `homepage.devicesGroup` | `Devices` | Homepage group of the LAN devices' links |
| `homepage.sidebar.newTabGroup`, `.width`, `.widgets`, `.loadTimeout`, `.allow` | `Opens in a new tab`, `20rem`, `false`, `20`, `fullscreen; clipboard-write; autoplay` | Sidebar mode: title of the new-tab group, sidebar width, widgets in the sidebar, seconds before the "open in a new tab" offer, the frame's `allow` attribute |
| `<app>.route.embed` | `true` for homeassist, frigate, matter, adguard, netalertx; `false` for ntfy | With the sidebar on, only Homepage (and the app) may frame the app |
