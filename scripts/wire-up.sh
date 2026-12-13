#!/usr/bin/env bash
# Connects the apps to each other through their APIs. Safe to run repeatedly.
source "$(dirname "$0")/lib.sh"

# ---------------------------------------------------------------- qBittorrent
TRACKERS_URL=https://raw.githubusercontent.com/ngosang/trackerslist/master/trackers_best.txt

wire_qbittorrent() {
  log "qBittorrent"
  wait_http http://localhost:8080
  if ! qbit_login "$QBIT_USER" "$QBIT_PASS"; then
    local temp
    temp=$(docker logs qbittorrent 2>&1 | grep -oP 'temporary password is provided for this session: \K\S+' | tail -1)
    [[ -n $temp ]] || fail "can't log into qBittorrent and no temporary password in its logs (try: docker restart qbittorrent)"
    qbit_login admin "$temp" || fail "qBittorrent temporary password rejected"
    qbit /app/setPreferences --data-urlencode "json=$(jq -nc --arg u "$QBIT_USER" --arg p "$QBIT_PASS" \
      '{web_ui_username: $u, web_ui_password: $p}')" >/dev/null
    qbit_login "$QBIT_USER" "$QBIT_PASS" || fail "qBittorrent login failed after setting credentials"
    note "credentials set to QBIT_USER/QBIT_PASS from .env"
  fi
  qbit /app/setPreferences --data-urlencode 'json={"save_path":"/data/torrents","temp_path_enabled":false}' >/dev/null
  # Extra public trackers for every new (non-private) torrent, from a list that's re-tested daily.
  qbit /app/setPreferences --data-urlencode "json=$(jq -nc --arg u "$TRACKERS_URL" \
    '{add_trackers_from_url_enabled: true, add_trackers_url: $u}')" >/dev/null
  note "extra trackers from $TRACKERS_URL"
  # Stalled torrents don't hold one of the active-download slots.
  qbit /app/setPreferences --data-urlencode 'json={"max_active_downloads":5,"max_active_torrents":8,"dont_count_slow_torrents":true}' >/dev/null
  note "queue: 5 active downloads, slow torrents don't count"
  local cat path existing
  existing=$(qbit /torrents/categories)
  for cat in radarr:/data/torrents/movies sonarr:/data/torrents/tv; do
    path=${cat#*:}; cat=${cat%%:*}
    if jq -e --arg c "$cat" 'has($c)' <<<"$existing" >/dev/null; then
      qbit /torrents/editCategory --data-urlencode "category=$cat" --data-urlencode "savePath=$path" >/dev/null
    else
      qbit /torrents/createCategory --data-urlencode "category=$cat" --data-urlencode "savePath=$path" >/dev/null
    fi
    note "category $cat → $path"
  done
}

# ---------------------------------------------------------------- Radarr / Sonarr
# ensure_download_client <app> <category-field> <category>
ensure_download_client() {
  local app=$1 field=$2 category=$3 body
  if arr "$app" GET /downloadclient | jq -e 'any(.[]; .name=="qBittorrent")' >/dev/null; then
    note "download client exists"; return
  fi
  body=$(arr "$app" GET /downloadclient/schema | jq -c \
    --arg u "$QBIT_USER" --arg p "$QBIT_PASS" --arg f "$field" --arg c "$category" '
    .[] | select(.implementation=="QBittorrent")
    | .name="qBittorrent" | .enable=true
    | .fields |= map(
        if   .name=="host"     then .value="qbittorrent"
        elif .name=="port"     then .value=8080
        elif .name=="username" then .value=$u
        elif .name=="password" then .value=$p
        elif .name==$f         then .value=$c
        else . end)')
  arr "$app" POST /downloadclient "$body" >/dev/null
  note "download client qBittorrent added (category $category)"
}

# ensure_root_folder <app> <path>
ensure_root_folder() {
  local app=$1 path=$2
  if arr "$app" GET /rootfolder | jq -e --arg p "$path" 'any(.[]; .path==$p)' >/dev/null; then
    note "root folder $path exists"; return
  fi
  arr "$app" POST /rootfolder "$(jq -nc --arg p "$path" '{path:$p}')" >/dev/null
  note "root folder $path added"
}

# set_naming <app> <jq-merge-object>
set_naming() {
  local app=$1 patch=$2 body
  body=$(arr "$app" GET /config/naming | jq -c ". + $patch")
  arr "$app" PUT /config/naming "$body" >/dev/null
  note "naming formats set"
}

# ensure_cf <app> <name> <specifications-json>: creates or updates a custom format.
ensure_cf() {
  local app=$1 name=$2 specs=$3 id body
  body=$(jq -nc --arg n "$name" --argjson s "$specs" '{name:$n, includeCustomFormatWhenRenaming:false, specifications:$s}')
  id=$(arr "$app" GET /customformat | jq -r --arg n "$name" '.[] | select(.name==$n) | .id')
  if [[ -n $id ]]; then
    arr "$app" PUT "/customformat/$id" "$(jq -c --argjson id "$id" '.id=$id' <<<"$body")" >/dev/null
  else
    arr "$app" POST /customformat "$body" >/dev/null
  fi
  note "custom format $name"
}

title_spec() { # title_spec <name> <regex>
  jq -nc --arg n "$1" --arg r "$2" \
    '{name:$n, implementation:"ReleaseTitleSpecification", negate:false, required:false, fields:[{name:"value", value:$r}]}'
}
language_spec() { # language_spec <app> <language-name>; ids differ between apps, so look them up
  local id
  id=$(arr "$1" GET /language | jq -r --arg l "$2" '.[] | select(.name==$l) | .id')
  [[ -n $id ]] || fail "$1 has no language named $2"
  jq -nc --arg n "$2" --argjson id "$id" \
    '{name:$n, implementation:"LanguageSpecification", negate:false, required:false, fields:[{name:"value", value:$id}]}'
}

wire_spanish_formats() {
  local app=$1
  ensure_cf "$app" "ES Latino"     "[$(title_spec Latino '\b(latino|latam|lat|spa[ ._-]?lat|es[ ._-]?la)\b')]"
  ensure_cf "$app" "ES Castellano" "[$(title_spec Castellano '\b(castellano|spa[ ._-]?(esp|cas)|es[ ._-]?es)\b')]"
  # Same-type specs are OR'd: matches either parsed Spanish language.
  ensure_cf "$app" "ES Any"        "[$(language_spec "$app" Spanish), $(language_spec "$app" 'Spanish (Latino)')]"
  # Radarr/Sonarr don't parse SPA/ESP as Spanish ("[Esp]", "DUAL AUDiO SPA ENG", "Eng Fre Ita Spa").
  # Same score as ES Any, and only when ES Any didn't match (required, negated languages), so never both.
  ensure_cf "$app" "ES Tag"        "[$(title_spec 'SPA/ESP' '\b(spa|esp)\b'),
    $(language_spec "$app" Spanish | jq -c '.negate=true | .required=true'),
    $(language_spec "$app" 'Spanish (Latino)' | jq -c '.negate=true | .required=true')]"
  ensure_cf "$app" "Dual/Multi"    "[$(title_spec 'Dual/Multi' '\b(dual|multi)\b')]"
}

# ensure_profile <app>: "Español" = HD-1080p + Spanish custom-format scores.
ensure_profile() {
  local app=$1 profiles base
  profiles=$(arr "$app" GET /qualityprofile)
  base=$(jq -c '(.[] | select(.name=="Español")) // (.[] | select(.name=="HD-1080p") | del(.id) | .name="Español")' <<<"$profiles" | head -1)
  [[ -n $base ]] || fail "$app has neither an Español nor an HD-1080p profile"
  base=$(jq -c --arg app "$app" '
    .formatItems |= map(.score = ({"ES Latino":250, "ES Castellano":100, "ES Any":75, "ES Tag":75, "Dual/Multi":25}[.name] // .score))
    | .minFormatScore=0 | .cutoffFormatScore=250 | .upgradeAllowed=true
    # Every 1080p quality, REMUX included, sits in one "1080p" group. Qualities in a group rank equal,
    # so the Spanish score picks the release. Radarr/Sonarr compare quality before custom-format score,
    # so with separate ranks an English Bluray (or REMUX) would beat a Latino WEB-DL.
    | def is1080:  (.quality.name? // "") | test("^((HDTV|WEBDL|WEBRip|Bluray)-1080p|Remux-1080p|Bluray-1080p Remux)$");
      def group:   (.items // []) | length > 0;
      def has1080: is1080 or ((.items // []) | any(.[]; is1080));
      (.cutoff as $c | [.items[] | select(has1080) | if group then .id else .quality.id end] | index($c) != null) as $cutoff_was_1080
    | if any(.items[]; .name? == "1080p") then . else
        [.items[] | if group then .items[] else . end | select(is1080)] as $members
        | ([.items[] | .id? // empty | select(. >= 1000)] | max + 1) as $gid
        | ([.items | to_entries[] | select(.value | has1080) | .key] | first) as $pos
        | .items = ([.items[] | select(has1080 | not)]
                    | .[:$pos] + [{id: $gid, name: "1080p", allowed: true, items: $members}] + .[$pos:])
      end
    | (.items[] | select(.name? == "1080p")) |= (.allowed=true | .items |= map(.allowed=true))
    | if $cutoff_was_1080 then .cutoff = (.items[] | select(.name? == "1080p") | .id) else . end
    | if $app=="radarr" then .language={id:-1, name:"Any"} else . end' <<<"$base")
  if jq -e 'has("id")' <<<"$base" >/dev/null; then
    arr "$app" PUT "/qualityprofile/$(jq -r .id <<<"$base")" "$base" >/dev/null
  else
    arr "$app" POST /qualityprofile "$base" >/dev/null
  fi
  note "quality profile Español"
  # Proper/REPACK revisions also rank above custom-format score, so a score-0 REPACK would beat a
  # Spanish release. "Do not prefer" leaves the choice to the score.
  arr "$app" PUT /config/mediamanagement \
    "$(arr "$app" GET /config/mediamanagement | jq -c '.downloadPropersAndRepacks="doNotPrefer"')" >/dev/null
  note "propers/repacks: do not prefer"
}

# set_size_limits: no maximum size for 1080p movies (earlier versions capped them at 60 MB/min).
# Bluray-1080p keeps a 25 MB/min minimum, below Radarr's default, so smaller encodes still qualify.
set_size_limits() {
  local body
  body=$(arr radarr GET /qualitydefinition | jq -c '
    map(if (.quality.name | test("^(HDTV|WEBDL|WEBRip|Bluray)-1080p$")) then
          .maxSize=null | .preferredSize=null
          | if .quality.name=="Bluray-1080p" then .minSize=25 else . end
        else . end)')
  arr radarr PUT /qualitydefinition/update "$body" >/dev/null
  note "1080p: no maximum file size"
}

ensure_jellyfin_connection() {
  local app=$1 body
  if [[ -z ${JELLYFIN_API_KEY:-} ]]; then
    note "skipping Jellyfin connection: set JELLYFIN_API_KEY in .env, then rerun"; return
  fi
  if arr "$app" GET /notification | jq -e 'any(.[]; .name=="Jellyfin")' >/dev/null; then
    note "Jellyfin connection exists"; return
  fi
  body=$(arr "$app" GET /notification/schema | jq -c --arg k "$JELLYFIN_API_KEY" '
    .[] | select(.implementation=="MediaBrowser")
    | .name="Jellyfin"
    | .fields |= map(
        if   .name=="host"          then .value="jellyfin"
        elif .name=="port"          then .value=8096
        elif .name=="apiKey"        then .value=$k
        elif .name=="updateLibrary" then .value=true
        else . end)
    # Refresh on every event that changes files on disk.
    | with_entries(if (.key|test("^on(Download|Upgrade|Rename|MovieDelete|MovieFileDelete|SeriesDelete|EpisodeFileDelete)$"))
                   then .value=true else . end)')
  arr "$app" POST /notification "$body" >/dev/null
  note "Jellyfin connection added"
}

wire_arr() {
  local app=$1
  log "$app"
  wait_http "http://localhost:$([[ $app == radarr ]] && echo 7878 || echo 8989)/ping"
  if [[ $app == radarr ]]; then
    ensure_download_client radarr movieCategory radarr
    ensure_root_folder radarr /data/media/movies
    set_naming radarr '{renameMovies:true, standardMovieFormat:"{Movie Title} ({Release Year})", movieFolderFormat:"{Movie Title} ({Release Year})"}'
  else
    ensure_download_client sonarr tvCategory sonarr
    ensure_root_folder sonarr /data/media/tv
    set_naming sonarr '{renameEpisodes:true, standardEpisodeFormat:"{Series Title} - S{season:00}E{episode:00} - {Episode Title}", seriesFolderFormat:"{Series Title}", seasonFolderFormat:"Season {season:00}"}'
  fi
  wire_spanish_formats "$app"
  ensure_profile "$app"
  [[ $app == radarr ]] && set_size_limits
  ensure_jellyfin_connection "$app"
}

# ---------------------------------------------------------------- Prowlarr
wire_prowlarr() {
  log "prowlarr"
  wait_http http://localhost:9696/ping
  local app port key body
  for app in Radarr Sonarr; do
    if arr prowlarr GET /applications | jq -e --arg a "$app" 'any(.[]; .implementation==$a)' >/dev/null; then
      note "application $app exists"; continue
    fi
    [[ $app == Radarr ]] && { port=7878; key=$RADARR_API_KEY; } || { port=8989; key=$SONARR_API_KEY; }
    body=$(arr prowlarr GET /applications/schema | jq -c --arg a "$app" --arg url "http://${app,,}:$port" --arg k "$key" '
      .[] | select(.implementation==$a)
      | .name=$a | .syncLevel="fullSync"
      | .fields |= map(
          if   .name=="prowlarrUrl" then .value="http://prowlarr:9696"
          elif .name=="baseUrl"     then .value=$url
          elif .name=="apiKey"      then .value=$k
          else . end)')
    arr prowlarr POST /applications "$body" >/dev/null
    note "application $app added"
  done
  ensure_flaresolverr
  # Public indexers; Prowlarr has no public Spanish movie/TV trackers, but these carry Latino/Castellano releases.
  ensure_indexer Knaben
  ensure_indexer thepiratebay
  ensure_indexer limetorrents
  ensure_indexer TorrentsCSV
  ensure_indexer 1337x  flaresolverr
  ensure_indexer uindex flaresolverr
}

# ensure_flaresolverr: tag "flaresolverr" + indexer proxy; indexers with that tag go through it.
ensure_flaresolverr() {
  local tag body
  tag=$(arr prowlarr GET /tag | jq -r '.[] | select(.label=="flaresolverr") | .id')
  [[ -n $tag ]] || tag=$(arr prowlarr POST /tag '{"label":"flaresolverr"}' | jq -r .id)
  if arr prowlarr GET /indexerproxy | jq -e 'any(.[]; .implementation=="FlareSolverr")' >/dev/null; then
    note "FlareSolverr proxy exists"; return
  fi
  body=$(arr prowlarr GET /indexerproxy/schema | jq -c --argjson t "$tag" '
    .[] | select(.implementation=="FlareSolverr")
    | .name="FlareSolverr" | .tags=[$t]
    | .fields |= map(if .name=="host" then .value="http://flaresolverr:8191/" else . end)')
  arr prowlarr POST /indexerproxy "$body" >/dev/null
  note "FlareSolverr proxy added (tag flaresolverr)"
}

# ensure_indexer <definition-or-name> [tag]: adds a public indexer; Prowlarr tests it on add.
ensure_indexer() {
  local def=$1 tag_label=${2:-} tags='[]' body
  if arr prowlarr GET /indexer | jq -e --arg d "$def" 'any(.[]; .definitionName==$d or .name==$d)' >/dev/null; then
    note "indexer $def exists"; return
  fi
  [[ -n $tag_label ]] && tags=$(arr prowlarr GET /tag | jq -c --arg l "$tag_label" '[.[] | select(.label==$l) | .id]')
  body=$(arr prowlarr GET /indexer/schema | jq -c --arg d "$def" --argjson tags "$tags" '
    first(.[] | select(.definitionName==$d or .name==$d)) | .enable=true | .appProfileId=1 | .priority=25 | .tags=$tags')
  [[ -n $body ]] || { note "indexer $def: no such definition in Prowlarr, skipped"; return; }
  if arr prowlarr POST /indexer "$body" >/dev/null 2>&1; then note "indexer $def added"
  else note "indexer $def: Prowlarr's test failed (site down or blocked), skipped"; fi
}

# ---------------------------------------------------------------- Jackett
# Spanish public trackers that Prowlarr can't load (they're Jackett C# indexers, not YAML definitions).
# Their titles end in SPANISH, which Radarr/Sonarr parse as Spanish, so they score as "ES Any".
JACKETT_INDEXERS=(dontorrent mejortorrent divxtotal)

wire_jackett() {
  log "jackett"
  wait_http http://localhost:9117/UI/Login
  # The UI answers long before the indexer list loads (minutes on first start).
  local deadline=$((SECONDS + 600)) id config server
  until jackett GET /indexers 2>/dev/null | jq -e 'length > 0' >/dev/null; do
    (( SECONDS < deadline )) || fail "Jackett's indexer list never loaded"
    sleep 5
  done
  server=$(jackett GET /server/config | jq -c '.flaresolverrurl="http://flaresolverr:8191"')
  jackett POST /server/config "$server" >/dev/null
  note "FlareSolverr → http://flaresolverr:8191"
  for id in "${JACKETT_INDEXERS[@]}"; do
    if ! config=$(jackett GET "/indexers/$id/config" 2>/dev/null); then
      note "indexer $id: not in this Jackett version, skipped"; continue
    fi
    # Posting the default config (site link included) is what "Add" does in the UI; Jackett tests it.
    if jackett POST "/indexers/$id/config" "$config" >/dev/null 2>&1; then
      note "indexer $id configured"
      ensure_torznab_indexer "$id"
    else
      note "indexer $id: Jackett's test failed (site down or moved), skipped"
    fi
  done
}

# ensure_torznab_indexer <jackett-id>: adds a Jackett indexer to Prowlarr as a Generic Torznab feed.
ensure_torznab_indexer() {
  local id=$1 name="$1 (Jackett)" body
  if arr prowlarr GET /indexer | jq -e --arg n "$name" 'any(.[]; .name==$n)' >/dev/null; then
    note "Prowlarr indexer $name exists"; return
  fi
  body=$(arr prowlarr GET /indexer/schema | jq -c --arg n "$name" --arg id "$id" --arg k "$(jackett_key)" '
    first(.[] | select(.implementation=="Torznab" and .name=="Generic Torznab"))
    | .name=$n | .enable=true | .appProfileId=1 | .priority=20
    | .fields |= map(
        if   .name=="baseUrl" then .value="http://jackett:9117/api/v2.0/indexers/\($id)/results/torznab/"
        elif .name=="apiPath" then .value="/api"
        elif .name=="apiKey"  then .value=$k
        else . end)')
  if arr prowlarr POST /indexer "$body" >/dev/null 2>&1; then note "Prowlarr indexer $name added"
  else note "Prowlarr indexer $name: test failed, skipped"; fi
}

# ---------------------------------------------------------------- Bazarr
wire_bazarr() {
  log "bazarr"
  wait_http http://localhost:6767
  local profile_id profiles
  # Reuse the profile's id if it already exists so reruns update it instead of adding another.
  profile_id=$(bazarr GET /system/languages/profiles | jq -r '(.[] | select(.name=="Español + English") | .profileId) // 1' | head -1)
  profiles=$(jq -nc --argjson id "$profile_id" '[{
    profileId: $id, name: "Español + English", cutoff: null, originalFormat: false, tag: null,
    mustContain: [], mustNotContain: [],
    items: [ {id:1, language:"es", hi:"False", forced:"False", audio_exclude:"False", audio_only_include:"False"},
             {id:2, language:"en", hi:"False", forced:"False", audio_exclude:"False", audio_only_include:"False"} ]
  }]')
  bazarr POST /system/settings \
    --data-urlencode 'settings-general-use_radarr=true' \
    --data-urlencode 'settings-general-use_sonarr=true' \
    --data-urlencode 'settings-radarr-ip=radarr' \
    --data-urlencode 'settings-radarr-port=7878' \
    --data-urlencode "settings-radarr-apikey=$RADARR_API_KEY" \
    --data-urlencode 'settings-sonarr-ip=sonarr' \
    --data-urlencode 'settings-sonarr-port=8989' \
    --data-urlencode "settings-sonarr-apikey=$SONARR_API_KEY" \
    --data-urlencode 'languages-enabled=es' \
    --data-urlencode 'languages-enabled=en' \
    --data-urlencode "languages-profiles=$profiles" \
    --data-urlencode 'settings-general-movie_default_enabled=true' \
    --data-urlencode "settings-general-movie_default_profile=$profile_id" \
    --data-urlencode 'settings-general-serie_default_enabled=true' \
    --data-urlencode "settings-general-serie_default_profile=$profile_id" >/dev/null
  note "Radarr + Sonarr connected, subtitles: Español + English"
}

wire_qbittorrent
wire_arr radarr
wire_arr sonarr
wire_prowlarr
wire_jackett
wire_bazarr
log "done — run scripts/verify.sh"
