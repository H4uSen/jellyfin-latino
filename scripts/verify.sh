#!/usr/bin/env bash
# Asserts that the stack is wired the way wire-up.sh leaves it. Exits non-zero on any failure.
source "$(dirname "$0")/lib.sh"
set +e

failures=0
check() { # check "<description>" <command...>
  local desc=$1; shift
  if "$@" >/dev/null 2>&1; then printf '  \033[32mPASS\033[0m %s\n' "$desc"
  else printf '  \033[31mFAIL\033[0m %s\n' "$desc"; failures=$((failures + 1)); fi
}
skip() { printf '  \033[33mSKIP\033[0m %s\n' "$*"; }
# check runs commands via bash -c, so the API helpers must be visible to child shells.
export -f arr qbit fail
export QBIT_COOKIES RADARR_API_KEY SONARR_API_KEY PROWLARR_API_KEY

# --- qBittorrent ---
log qBittorrent
check "login with QBIT_USER/QBIT_PASS" qbit_login "$QBIT_USER" "$QBIT_PASS"
check "category radarr → /data/torrents/movies" \
  bash -c 'qbit /torrents/categories | jq -e ".radarr.savePath == \"/data/torrents/movies\""'
check "category sonarr → /data/torrents/tv" \
  bash -c 'qbit /torrents/categories | jq -e ".sonarr.savePath == \"/data/torrents/tv\""'
check "default save path /data/torrents" \
  bash -c 'qbit /app/preferences | jq -e ".save_path | rtrimstr(\"/\") == \"/data/torrents\""'
check "extra trackers from ngosang/trackerslist" \
  bash -c 'qbit /app/preferences | jq -e ".add_trackers_from_url_enabled and (.add_trackers_url | contains(\"ngosang/trackerslist\"))"'
check "queue: 5 active downloads, slow torrents don't count" \
  bash -c 'qbit /app/preferences | jq -e ".max_active_downloads == 5 and .dont_count_slow_torrents"'

# --- Radarr / Sonarr ---
for app in radarr sonarr; do
  log "$app"
  [[ $app == radarr ]] && root=/data/media/movies || root=/data/media/tv
  check "download client qBittorrent" \
    bash -c "arr $app GET /downloadclient | jq -e 'any(.[]; .name==\"qBittorrent\" and .implementation==\"QBittorrent\")'"
  check "root folder $root" \
    bash -c "arr $app GET /rootfolder | jq -e 'any(.[]; .path==\"$root\")'"
  if [[ $app == radarr ]]; then
    check "renaming + naming formats" bash -c "arr radarr GET /config/naming | jq -e '
      .renameMovies and .standardMovieFormat==\"{Movie Title} ({Release Year})\"
      and .movieFolderFormat==\"{Movie Title} ({Release Year})\"'"
  else
    check "renaming + naming formats" bash -c "arr sonarr GET /config/naming | jq -e '
      .renameEpisodes and .standardEpisodeFormat==\"{Series Title} - S{season:00}E{episode:00} - {Episode Title}\"
      and .seriesFolderFormat==\"{Series Title}\" and .seasonFolderFormat==\"Season {season:00}\"'"
  fi
  for cf in "ES Latino" "ES Castellano" "ES Any" "ES Tag" "Dual/Multi"; do
    check "custom format $cf" bash -c "arr $app GET /customformat | jq -e 'any(.[]; .name==\"$cf\")'"
  done
  check "profile Español scores 250/100/75/75/25, cutoff 250, min 0, upgrades on" \
    bash -c "arr $app GET /qualityprofile | jq -e '
      .[] | select(.name==\"Español\")
      | (.formatItems | map({(.name): .score}) | add) as \$s
      | \$s[\"ES Latino\"]==250 and \$s[\"ES Castellano\"]==100 and \$s[\"ES Any\"]==75 and \$s[\"ES Tag\"]==75
        and \$s[\"Dual/Multi\"]==25 and .cutoffFormatScore==250 and .minFormatScore==0 and .upgradeAllowed'"
  check "propers/repacks don't outrank the Spanish score" \
    bash -c "arr $app GET /config/mediamanagement | jq -e '.downloadPropersAndRepacks == \"doNotPrefer\"'"
  check "profile Español ranks all 1080p (REMUX included) as one group, the cutoff" bash -c "arr $app GET /qualityprofile | jq -e '
    .[] | select(.name==\"Español\") | . as \$p | .items[] | select(.name==\"1080p\")
    | .allowed and .id == \$p.cutoff
      and ([.items[] | select(.allowed) | .quality.name | sub(\"Bluray-1080p Remux\"; \"Remux-1080p\")] | sort
           == [\"Bluray-1080p\", \"HDTV-1080p\", \"Remux-1080p\", \"WEBDL-1080p\", \"WEBRip-1080p\"])'"
  [[ $app == radarr ]] && check "1080p has no maximum file size" bash -c "arr radarr GET /qualitydefinition | jq -e '
    [.[] | select(.quality.name|test(\"^(HDTV|WEBDL|WEBRip|Bluray)-1080p$\")) | .maxSize] | all(. == null)'"
  if [[ -n ${JELLYFIN_API_KEY:-} ]]; then
    check "Jellyfin library-refresh connection" \
      bash -c "arr $app GET /notification | jq -e 'any(.[]; .implementation==\"MediaBrowser\" and .name==\"Jellyfin\")'"
  else
    skip "Jellyfin connection (JELLYFIN_API_KEY empty in .env)"
  fi
done

# --- Prowlarr ---
log prowlarr
for app in Radarr Sonarr; do
  check "application $app (fullSync)" \
    bash -c "arr prowlarr GET /applications | jq -e 'any(.[]; .implementation==\"$app\" and .syncLevel==\"fullSync\")'"
done
check "FlareSolverr proxy configured" \
  bash -c "arr prowlarr GET /indexerproxy | jq -e 'any(.[]; .implementation==\"FlareSolverr\")'"
for app in radarr sonarr; do
  check "$app has indexers synced from Prowlarr" \
    bash -c "arr $app GET /indexer | jq -e '[.[] | select(.name | endswith(\"(Prowlarr)\"))] | length >= 3'"
done

# --- VPN ---
log vpn
check "qBittorrent goes out through Cloudflare WARP" \
  bash -c 'docker exec qbittorrent curl -s -m 15 https://cloudflare.com/cdn-cgi/trace | grep -qx warp=on'
check "qBittorrent's public IP differs from the host's" bash -c '
  vpn=$(docker exec qbittorrent curl -s -m 15 https://ifconfig.me) && host=$(curl -s -m 15 https://ifconfig.me) &&
  [[ -n $vpn && -n $host && $vpn != "$host" ]]'

# --- Jackett ---
log jackett
for id in dontorrent mejortorrent divxtotal; do
  check "$id in Prowlarr (via Jackett)" \
    bash -c "arr prowlarr GET /indexer | jq -e 'any(.[]; .name==\"$id (Jackett)\" and .enable)'"
done

# --- Audio check ---
log audio-check
check "audio-check service running" bash -c '[[ $(docker inspect -f {{.State.Running}} audio-check) == true ]]'

# --- Bazarr ---
log bazarr
export -f bazarr bazarr_key; export ROOT
check "Radarr + Sonarr enabled and pointed at the containers" bash -c "bazarr GET /system/settings | jq -e '
  .general.use_radarr and .general.use_sonarr
  and .radarr.ip==\"radarr\" and .radarr.apikey==\"$RADARR_API_KEY\"
  and .sonarr.ip==\"sonarr\" and .sonarr.apikey==\"$SONARR_API_KEY\"'"
check "languages es + en enabled" bash -c "bazarr GET /system/languages | jq -e '
  [.[] | select(.enabled) | .code2] | (index(\"es\") != null) and (index(\"en\") != null)'"
check "profile 'Español + English' is the default for movies and series" bash -c "
  id=\$(bazarr GET /system/languages/profiles | jq -e '.[] | select(.name==\"Español + English\") | .profileId') &&
  bazarr GET /system/settings | jq -e --arg id \"\$id\" '
    .general.movie_default_enabled and .general.serie_default_enabled
    and (.general.movie_default_profile|tostring)==\$id and (.general.serie_default_profile|tostring)==\$id'"

echo
if (( failures )); then echo "$failures check(s) failed"; exit 1; fi
echo "All checks passed"
