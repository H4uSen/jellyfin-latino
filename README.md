# Jellyfin automation stack

Request a movie or show in **Seerr** and it lands in **Jellyfin**, renamed, with subtitles,
and with **Spanish audio preferred (Latino > Castellano > other Spanish)**.

```
Seerr (request) → Radarr / Sonarr (search via Prowlarr + Jackett) → qBittorrent behind a VPN (download)
  → Radarr / Sonarr (hardlink + rename into data/media) → audio check → Bazarr (subtitles) → Jellyfin (refresh + stream)
```

Everything runs in Docker Compose on one Linux machine. Scripts wire the apps together through their APIs,
so only the parts that need your own accounts or choices are done by hand.

> **Legal note:** this stack automates BitTorrent downloads. Only download content you have the right to.
> You are responsible for how you use it.

## Requirements

- Linux with Docker Engine and the Compose plugin (`docker compose`), plus `bash`, `curl`, `jq` and `openssl` on the host.
- Disk space for your library: 1080p REMUX releases run 25–35 GB each (see *Size* below).
- Optional: an Intel GPU for hardware transcoding (Quick Sync). Without one, delete the `group_add` and `devices`
  lines of the `jellyfin` service in `compose.yaml`; Jellyfin then transcodes on the CPU.

## Services

| App | URL | Role |
| --- | --- | --- |
| Jellyfin | http://localhost:8096 | Streams the library (Intel Quick Sync transcoding) |
| Seerr | http://localhost:5055 | Request portal (successor to Jellyseerr) |
| Radarr | http://localhost:7878 | Movies |
| Sonarr | http://localhost:8989 | TV |
| Prowlarr | http://localhost:9696 | Indexers, synced to Radarr + Sonarr |
| FlareSolverr | (internal only) | Solves Cloudflare challenges for Prowlarr |
| qBittorrent | http://localhost:8080 | Downloads (login: `QBIT_USER` / `QBIT_PASS` in `.env`), only through the VPN |
| gluetun | (no UI) | VPN tunnel + kill switch for qBittorrent (free Cloudflare WARP) |
| Jackett | http://localhost:9117 | Spanish public trackers Prowlarr lacks: DonTorrent, MejorTorrent, DivxTotal |
| audio-check | (logs only) | Replaces imports named Spanish that have no Spanish audio; stops upgrades when a file already has a Latino track |
| autoheal | (no UI) | Restarts qBittorrent if it loses the VPN network after a gluetun restart |
| Bazarr | http://localhost:6767 | Subtitles, Spanish + English |

From another device, replace `localhost` with the host's LAN IP or its Tailscale name.
Between containers, apps reach each other by name (`http://radarr:7878`, `http://jellyfin:8096`, …), never `localhost`.

## Layout

```
compose.yaml          all services (+ opt-in recyclarr)
.env                  secrets + API keys (gitignored, created by scripts/init-env.sh)
config/<app>/         app configs (gitignored)
data/torrents/{movies,tv}   qBittorrent downloads, by category
data/media/{movies,tv}      the library Jellyfin reads
scripts/              init-env, setup-vpn, wire-up, verify, check-up, check-hardlink, audio-check.py
recyclarr/recyclarr.yml     optional TRaSH quality sizes
```

Every app sees the same `./data` at `/data`, so Radarr/Sonarr **hardlink** finished downloads into the
library. The file exists once on disk, and qBittorrent can keep seeding it.

## First run

```bash
git clone https://github.com/H4uSen/jellyfin-latino.git && cd jellyfin-latino
```

1. `scripts/init-env.sh` creates `.env` with generated API keys and passwords, your user and group ids and
   the `render` group id, plus the folders. Then open `.env` and set `TZ` to your timezone.
2. `scripts/setup-vpn.sh` registers a free Cloudflare WARP account and writes `config/gluetun/wireguard/wg0.conf`.
   Then `docker compose up -d` and `scripts/check-up.sh` (every UI should answer).
3. `scripts/wire-up.sh` connects everything it can through the APIs (safe to rerun):
   - qBittorrent login from `.env`, save path, `radarr`/`sonarr` categories
   - qBittorrent queue: 5 active downloads, stalled torrents don't hold a slot
   - qBittorrent adds extra public trackers to every new torrent from
     [ngosang/trackerslist](https://github.com/ngosang/trackerslist) (`trackers_best.txt`, re-tested daily).
     Static lists such as torrenttrackerlist.com are mostly dead (15 of 161 answered in Oct 2026), so don't paste those in.
   - Radarr/Sonarr: qBittorrent client, root folders, renaming, Spanish custom formats, `Español` profile
   - Prowlarr → Radarr + Sonarr (full sync)
   - Jackett: DonTorrent, MejorTorrent and DivxTotal, each added to Prowlarr as `<name> (Jackett)`.
     On first start Jackett needs ~4 minutes to load its indexers; the script waits.
   - Bazarr → Radarr + Sonarr, language profile *Español + English* as the default

Then the manual parts, which need your accounts or choices:

4. **Jellyfin wizard** (http://localhost:8096)
   - Create your admin user. Set the preferred display language to Español if you like.
   - Add libraries: *Movies* → `/data/media/movies`, *Shows* → `/data/media/tv`. Metadata language: Spanish, country: your choice.
   - Dashboard → Playback → Transcoding: Hardware acceleration **Intel QuickSync (QSV)**, device `/dev/dri/renderD128`, then enable the codecs it offers (H264, HEVC, VP9, AV1 decode).
   - User → Playback: **Preferred audio language: Spanish**, subtitle mode *Smart*. Repeat for each user.
   - Dashboard → API Keys → `+` → name it `arr`. Put it in `.env` as `JELLYFIN_API_KEY=…`.
   - Run `scripts/wire-up.sh` again. Radarr/Sonarr now refresh Jellyfin after every import.
5. **Prowlarr indexers.** `wire-up.sh` adds these public indexers: Knaben, The Pirate Bay, LimeTorrents, TorrentsCSV,
   1337x and uindex. The last two go through **FlareSolverr** (tag `flaresolverr`) to get past Cloudflare. All of them return
   Latino/Castellano releases, for example `Coco.2017.1080p.Eng-Spa(Latino)`.
   - Prowlarr has **no public Spanish movie/TV trackers**. The three that still exist (DonTorrent, MejorTorrent,
     DivxTotal) are Jackett-only, so they come in through Jackett (see step 3). They're Spain-based, so their releases
     are mostly **Castellano** and are tagged `SPANISH`, scoring as *ES Any* (+75). Their domains change often;
     `docker compose pull jackett && docker compose up -d jackett` picks up the new ones.
   - For **Latino**, the remaining Spanish trackers are private and need an account: **Lat-Team** (Latino, the best fit), Torrenteros,
     HD-Olimpo, HDZero, Milnueve, eMuwarez, NOBS. If you get an account, add it under Indexers → Add Indexer with your API key/cookie.
   - Known gaps: LimeTorrents doesn't sync to Radarr (its RSS feed has no movie results, so Radarr's test rejects it).
     TorrentsCSV has no categories, so it only works for manual searches inside Prowlarr.
6. **Bazarr providers** (http://localhost:6767): Settings → Providers. Add **Subdivx** (Latin American Spanish), **OpenSubtitles.com**
   (free account), **Podnapisi**. Optionally enable Settings → Subtitles → *Subtitle sync* and set a minimum score of 90.
7. **Seerr wizard** (http://localhost:5055): sign in with Jellyfin (URL `http://jellyfin:8096`), sync libraries, then add:
   - Radarr: host `radarr`, port `7878`, API key = `RADARR_API_KEY` from `.env`, profile **Español**, root `/data/media/movies`, *Default server* ✔
   - Sonarr: host `sonarr`, port `8989`, API key = `SONARR_API_KEY`, profile **Español**, root `/data/media/tv`, *Default server* ✔
   - Users → request limits as you like.
8. `scripts/verify.sh` should report **All checks passed**, with no SKIP lines once `JELLYFIN_API_KEY` is set.
9. **End-to-end test:** request a movie in Seerr and watch it go through Radarr → Activity, qBittorrent, then Jellyfin.

## How the Spanish-audio preference works

Radarr and Sonarr score releases with five custom formats, used by the **Español** quality profile (based on HD-1080p):

| Custom format | Matches | Score |
| --- | --- | --- |
| ES Latino | title has `latino`, `latam`, `lat`, `spa-lat`, `es-la` | +250 |
| ES Castellano | title has `castellano`, `spa-esp`, `spa-cas`, `es-es` | +100 |
| ES Any | parsed language Spanish or Spanish (Latino) | +75 |
| ES Tag | title has `spa` or `esp` (`[Esp]`, `DUAL AUDiO SPA ENG`, `Eng Fre Ita Spa`), only when ES Any didn't match | +75 |
| Dual/Multi | title has `dual` or `multi` | +25 |

Radarr/Sonarr don't parse `SPA`/`ESP` as Spanish on their own; *ES Tag* catches those (about 1 in 18 Spanish releases
in an Oct 2026 sample). It and *ES Any* never both apply, so no release gets the +75 twice.
Scores add up: Latino releases score 250–350, Castellano at most 200, other Spanish 75–100, an untagged dual-audio
release 25 and an English-only release 0. Latino's 250 keeps every Latino release above every Castellano one.
The minimum score is 0, so **English-only releases are still downloaded when nothing Spanish exists**.
Upgrades continue until a release reaches 250 (Latino), so a better Spanish release replaces the old file when it appears.
Change the numbers in `scripts/wire-up.sh` (`ensure_profile`) and rerun it.

**Quality ranking:** Radarr/Sonarr compare quality (and Proper/REPACK revisions) *before* custom-format score, so
with the usual HDTV < WEB < Bluray < REMUX ladder an English Bluray would beat a Latino WEB-DL. The Español
profile therefore puts every 1080p quality, REMUX included, in **one `1080p` group** (they rank equal), and
"Propers and Repacks" is set to *Do not prefer*. The Spanish score alone picks the release. Within equal scores,
seeders and size break the tie.

**Size:** there's **no maximum file size** (`set_size_limits` in `wire-up.sh`), and Blu-ray **REMUX** (25–35 GB)
is allowed. Full-disc REMUXes often carry the Latino track, so expect many movies to land as REMUX.
Recyclarr deliberately doesn't touch Radarr sizes, because TRaSH's would add a maximum back.

The language comes from the **release name**, so Spanish-language indexers matter more than any setting here.

**Audio check:** because scoring trusts the name, a release called `…LATINO…` with only English audio would win.
The `audio-check` service compares every file's real audio tracks (Radarr/Sonarr's media info) with its name
every 30 minutes. When a file matched *ES Latino*, *ES Castellano* or *ES Any* but has no Spanish track, it blocklists
that release, deletes the file and searches again (English is still the fallback if nothing else exists).
Files with untagged (`und`) tracks are left alone. See what it did with `docker logs audio-check`.

It also handles the reverse: a release named as English that turns out to carry Spanish. Radarr/Sonarr take a
file's language from its *name*, so they'd keep "upgrading" it. The audio check reads each file's track titles
with ffprobe; when it finds a **Latino** track (title "Latino", "Latinoamérica", "Spanish (Latin America)",
or a language tag like `es-419`) in a file whose name didn't match *ES Latino*, it **unmonitors** that movie or
episode so it's never replaced. Castellano or unlabelled Spanish tracks stay monitored, so a Latino release can still
replace them. To let Radarr look for upgrades again, re-monitor the movie in Radarr.
Set `AUDIO_CHECK_FIX=false` in `.env` to only report, or run `python3 scripts/audio-check.py --once --dry-run`.

## Optional: automatic movies (Trakt list)

An example import list that adds popular action movies on its own. Radarr → Settings → Import Lists → `+` → Trakt Popular, for example **Acción 7+ (2021-2026)**: Trakt *Popular Movies*, genre `action`,
rating `70-100`, years `2020-2026`, limit 30, profile Español, search on add. Radarr re-checks it every 12 h and
downloads anything new that appears on it. It needs a Trakt sign-in, so you create it in the UI; `wire-up.sh` doesn't.

- Update **Years** each January (e.g. `2021-2027`) to keep it to recent movies.
- Trakt's year filter isn't perfect: *Avengers: Endgame* (2019) got in. To keep a movie from being re-added after
  you delete it, tick *Add List Exclusion* in the delete dialog.
- With no size cap and REMUX allowed, 30 movies can come to 300 GB–1 TB. Watch free space with `df -h /`.

## Day-to-day

```bash
docker compose ps                 # status
docker compose logs -f radarr     # follow one app
docker compose pull && docker compose up -d   # update everything
scripts/verify.sh                 # check the wiring is intact
docker compose run --rm recyclarr sync        # optional: TRaSH size limits
```

Everything uses `restart: unless-stopped`, so the stack comes back after a reboot as long as Docker is running.
To pause it, run `docker compose stop`.

**Backups:** `config/` holds all settings and databases, including everything set by hand in the UIs (Jellyfin users,
Seerr, Bazarr providers, import lists). It is not in git, so back it up yourself, together with `.env`:

```bash
docker compose stop && tar czf ~/jellyfin-config-$(date +%F).tar.gz config .env && docker compose start
```

## Network and security notes

- Docker-published ports bypass `ufw`, so **every device on the current Wi-Fi can reach these UIs**. That's fine at home,
  but on public Wi-Fi run `docker compose stop` or enable authentication in each app
  (Radarr/Sonarr/Prowlarr: Settings → General → Authentication; Bazarr: Settings → General → Security).
- Remote access goes over Tailscale (`sudo tailscale up`). Nothing is exposed to the internet.
- **VPN:** qBittorrent shares gluetun's network, so all its traffic goes through Cloudflare WARP. If the tunnel
  drops, gluetun's firewall blocks it instead of falling back to your real IP. Your ISP sees only encrypted
  traffic to Cloudflare, and peers see a Cloudflare IP. Limits of the free option: no port forwarding (fewer
  peers, weaker seeding), and Cloudflare isn't a no-logs privacy VPN. For more privacy, put a paid provider's
  WireGuard file at `config/gluetun/wireguard/wg0.conf` (ProtonVPN/AirVPN also give port forwarding).
  Only torrents go through the VPN; Prowlarr/Jackett searches don't.

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| `wire-up.sh`: can't log into qBittorrent | `docker restart qbittorrent`, rerun. The script reads the new temporary password from the logs |
| Imports copy instead of hardlink | `scripts/check-hardlink.sh` should say PASS. Every container must mount `./data` paths under `/data` |
| Jellyfin doesn't show new items (and its log never says `Watching directory`) | Jellyfin ignores library folders that were empty at startup. `data/media/{movies,tv}/.keep` prevents that; if missing, recreate them and `docker restart jellyfin` |
| Jellyfin still doesn't show new items | Check `JELLYFIN_API_KEY` in `.env`, rerun `wire-up.sh`, and look at Radarr → Settings → Connect → Jellyfin → Test |
| Transcoding uses the CPU | Jellyfin → Playback → Transcoding must be QSV with `/dev/dri/renderD128` |
| Nothing found for a title | Add more indexers in Prowlarr; check Radarr → Activity → Blocklist / History |
| qBittorrent downloads stall, `verify.sh` fails the VPN checks | `docker logs gluetun`. If WARP is unreachable, rerun `scripts/setup-vpn.sh` and `docker compose up -d gluetun` |
| qBittorrent UI unreachable after restarting gluetun | autoheal fixes it within ~1 min; or `docker compose restart gluetun` (plain `docker restart gluetun` strands qBittorrent) |
| A Jackett indexer stops returning results | Its site moved domain: `docker compose pull jackett && docker compose up -d jackett` |

## Checklist

- [ ] Stack running (`check-up.sh`)
- [ ] `wire-up.sh` ran cleanly (qBittorrent, Radarr/Sonarr, Spanish profile, Prowlarr, Jackett, Bazarr)
- [ ] Hardlinks work (`check-hardlink.sh`)
- [ ] Jellyfin wizard done, API key in `.env`, `wire-up.sh` rerun
- [ ] Bazarr providers added
- [ ] Seerr connected to Jellyfin + Radarr + Sonarr
- [ ] `verify.sh` says **All checks passed**
- [ ] Test: request a movie end to end
