#!/usr/bin/env bash
# One-time root setup of a single-node k3s for the smarty-home chart.
#
#   sudo bash tools/k3s-node-setup.sh <lan-interface>      e.g. enp3s0
#
# - installs k3s (bundles Traefik, ServiceLB, local-path storage and kubectl),
#   pinned to the LAN interface so Docker or VPN interfaces don't confuse it;
# - opens ufw (if active) for the k3s pod/service networks and the apps the
#   LAN reaches directly (DNS, web, Home Assistant, Matter, router syslog),
#   and optionally Home Assistant's port for the router's VPN clients;
# - copies the kubeconfig to the invoking user's ~/.kube/config (an existing
#   one is kept; the k3s one goes to ~/.kube/k3s.yaml instead);
# - installs helm through pacman when it's missing on Arch-based systems.
#
# Safe to re-run. To pin a k3s release, set INSTALL_K3S_VERSION after sudo
# (sudo drops variables set before it):
#
#   sudo INSTALL_K3S_VERSION=v1.xx.y+k3s1 bash tools/k3s-node-setup.sh <lan-interface>
#
# With a VPN server on the router (chart readme: "Away from home (VPN)"), set
# VPN_SUBNETS to its client subnet(s), space- or comma-separated, so Home
# Assistant's phone app reaches :8123 over the VPN too (the web apps need no
# rule: Traefik's hostPorts bypass ufw):
#
#   sudo VPN_SUBNETS=10.8.0.0/24 bash tools/k3s-node-setup.sh <lan-interface>
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "run with sudo" >&2; exit 1; }
IFACE=${1:?usage: sudo bash $0 <lan-interface>, e.g. enp3s0}
USER_NAME=${SUDO_USER:?run with sudo from your own account, not from a root shell}
USER_HOME=$(getent passwd "$USER_NAME" | cut -d: -f6)
USER_GROUP=$(id -gn "$USER_NAME")

NODE_IP=$(ip -4 -o addr show dev "$IFACE" scope global | awk '{split($4, a, "/"); print a[1]; exit}')
LAN_CIDR=$(ip -4 -o route show dev "$IFACE" scope link | awk '$1 ~ /\// {print $1; exit}')
ROUTER_IP=$(ip -4 route show default dev "$IFACE" | awk '{print $3; exit}')
[ -n "$NODE_IP" ] && [ -n "$LAN_CIDR" ] || { echo "no IPv4 address/subnet on $IFACE" >&2; exit 1; }
echo "node $NODE_IP on $IFACE, LAN $LAN_CIDR, router ${ROUTER_IP:-not found}"
VPN_SUBNETS=${VPN_SUBNETS:-}
read -r -a VPN_CIDRS <<<"${VPN_SUBNETS//,/ }"
for vpn in "${VPN_CIDRS[@]}"; do
  [[ $vpn =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]] || { echo "VPN_SUBNETS: $vpn is not an IPv4 CIDR such as 10.8.0.0/24" >&2; exit 1; }
done
[ ${#VPN_CIDRS[@]} -eq 0 ] || echo "VPN clients: ${VPN_CIDRS[*]}"

# k3s
if systemctl is-enabled --quiet k3s 2>/dev/null; then
  echo "k3s already installed: $(k3s --version | head -1)"
else
  installer=$(mktemp)
  trap 'rm -f "$installer"' EXIT
  curl -sfL https://get.k3s.io -o "$installer"
  echo "installing k3s ${INSTALL_K3S_VERSION:-latest stable}"
  INSTALL_K3S_EXEC="server --node-ip $NODE_IP --flannel-iface $IFACE" sh "$installer"
fi

# Firewall. Web apps are reached through Traefik (80/443, hostPort traffic is
# DNATed to the pod and allowed by flannel). Of the host-network apps only
# Home Assistant's :8123 (phone app on the LAN) is opened; NetAlertX's and
# Matter's ports stay closed to the LAN and Traefik reaches them from the pod
# network. DNS, mDNS, Matter and router syslog are opened for their protocols.
# Matter devices announce themselves with mDNS over IPv6, so mDNS is also
# opened from link-local and ULA (Thread) sources when ufw filters IPv6. 5540
# is Matter's standard device port; the Matter.js controller talks from a
# random UDP port and devices' replies reach it as tracked connections.
if command -v ufw >/dev/null && ufw status | grep -q "^Status: active"; then
  ufw allow from 10.42.0.0/16 to any comment 'k3s pods'
  ufw allow from 10.43.0.0/16 to any comment 'k3s services'
  ufw allow from "$LAN_CIDR" to any port 53 comment 'AdGuard DNS'
  ufw allow from "$LAN_CIDR" to any port 80,443,8123 proto tcp comment 'smarty-home web'
  ufw allow from "$LAN_CIDR" to any port 5353,5540 proto udp comment 'mDNS, Matter'
  if grep -qE '^IPV6="?yes"?' /etc/default/ufw 2>/dev/null; then
    ufw allow from fe80::/10 to any port 5353,5540 proto udp comment 'mDNS, Matter (IPv6 link-local)'
    ufw allow from fd00::/8 to any port 5353,5540 proto udp comment 'mDNS, Matter (IPv6 ULA)'
  fi
  if [ -n "$ROUTER_IP" ]; then
    ufw allow from "$ROUTER_IP" to any port 514 proto udp comment 'router syslog'
  fi
  for vpn in "${VPN_CIDRS[@]}"; do
    ufw allow from "$vpn" to any port 8123 proto tcp comment 'HA app over VPN'
  done
else
  echo "ufw not active: no firewall rules added"
fi

# NetAlertX: answer ARP only on the interface that owns the address, so the
# node's Docker/k3s bridges don't blur its ARP scans.
printf 'net.ipv4.conf.all.arp_ignore=1\nnet.ipv4.conf.all.arp_announce=2\n' > /etc/sysctl.d/99-smarty-home-arp.conf
sysctl --quiet --load /etc/sysctl.d/99-smarty-home-arp.conf

# kubeconfig for the user who ran sudo
install -d -m 0700 -o "$USER_NAME" -g "$USER_GROUP" "$USER_HOME/.kube"
for _ in $(seq 30); do [ -s /etc/rancher/k3s/k3s.yaml ] && break; sleep 2; done
target="$USER_HOME/.kube/config"
if [ -e "$target" ] && ! cmp -s /etc/rancher/k3s/k3s.yaml "$target"; then
  target="$USER_HOME/.kube/k3s.yaml"
  echo "kept the existing ~/.kube/config (it differs from k3s's); the k3s one goes to $target"
fi
install -m 0600 -o "$USER_NAME" -g "$USER_GROUP" /etc/rancher/k3s/k3s.yaml "$target"
echo "kubeconfig: $target"

# helm
if ! command -v helm >/dev/null; then
  if command -v pacman >/dev/null; then
    pacman -S --needed --noconfirm helm || echo "pacman couldn't install helm; see https://helm.sh/docs/intro/install/"
  else
    echo "install helm 3: https://helm.sh/docs/intro/install/"
  fi
fi

# Wait for the node to register and become Ready.
for _ in $(seq 60); do
  k3s kubectl get nodes --no-headers 2>/dev/null | grep -q . && break
  sleep 2
done
k3s kubectl wait --for=condition=Ready node --all --timeout=180s
k3s kubectl get nodes -o wide
if [ "$target" = "$USER_HOME/.kube/config" ]; then
  echo "done: k3s is up. k3s's kubectl needs KUBECONFIG=$target (it defaults to the root-only"
  echo "/etc/rancher/k3s/k3s.yaml); helm reads ~/.kube/config as is. Next: chart readme, step 4."
else
  echo "done: k3s is up. Before kubectl or helm, run: export KUBECONFIG=$target"
  echo "(~/.kube/config points elsewhere; check kubectl config current-context). Next: chart readme, step 4."
fi
