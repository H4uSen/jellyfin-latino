#!/usr/bin/env bash
# Creates .env with fresh secrets (only if missing) and the config/data directory tree.
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ ! -f .env ]]; then
  cp .env.example .env
  sed -i \
    -e "s|^RADARR_API_KEY=.*|RADARR_API_KEY=$(openssl rand -hex 16)|" \
    -e "s|^SONARR_API_KEY=.*|SONARR_API_KEY=$(openssl rand -hex 16)|" \
    -e "s|^PROWLARR_API_KEY=.*|PROWLARR_API_KEY=$(openssl rand -hex 16)|" \
    -e "s|^QBIT_PASS=.*|QBIT_PASS=$(openssl rand -hex 12)|" \
    -e "s|^PUID=.*|PUID=$(id -u)|" \
    -e "s|^PGID=.*|PGID=$(id -g)|" \
    -e "s|^RENDER_GID=.*|RENDER_GID=$(getent group render | cut -d: -f3)|" \
    .env
  chmod 600 .env
  echo "Created .env"
else
  echo ".env already exists, leaving it alone"
fi

mkdir -p data/torrents/{movies,tv} data/media/{movies,tv}
# Jellyfin skips (and never watches) library folders that are empty at startup.
touch data/media/movies/.keep data/media/tv/.keep
mkdir -p config/{jellyfin/cache,seerr,radarr,sonarr,prowlarr,qbittorrent,bazarr}
echo "Directories ready"
