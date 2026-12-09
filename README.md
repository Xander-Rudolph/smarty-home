# smarty-home
This helm chart is to manage a smart home


## Pre-requisites
- A single-node k3s cluster (the chart uses k3s's ServiceLB and Traefik).
  `tools/k3s-node-setup.sh` installs and prepares one.
- kubectl and helm pointed at it (`KUBECONFIG`).
- Optional: an NFS share for app config and media.

## How to use this repo
Everything is in [charts/smarty-home/readme.md](charts/smarty-home/readme.md):
what gets deployed, the install steps and the settings. In short, put your
own values (domain, LAN, storage, cameras) in `charts/smarty-home/values.local.yaml`,
which git ignores, instead of editing the committed `values.yaml`, then:

```
cd charts/smarty-home
helm dependency update
helm upgrade -i smartyhome . -n smarty-home --create-namespace -f values.local.yaml
```

## Releases and CI
Pull requests that change a chart are linted and installed into a throwaway
kind cluster with chart-testing (`.github/workflows/lint-test.yaml`; the
install uses `charts/smarty-home/ci/*-values.yaml`). The lint also requires a
higher `version` in the chart's `Chart.yaml` than on `main`, except on
Dependabot's pull requests, which can't raise it. A pull request that changes
the workflows tests every chart.

Each new chart version merged to `main` is published to GitHub's container
registry (`.github/workflows/release.yaml`), under this repository's owner
in lowercase. A change merged without a new version, such as a Dependabot
update, is released with the next version; the release run shows a warning
until then.

```
helm upgrade -i smartyhome oci://ghcr.io/<owner>/charts/smarty-home --version <version> \
  -n smarty-home --create-namespace -f values.local.yaml
```

## microk8s notes (older setup, untested with this chart)
When running in a microk8s cluster, use the following to enable the ingress traffic to the machine:
```
microk8s enable dashboard
HOST_IP=$(hostname  -I | cut -f1 -d' ')
microk8s enable dns metallb:$HOST_IP-$HOST_IP
```

```
multipass exec microk8s-vm -- sudo /snap/bin/microk8s kubectl port-forward -n kube-system service/kubernetes-dashboard 10443:443 --address 0.0.0.0
```

On multipass VM to route traffic:
```
sudo iptables -t nat -A PREROUTING -p tcp --dport 80 -j DNAT --to-destination <yourhostip>:80
```

## License

GNU General Public License version 3 or later (SPDX: `GPL-3.0-or-later`;
see [LICENSE](LICENSE)). The chart carries a copy of it,
`charts/smarty-home/LICENSE`.
Some bundled files keep their own license:

- the Manrope font in the Keycloak theme: SIL Open Font License 1.1
  (`charts/smarty-home/charts/sso/files/theme/login/resources/fonts/OFL.txt`);
- the CrowdSec bouncer plugin for Traefik: Apache License 2.0, with one
  vendored GPL-3.0 module
  (`charts/smarty-home/files/crowdsec-bouncer-plugin/licenses/`);
- the sidebar and account icons in Homepage, drawn after Lucide icons:
  ISC License, parts from Feather under the MIT License
  (`charts/smarty-home/charts/homepage/files/licenses/lucide-LICENSE.txt`).

Version 0.2.0 and earlier stay under the Apache License 2.0, the license
they were published under.
