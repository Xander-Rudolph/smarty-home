# Things to know

## What gets deployed

| App | Hostname | Purpose | Notes |
|---|---|---|---|
| Home Assistant | `assistant.<domain>` | Home automation hub | Host network: also `http://<node-ip>:8123` on the LAN |
| Frigate | `nvr.<domain>` | Camera NVR with object detection | Routed to port 8971 only, behind the SSO; SSO users are signed in to Frigate (`frigate.route.ssoLogin`) |
| Intel GPU plugin | none | Gives Frigate the Intel iGPU, unprivileged | Only with `frigate.gpu.mode: devicePlugin` |
| Mosquitto | cluster-internal `mosquitto:1883` | MQTT broker | Password auth for every client (`mqtt-credentials`); each user only reaches the topics `mosquitto.auth.acl` allows it (see MQTT) |
| Matter Server | `matter.<domain>` (dashboard); HA uses `ws://localhost:5580/ws` | Matter controller | Host network (IPv6/mDNS) |
| ntfy | `ntfy.<domain>` | Push notifications to phones | Own accounts and tokens, no SSO (apps can't do browser login) |
| Keycloak + oauth2-proxy | `auth.<domain>` | Single sign-on in front of every app | Realm `smarty-home` (`global.sso.realm`, set before the first install), TOTP enrolment at first login, logins last up to 7 days |
| AdGuard Home | `adguard.<domain>` | DNS, smart-TV/IoT telemetry blocking, local hostnames | DNS on `<node-ip>:53`; the SSO login signs you in as AdGuard's admin (`adguard.route.ssoLogin`) |
| NetAlertX | `netalertx.<domain>` | Device presence and new-device alerts | Host network (ARP scanning); the route signs SSO users in (`netalertx.route.ssoLogin`), the node's port `:20211` keeps its own UI password; publishes devices to MQTT, alerts to ntfy |
| Homepage | `home.<domain>` | Landing page: every app with its status, cluster CPU/memory, device links | Widgets read AdGuard, NetAlertX and Frigate with the apps' own credentials |
| CrowdSec | none | Detects HA/Traefik brute force and router-log scans | Router syslog on UDP 514; records decisions, no bouncer (nothing is blocked) |
| cloudflared | none | Remote access through a Cloudflare Tunnel | Off until the tunnel exists |

Start at `https://home.<domain>`: it links every app. Every web app is
reached by name through Traefik; the only direct port left is Home
Assistant's `:8123`, for its phone app on the LAN.

Routes are host-based (`<subdomain>.<domain>`) on Traefik's `websecure`
entrypoint. Routes with `route.sso: true` pass Keycloak first. Behind it,
Frigate, AdGuard and NetAlertX sign you in as well (`route.ssoLogin`, see
"Signing in to Frigate" and "Signing in to AdGuard and NetAlertX"); Home
Assistant still has its own login. With `k3s.manageTraefik: true` (install
step 4), the chart configures k3s's Traefik: it binds the node's ports
80/443 itself (hostPort), so apps see real LAN client addresses, only pods
(cloudflared) may set `X-Forwarded-For`, plain HTTP redirects to HTTPS, and
access logs feed CrowdSec. Without it, k3s's stock Traefik sits behind
ServiceLB, which shows every LAN client as one internal address.

On the LAN, AdGuard answers the app hostnames with `global.lanIP`: a job
after every install/upgrade adds each `adguard.localHostnames` entry to
AdGuard's DNS rewrites. Its log stays until the next upgrade:
`kubectl -n smarty-home logs job/adguard-sync-rewrites`. The names have no
public DNS records, so they resolve only on the LAN until the Cloudflare
Tunnel serves them remotely.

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

## Sessions and revoking access

An SSO login lasts up to 7 days. Keycloak ends it after 7 days without use or
7 days after logging in, whichever comes first. The next visit then asks for
the password and TOTP again.

To sign out earlier, open oauth2-proxy's sign-out with Keycloak's logout URL,
URL-encoded, as `rd` (`<realm>` = `global.sso.realm`):

    https://auth.<domain>/oauth2/sign_out?rd=https%3A%2F%2Fauth.<domain>%2Frealms%2F<realm>%2Fprotocol%2Fopenid-connect%2Flogout

oauth2-proxy clears its cookie, then Keycloak ends its own session after
asking you to confirm. That ends the SSO login for every app; Frigate's
logout button (with `frigate.route.ssoLogin`) uses the same URL.
`/oauth2/sign_out` without `rd` leaves the Keycloak session, so the next
visit signs you straight back in.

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
After every upgrade, the `sso-sync-sessions` Job writes them into the
existing realm. In the admin console they are Realm settings > Sessions >
SSO Session Idle and SSO Session Max; edits made there are reset at the next
upgrade. The Job doesn't run on install. So after reinstalling over existing
Keycloak data (Secrets and config volume kept), run the `helm upgrade`
command once more to apply the timeouts. The Job's log says what it did and
stays until the next upgrade:

    kubectl -n smarty-home logs job/sso-sync-sessions

The Job logs in as the bootstrap admin (`sso.keycloak.adminUser`, password in
Secret `sso-credentials`, key `keycloak-admin-password`). If you replaced
that admin, took away its admin rights or changed its password, the Job only
logs a WARNING and changes nothing. Then either set the two timeouts in the
admin console, or point `sso.keycloak.adminUser` and that Secret key at a
master-realm admin.

The Job's time limit includes the wait for its image. If an upgrade pulls a
new Keycloak image after other large ones (a new Frigate, say), Helm may
report the `sso-sync-sessions` hook as failed though everything else was
applied; run the same `helm upgrade` again.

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
of the SSO instead (see Sessions and revoking access).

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
Frigate's logout button signs you out of the SSO for every app (oauth2-proxy,
then Keycloak's "Do you want to log out?").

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
| `global.podCIDR` | `10.42.0.0/16` | Pod network (k3s default), trusted for `X-Forwarded-*` headers |
| `global.enableTraefikRoutes` | `true` | Create the Traefik IngressRoutes |
| `global.traefik` | `traefik.io/v1alpha1`, `websecure`, TLS on | IngressRoute API version, entrypoints and TLS. With Traefik 2, every SSO request after `refreshInterval` checks with Keycloak (see Sessions and revoking access) |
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
| `homeassist.trustProxy` | `true` | Trust Traefik's `X-Forwarded-For` from `global.podCIDR` in Home Assistant's HTTP settings (set when the pod starts, unless already set in the UI) |
| `frigate.route.ssoLogin` | `true` | Sign SSO users in to Frigate through its proxy auth, with roles from `frigate.proxyAuth` (see Signing in to Frigate); `false` shows Frigate's own login behind SSO |
| `mosquitto.auth.users`, `mosquitto.auth.acl` | `homeassistant`, `frigate`, `netalertx`, `ratgdo` and their rules | MQTT users (one generated password each) and the topics each may use (see MQTT) |
| `sso.session.idleTimeout`, `sso.session.maxLifespan` | `168h`, `168h` | An SSO login ends after this long without use, or this long after logging in (see Sessions and revoking access) |
| `sso.session.refreshInterval` | `4m` | How often oauth2-proxy re-checks a login with Keycloak, i.e. how soon removing access takes effect; keep it under 5m |
| `adguard.route.ssoLogin` | `true` | Sign SSO users in to AdGuard as its admin (Traefik adds the admin login after the SSO check); `false` shows AdGuard's own login behind SSO. `adguard.credentials.adminUser` must not contain `:` |
| `netalertx.scanSubnets` | `YOUR_LAN_CIDR --interface=YOUR_NODE_INTERFACE` | Subnet and node interface NetAlertX scans |
| `netalertx.route.ssoLogin` | `true` | After the SSO check, Traefik signs the user in to NetAlertX with its API token (every SSO user is its admin); the node's port keeps the UI password |
| `crowdsecSyslog.sourceRanges` | `[]` (any sender) | Who may send syslog to CrowdSec on UDP 514 |
