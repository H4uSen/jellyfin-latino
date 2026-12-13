# Shared helpers for wire-up.sh and verify.sh. Source, don't execute.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
set -a; source "$ROOT/.env"; set +a

QBIT_COOKIES=$(mktemp)
JACKETT_COOKIES=$(mktemp)
trap 'rm -f "$QBIT_COOKIES" "$JACKETT_COOKIES"' EXIT

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
fail() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# arr <radarr|sonarr|prowlarr> <METHOD> <path> [json-body]
arr() {
  local app=$1 method=$2 path=$3 body=${4:-} port key ver=v3
  case $app in
    radarr)   port=7878; key=$RADARR_API_KEY ;;
    sonarr)   port=8989; key=$SONARR_API_KEY ;;
    prowlarr) port=9696; key=$PROWLARR_API_KEY; ver=v1 ;;
    *) fail "unknown app $app" ;;
  esac
  local args=(-sS --fail-with-body -X "$method" -H "X-Api-Key: $key" -H 'Content-Type: application/json')
  [[ -n $body ]] && args+=(--data "$body")
  curl "${args[@]}" "http://localhost:$port/api/$ver$path"
}

# wait_http <url> [seconds]
wait_http() {
  local url=$1 deadline=$((SECONDS + ${2:-120}))
  until curl -s -o /dev/null -m 3 "$url"; do
    (( SECONDS < deadline )) || fail "timed out waiting for $url"
    sleep 2
  done
}

# qbit_login <user> <pass>: returns 0 on success, keeps the session cookie.
qbit_login() {
  # qBittorrent 5.x answers 204 with no body, older versions "Ok."; a session cookie means success.
  : >"$QBIT_COOKIES"
  curl -s -o /dev/null -c "$QBIT_COOKIES" -H 'Referer: http://localhost:8080' \
    --data-urlencode "username=$1" --data-urlencode "password=$2" \
    http://localhost:8080/api/v2/auth/login
  grep -q QBT_SID "$QBIT_COOKIES"
}

# qbit <path> [extra curl args]: authenticated qBittorrent Web API call.
qbit() {
  local path=$1; shift
  curl -sS --fail-with-body -b "$QBIT_COOKIES" -H 'Referer: http://localhost:8080' "$@" "http://localhost:8080/api/v2$path"
}

# bazarr_key: reads Bazarr's own API key from its config file.
bazarr_key() {
  python3 -c 'import sys,yaml; print(yaml.safe_load(open(sys.argv[1]))["auth"]["apikey"])' \
    "$ROOT/config/bazarr/config/config.yaml"
}

# jackett_key: reads Jackett's API key (for Torznab feeds) from its config file.
jackett_key() {
  jq -r .APIKey "$ROOT/config/jackett/Jackett/ServerConfig.json"
}

# jackett <METHOD> <path> [json-body]: Jackett admin API. With no admin password set, visiting the
# dashboard hands out the session cookie the API wants.
jackett() {
  local method=$1 path=$2 body=${3:-}
  [[ -s $JACKETT_COOKIES ]] || curl -s -o /dev/null -L -c "$JACKETT_COOKIES" http://localhost:9117/UI/Dashboard
  local args=(-sS --fail-with-body -b "$JACKETT_COOKIES" -X "$method" -H 'Content-Type: application/json')
  [[ -n $body ]] && args+=(--data "$body")
  curl "${args[@]}" "http://localhost:9117/api/v2.0$path"
}

# bazarr <METHOD> <path> [curl args]
bazarr() {
  local method=$1 path=$2; shift 2
  curl -sS --fail-with-body -X "$method" -H "X-API-KEY: $(bazarr_key)" "$@" "http://localhost:6767/api$path"
}
