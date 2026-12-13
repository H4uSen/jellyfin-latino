#!/usr/bin/env bash
# Checks that every service's web UI answers on its published port.
set -u
services=(jellyfin:8096 seerr:5055 radarr:7878 sonarr:8989 prowlarr:9696 qbittorrent:8080 bazarr:6767)
rc=0
for s in "${services[@]}"; do
  name=${s%%:*} port=${s##*:}
  code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' "http://localhost:$port/")
  case $code in
    200|301|302|307|401) printf '%-12s %-5s OK   (%s)\n' "$name" "$port" "$code" ;;
    *) printf '%-12s %-5s FAIL (%s)\n' "$name" "$port" "$code"; rc=1 ;;
  esac
done
exit $rc
