#!/usr/bin/env bash
set -euo pipefail

# 07-dns.sh - point this host's DNS at the Pi-hole pair (fleet DNS architecture).
#
# Fleet architecture (Dec 2026): every client host resolves through the
# Pi-hole pair GRAHAMICRON (192.168.0.202, HA primary) / BOYLINOCK
# (192.168.0.204, HA secondary). The router stays on Auto/Vodafone and is
# deliberately NOT relied on for DNS.
#
# This step is ALWAYS the LAST bootstrap step on purpose: everything
# before it (apt, git, pip, docker pulls) needs working DNS, so DNS is
# the last thing flipped - never the first.
#
# ALEXIMOUSPRIME specifics:
#   * NetworkManager owns networking (no systemd-resolved, and no netplan
#     binary/generator on this host). `nmcli con mod` is both the runtime
#     AND the persistent change - NM keyfiles under
#     /etc/NetworkManager/system-connections survive reboots. The
#     /etc/netplan/90-NM-<uuid>.yaml files are inert exports (nothing
#     re-imports them); this script only warns if they still mention
#     stale DNS.
#   * TWO active links today: eth0 (static) and wlan0 (DHCP, the
#     "netplan-wlan0-VODAFONE-E254" profile). NM merges DNS from every
#     active link into /etc/resolv.conf, and the router's DHCP currently
#     hands out 192.168.0.201 (the retiring BOYLEWAVE Pi-hole) plus
#     Vodafone resolvers plus the "station" search domain on wlan0.
#     Fixing eth0 alone would NOT get .201 off this host, so wlan0 gets
#     ignore-auto-dns=yes and the pair pinned as its static DNS too
#     (DNS then survives an eth0 loss). Trade-off: if wlan0 ever became
#     the ONLY link before eth0 came back, DHCP-provided DNS (search
#     domain etc.) would no longer be picked up - acceptable, eth0 is
#     the primary wired link.
#   * tailscaled is not installed here; the tailscale block below is a
#     no-op guard so a future tailscale install cannot silently re-take
#     /etc/resolv.conf (direct mode overwrites it - see
#     GRAHAMVATRON/scripts/07-dns.sh for the full story).

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

FLEET_DNS="192.168.0.202,192.168.0.204"

# --- 1. tailscale guard: never let it own /etc/resolv.conf ------------------
if command -v tailscale >/dev/null 2>&1 &&
   systemctl is-active --quiet tailscaled 2>/dev/null; then
  ts_on=0
  if prefs="$(tailscale debug prefs 2>/dev/null)"; then
    # "CorpDNS" is the prefs-JSON field behind --accept-dns.
    if grep -qE '"CorpDNS":[[:space:]]*true' <<<"${prefs}"; then
      ts_on=1
    fi
  fi
  if (( ! ts_on )) && head -3 /etc/resolv.conf 2>/dev/null | grep -qi "tailscale"; then
    ts_on=1
  fi
  if (( ts_on )); then
    tailscale set --accept-dns=false
    echo "tailscale: --accept-dns=false (it would otherwise overwrite /etc/resolv.conf;"
    echo "         tailnet MagicDNS names no longer resolve from this host; IPs still work)"
  else
    echo "tailscale: accept-dns already off - /etc/resolv.conf is ours to manage"
  fi
fi

if ! command -v nmcli >/dev/null 2>&1; then
  echo "ERROR: nmcli not found - cannot manage DNS on this host." >&2
  exit 1
fi

# nmcli -g joins list values with ';' (and appends a trailing one) -
# normalise to the comma form used by FLEET_DNS before comparing.
norm_dns() { tr ';' ',' | sed 's/,$//'; }

# --- 2. eth0 (wired, default route): pin to the pair ------------------------
DEV="$(ip route show default 2>/dev/null | awk '{print $5; exit}')"
if [[ -z "${DEV}" ]]; then
  echo "ERROR: no default route - cannot determine the wired interface." >&2
  exit 1
fi
CONN="$(nmcli -t -f NAME,DEVICE con show --active 2>/dev/null |
         awk -F: -v d="${DEV}" '$2 == d {print $1; exit}')"
if [[ -z "${CONN}" ]]; then
  echo "ERROR: no active NM connection on ${DEV}." >&2
  exit 1
fi

CURRENT="$(nmcli -g ipv4.dns con show "${CONN}" 2>/dev/null | norm_dns)"
if [[ "${CURRENT}" == "${FLEET_DNS}" ]]; then
  echo "NM connection '${CONN}' (${DEV}): ipv4.dns already ${FLEET_DNS}."
else
  nmcli con mod "${CONN}" ipv4.dns "${FLEET_DNS}"
  echo "NM connection '${CONN}' (${DEV}): ipv4.dns '${CURRENT:-<unset>}' -> '${FLEET_DNS}'"
  # reapply pushes the DNS change without re-establishing the link -
  # never `con up` here: it can drop the interface mid-bootstrap.
  nmcli dev reapply "${DEV}" 2>/dev/null || true
fi

# --- 3. wlan0: stop router DHCP re-injecting .201 ---------------------------
WLAN_DEV="$(nmcli -t -f DEVICE,TYPE device status 2>/dev/null |
            awk -F: '$2 == "wifi" {print $1; exit}')"
if [[ -n "${WLAN_DEV}" ]]; then
  WLAN_CONN="$(nmcli -t -f NAME,DEVICE con show --active 2>/dev/null |
               awk -F: -v d="${WLAN_DEV}" '$2 == d {print $1; exit}')"
  if [[ -z "${WLAN_CONN}" ]]; then
    echo "note: wifi device ${WLAN_DEV} has no active connection - skipping wlan0 DNS."
  else
    W_DNS="$(nmcli -g ipv4.dns con show "${WLAN_CONN}" 2>/dev/null | norm_dns)"
    W_IGN="$(nmcli -g ipv4.ignore-auto-dns con show "${WLAN_CONN}" 2>/dev/null | tr -d ';')"
    if [[ "${W_DNS}" == "${FLEET_DNS}" && "${W_IGN}" == "yes" ]]; then
      echo "wlan0 connection '${WLAN_CONN}': already pinned (pair DNS + ignore-auto-dns=yes)."
    else
      nmcli con mod "${WLAN_CONN}" ipv4.ignore-auto-dns yes ipv4.dns "${FLEET_DNS}"
      nmcli dev reapply "${WLAN_DEV}" 2>/dev/null || true
      echo "wlan0 connection '${WLAN_CONN}': ignore-auto-dns=yes, ipv4.dns -> '${FLEET_DNS}'"
      echo "         (router DHCP was re-injecting 192.168.0.201 + Vodafone resolvers + 'station' search)"
    fi
  fi
else
  echo "note: no wifi device - nothing to do for wlan0."
fi

# --- 4. Verify resolv.conf really ended up on the pair ----------------------
ok=0
for _ in 1 2 3 4 5; do
  if grep -q "192.168.0.202" /etc/resolv.conf 2>/dev/null &&
     grep -q "192.168.0.204" /etc/resolv.conf 2>/dev/null; then
    ok=1
    break
  fi
  sleep 1
done
if (( ! ok )); then
  echo "ERROR: /etc/resolv.conf does not list both Pi-hole pair servers." >&2
  echo "--- /etc/resolv.conf:" >&2
  cat /etc/resolv.conf >&2 2>/dev/null || true
  echo "--- nmcli dev show ${DEV} (DNS):" >&2
  nmcli dev show "${DEV}" 2>/dev/null | grep -iE "^IP4\.(DNS|DOMAIN)" >&2 || true
  echo "--- recent NetworkManager journal:" >&2
  journalctl -u NetworkManager -n 15 --no-pager 2>/dev/null | tail -n 15 >&2 || true
  exit 1
fi
echo "DNS verified: $(grep -h '^nameserver' /etc/resolv.conf | tr '\n' ' ')"

# .201 lingering is a fallback-order nuisance, not a resolution failure -
# warn rather than fail (NM usually drops it once DHCP DNS is ignored).
if grep -q "192.168.0.201" /etc/resolv.conf 2>/dev/null; then
  echo "WARNING: /etc/resolv.conf still lists 192.168.0.201 (retiring BOYLEWAVE)." >&2
  echo "         Re-run this script or reboot to let NM drop it; the pair is in place regardless." >&2
fi

# --- 5. Informational: inert netplan exports ---------------------------------
stale_netplan="$(grep -lE 'nameservers|ipv4\.dns' /etc/netplan/*.y*ml 2>/dev/null || true)"
if [[ -n "${stale_netplan}" ]]; then
  echo "note: inert /etc/netplan yaml still references DNS (no netplan on this host - NM is authoritative):"
  while IFS= read -r f; do echo "  ${f}"; done <<<"${stale_netplan}"
fi