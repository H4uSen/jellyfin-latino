#!/usr/bin/env bash
# Proves imports will be hardlinks: inside radarr, links a file from /data/torrents into /data/media.
set -euo pipefail
docker exec radarr sh -c '
  set -e
  src=/data/torrents/movies/.hardlink-test dst=/data/media/movies/.hardlink-test
  trap "rm -f $src $dst" EXIT
  echo test > $src
  ln $src $dst
  links=$(stat -c %h $src)
  [ "$links" = 2 ] && echo "PASS hardlink works (link count $links)" || { echo "FAIL link count $links"; exit 1; }
'
