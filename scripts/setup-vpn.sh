#!/usr/bin/env bash
# Writes config/gluetun/wireguard/wg0.conf for a free Cloudflare WARP account, generated with wgcf
# (https://github.com/ViRb3/wgcf) in a throwaway container. Safe to rerun: the account in
# config/gluetun/wgcf-account.toml is reused, so the keys stay the same.
#
# To use a paid VPN instead (port forwarding, no-logs policy), replace wg0.conf with the WireGuard
# file your provider gives you, or switch compose.yaml to one of gluetun's built-in providers.
source "$(dirname "$0")/lib.sh"

WGCF_VERSION=2.3.0
dir="$ROOT/config/gluetun"
mkdir -p "$dir/wireguard"

log "Cloudflare WARP profile (wgcf $WGCF_VERSION)"
docker run --rm --user "$PUID:$PGID" -e HOME=/tmp -v "$dir:/work" -w /work alpine:3 sh -euc "
  case \$(uname -m) in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; *) echo unsupported arch; exit 1 ;; esac
  wget -qO /tmp/wgcf https://github.com/ViRb3/wgcf/releases/download/v$WGCF_VERSION/wgcf_${WGCF_VERSION}_linux_\$arch
  chmod +x /tmp/wgcf
  [ -f wgcf-account.toml ] || /tmp/wgcf register --accept-tos
  /tmp/wgcf generate --profile /tmp/wgcf-profile.conf >/dev/null
  cp /tmp/wgcf-profile.conf wgcf-profile.conf
"

# gluetun needs an IP endpoint (no hostnames) and Docker's default network has no IPv6,
# so keep only the IPv4 address and route, and pin WARP's anycast endpoint.
awk '
  /^Address/    { split($0, a, "="); n = split(a[2], addrs, ","); for (i = 1; i <= n; i++) if (addrs[i] !~ /:/) { gsub(/ /, "", addrs[i]); print "Address = " addrs[i] }; next }
  /^AllowedIPs/ { print "AllowedIPs = 0.0.0.0/0"; next }
  /^Endpoint/   { print "Endpoint = 162.159.192.1:2408"; next }
  /^(DNS|MTU)/  { next }
  { print }
' "$dir/wgcf-profile.conf" >"$dir/wireguard/wg0.conf"
chmod 600 "$dir/wireguard/wg0.conf" "$dir/wgcf-account.toml"
note "wrote config/gluetun/wireguard/wg0.conf"
note "start it with: docker compose up -d gluetun qbittorrent"
