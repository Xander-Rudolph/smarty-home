#!/usr/bin/env bash
# LAN watchdog for the node's uplink: diagnoses outages and repairs them from
# this machine, so the switch doesn't need a power-cycle.
#
# It pings the default gateway. When the gateway stops answering while the
# link stays up (seen with some igc NICs: unicast to the PC
# stopped while multicast kept arriving, and only power-cycling the switch
# helped), it:
#   1. records, read-only: the NIC's state (flags, multicast list, counters,
#      dmesg); over 3 s, what the NIC hardware accepted versus what the
#      driver delivered on each receive queue; and, on igc NICs, the receive
#      filter registers (promiscuous bits and the entry for this PC's own MAC)
#      compared with their values at start;
#   2. tests the NIC's address filter: promiscuous mode on, ping; then off,
#      ping again (and, if tcpdump is installed, captures the frames addressed
#      to this PC, or sent from it, that arrive meanwhile);
#   3. renegotiates the link (ethtool -r): like replugging the cable, on this
#      port only;
#   4. takes the interface down and up (driver reset).
# It stops at the first step that brings the gateway back, and logs it:
#   - step 1 shows the hardware accepting unicast while the queue counters
#     stay flat: the driver stopped delivering (a stalled receive queue);
#   - step 1 shows the own-MAC entry changed or no longer valid: the NIC's
#     filter was overwritten;
#   - step 2 fixes it (ping works with promiscuous mode on, or frames for
#     this PC appear in the capture): frames reach the NIC but its filter
#     dropped them, a NIC/driver problem;
#   - nothing for this PC arrives even in promiscuous mode, and the hardware
#     accepted no unicast in step 1: the switch is sending this PC's traffic
#     elsewhere; frames from this PC's own MAC coming back in point to a loop.
#
# Usage: lan-watchdog [<lan-interface> [gateway]]; the interface defaults to
# the one with the IPv4 default route, the gateway to that route's gateway.
# Install and run until the next reboot (logs: /var/log/lan-watchdog/), from
# the repository root:
#   sudo pacman -S --needed tcpdump        # optional, for the capture
#   sudo install -m 0755 tools/lan-watchdog.sh /usr/local/sbin/lan-watchdog
#   sudo systemd-run --unit=lan-watchdog -p Restart=always /usr/local/sbin/lan-watchdog enp3s0
#   journalctl -u lan-watchdog -f
#   sudo systemctl stop lan-watchdog
set -u

# Interface and gateway from the same IPv4 default route, skipping routes
# without a gateway (VPN/PPP: "default dev wg0 scope link").
default_route() { # default_route [interface] -> "<interface> <gateway>"
  ip -4 route show default ${1:+dev "$1"} | awk -v d0="${1:-}" '{
    d = d0; g = ""
    for (i = 1; i < NF; i++) { if ($i == "dev") d = $(i + 1); if ($i == "via") g = $(i + 1) }
    if (d != "" && g != "") { print d, g; exit } }'
}
R_IF=""; R_GW=""
read -r R_IF R_GW < <(default_route "${1:-}") || true
IFACE=${1:-$R_IF}
[ -n "$IFACE" ] || { echo "no IPv4 default route with a gateway; usage: lan-watchdog <lan-interface> [gateway]" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }
[ -d "/sys/class/net/$IFACE" ] || { echo "no interface $IFACE" >&2; exit 1; }
GW=${2:-$R_GW}
[[ $GW =~ ^[0-9]+(\.[0-9]+){3}$ ]] || { echo "no IPv4 gateway on $IFACE; pass it as the second argument" >&2; exit 1; }
MAC=$(cat "/sys/class/net/$IFACE/address")
DRIVER=$(basename "$(readlink "/sys/class/net/$IFACE/device/driver" 2>/dev/null)" 2>/dev/null)
DIR=/var/log/lan-watchdog
install -d -m 0700 "$DIR"
LOG=$DIR/lan-watchdog.log
HAVE_TCPDUMP=$(command -v tcpdump >/dev/null && echo yes || echo no)

log() { echo "$(date '+%F %T') $*" | tee -a "$LOG"; }
reachable() { ping -c1 -W1 -I "$IFACE" "$GW" >/dev/null 2>&1; }
reachable_within() { local i; for i in $(seq "$1"); do reachable && return 0; sleep 1; done; return 1; }
carrier() { cat "/sys/class/net/$IFACE/carrier" 2>/dev/null || echo 0; }
promisc_off() { ip link set "$IFACE" promisc off 2>/dev/null; }

snapshot() {
  {
    date
    ip -d link show "$IFACE"
    ip -s link show "$IFACE"
    echo "== multicast groups"; ip maddr show dev "$IFACE"
    echo "== neighbours"; ip neigh show dev "$IFACE"
    echo "== link settings"; ethtool "$IFACE"; ethtool -a "$IFACE"; ethtool --show-eee "$IFACE"
    echo "== NIC counters"; ethtool -S "$IFACE"
    echo "== registers"; ethtool -d "$IFACE"
    echo "== kernel log"; dmesg | tail -40
  } > "$1" 2>&1
}

# Hardware counters (rx_packets/multicast/broadcast: what the NIC accepted)
# and per-queue driver counters (what the driver delivered).
counters() { ethtool -S "$IFACE" 2>/dev/null | awk '/^ +(rx_packets|rx_multicast|rx_broadcast|rx_queue_[0-9]+_packets):/{gsub(":","",$1); printf "%s=%s ", $1, $2}'; }
rates() { # rates <before> <after> <seconds>
  local k b a out=""
  for kv in $2; do
    k=${kv%%=*}; a=${kv#*=}
    b=$(tr ' ' '\n' <<<"$1" | awk -F= -v k="$k" '$1==k{print $2}')
    [ -n "$b" ] && out+="${k#rx_}=$(( (a - b) / $3 ))/s "
  done
  echo "$out"
}

# Receive filter, decoded from the raw register dump. igc layout
# (igc_ethtool_get_regs): RCTL is dword 24 (UPE bit 3, MPE bit 4, BAM bit 15);
# the clean copies of RAL0/RAH0, the entry for the NIC's own MAC, are dwords
# 172 and 188 (RAH bit 31 = address valid).
rx_filter() {
  [ "$DRIVER" = igc ] || { echo "unavailable (driver ${DRIVER:-unknown}, not igc)"; return; }
  local w
  w=($(ethtool -d "$IFACE" raw on 2>/dev/null | od -An -v -tu4 -w4 | awk 'NR==25||NR==173||NR==189{print $1}'))
  [ "${#w[@]}" -eq 3 ] || { echo "unavailable (no register dump)"; return; }
  local rctl=${w[0]} ral=${w[1]} rah=${w[2]}
  printf 'unicast-promisc=%d multicast-promisc=%d broadcast=%d own-MAC-entry=%02x:%02x:%02x:%02x:%02x:%02x valid=%d' \
    $(( rctl >> 3 & 1 )) $(( rctl >> 4 & 1 )) $(( rctl >> 15 & 1 )) \
    $(( ral & 255 )) $(( ral >> 8 & 255 )) $(( ral >> 16 & 255 )) $(( ral >> 24 & 255 )) \
    $(( rah & 255 )) $(( rah >> 8 & 255 )) $(( rah >> 31 & 1 ))
}

trap 'promisc_off; exit 0' INT TERM
BASE_FILTER=$(rx_filter)
log "watching gateway $GW on $IFACE ($MAC, driver ${DRIVER:-unknown}); tcpdump: $HAVE_TCPDUMP"
log "receive filter at start: $BASE_FILTER"

fails=0
while :; do
  if reachable; then fails=0; sleep 2; continue; fi
  fails=$((fails + 1))
  if [ "$fails" -lt 3 ]; then sleep 1; continue; fi
  fails=0
  if [ "$(carrier)" != 1 ]; then
    log "link is down (no carrier): cable or switch power, nothing to test"
    sleep 5; continue
  fi

  id=$(date +%Y%m%d-%H%M%S); t0=$(date +%s)
  log "OUTAGE $id: $GW unreachable with the link up"
  snapshot "$DIR/$id-before.txt"

  # Step 1 (read-only): hardware-accepted vs driver-delivered, and the filter.
  c1=$(counters); sleep 3; c2=$(counters)
  log "step 1 (counters over 3s): $(rates "$c1" "$c2" 3)"
  log "  (packets/multicast/broadcast = accepted by the NIC hardware; queue_N = delivered by the driver; unicast accepted = packets - multicast - broadcast)"
  now_filter=$(rx_filter)
  if [ "$now_filter" = "$BASE_FILTER" ]; then
    log "step 1 (receive filter): same as at start: $now_filter"
  else
    log "step 1 (receive filter): CHANGED since start: $now_filter (at start: $BASE_FILTER; NIC MAC $MAC)"
  fi

  # Step 2: NIC address filter.
  cap=""
  if [ "$HAVE_TCPDUMP" = yes ]; then
    # -p: tcpdump itself leaves promiscuous mode alone; -Q in: inbound only,
    # so frames with this PC's source MAC came back from the network.
    timeout 9 tcpdump -i "$IFACE" -p -Q in -nn -e -s 128 -w "$DIR/$id-inbound.pcap" \
      "ether dst $MAC or ether src $MAC" >/dev/null 2>&1 &
    cap=$!
    sleep 1
  fi
  ip link set "$IFACE" promisc on
  if reachable_within 4; then with_promisc=ok; else with_promisc=FAIL; fi
  promisc_off
  if reachable_within 3; then after_promisc=ok; else after_promisc=FAIL; fi
  frames=""
  if [ -n "$cap" ]; then
    wait "$cap" 2>/dev/null
    to_us=$(tcpdump -r "$DIR/$id-inbound.pcap" -nn "ether dst $MAC" 2>/dev/null | wc -l)
    own=$(tcpdump -r "$DIR/$id-inbound.pcap" -nn "ether src $MAC" 2>/dev/null | wc -l)
    frames=", inbound frames to this PC: $to_us, inbound frames from this PC's own MAC: $own"
  fi
  log "step 2 (NIC filter): ping with promiscuous on: $with_promisc, after turning it off: $after_promisc$frames"

  fixed=""
  if [ "$after_promisc" = ok ]; then
    fixed="step 2 (promiscuous mode on/off, reprogramming the NIC's filter)"
  else
    # Step 3: renegotiate the link on this port.
    ethtool -r "$IFACE" 2>/dev/null
    if reachable_within 20; then
      fixed="step 3 (link renegotiation)"
    else
      # Step 4: driver reset.
      ip link set "$IFACE" down; sleep 2; ip link set "$IFACE" up
      reachable_within 30 && fixed="step 4 (interface down/up)"
    fi
  fi

  snapshot "$DIR/$id-after.txt"
  if [ -n "$fixed" ]; then
    log "OUTAGE $id fixed by $fixed after $(( $(date +%s) - t0 ))s"
    sleep 10
  else
    log "OUTAGE $id NOT fixed from this PC after $(( $(date +%s) - t0 ))s: the switch needs a power-cycle. Retrying in 2 minutes"
    sleep 120
  fi
done
