# CrowdSec bouncer plugin for Traefik

The Traefik plugin that `k3s.crowdsecBouncer` loads: release v1.8.3 of
[crowdsec-bouncer-traefik-plugin](https://github.com/maxlerebourg/crowdsec-bouncer-traefik-plugin)
(commit 10c5bc8b9e3592451af35ac17d716b29d447d91c), copied unchanged from the
tag's source archive. Only the files Traefik loads are here (`src/`), with
the licenses (`licenses/`). The chart puts `src/` into a ConfigMap that
Traefik mounts as a local plugin, so Traefik never downloads the plugin and
starts the same without internet access.

Licenses: the plugin is under the Apache License 2.0 (`licenses/LICENSE`).
The two modules it vendors keep their own licenses, under
`licenses/vendor/`: `github.com/maxlerebourg/simpleredis` (Apache License
2.0) and `github.com/leprosus/golang-ttl-map` (GNU GPL version 3). The
repository itself is under the GNU GPL version 3 or later (LICENSE at its
root).

Checked with Traefik 3.7.19 (k3s's bundled Traefik, chart 42.4.1). A k3s
upgrade brings its own Traefik while this plugin stays the same: after
one, check that Traefik still loads it (the chart's readme, Blocking banned
IPs), since every HTTPS route answers 404 when it doesn't.

To move to another release, run
`bash tools/update-crowdsec-bouncer-plugin.sh <tag>` from the repository
root (it also updates the release and commit above), review the diff,
check that every license under `licenses/` still allows distributing the
chart under the GNU GPL version 3 or later (Apache-2.0, MIT, BSD, ISC,
MPL-2.0 and GPL-3.0 do; a new module under another license needs a look),
check the plugin loads in the Traefik you run and note that version here,
and upgrade (Traefik restarts with the new plugin).
