#!/usr/bin/env python3
"""Finds imports whose release name promised Spanish audio but whose file has none, and replaces them.

Radarr/Sonarr score releases on the *name* (custom formats ES Latino / ES Castellano / ES Any), so a
mislabeled release can win. After import they read the file's real audio tracks (mediaInfo), which
this script compares against the name. For each mismatch it, if AUDIO_CHECK_FIX is true:
  1. marks the grab as failed, which blocklists that release,
  2. deletes the file (otherwise its inflated score blocks every replacement),
  3. searches again. With no Spanish release left, Radarr/Sonarr fall back to English as usual.

Files with untagged ("und") or unknown audio tracks are left alone, since they may well be Spanish.

The opposite case: a release named as English (score 0) can carry a Spanish track, and Radarr/Sonarr
take a file's language from its name, so they keep "upgrading" it. When ffprobe finds a Latino track
(title "Latino", "Latinoamérica"..., or a language tag like es-419/es-MX) in a file whose name didn't
match ES Latino, the movie or episode is unmonitored: it already has the best audio. Other Spanish
tracks (Castellano, or unlabelled) stay monitored so a Latino release can still replace them.

Runs as the audio-check service in compose.yaml. On the host: python3 scripts/audio-check.py --once
(reads .env and uses localhost URLs; add --dry-run to only report).
"""
import json
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SPANISH_FORMATS = {"ES Latino", "ES Castellano", "ES Any", "ES Tag"}
SPANISH_CODES = {"spa", "es", "esp", "spanish", "español", "espanol", "castellano", "latino"}
UNKNOWN_CODES = {"", "und", "unknown", "zxx", "mis", "mul"}
LATINO_TITLE = re.compile(r"latin|latam|\blat\b|hispanoam|m[eé]xic|\b419\b", re.I)
LATINO_LANG = re.compile(r"^(es|spa)[-_](419|mx|la|us|ar|co|cl|pe|ve)$", re.I)
SPANISH_TITLE = re.compile(r"espa[ñn]ol|spanish|castellano", re.I)


def log(msg):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), msg, flush=True)


class Arr:
    def __init__(self, name, url, key):
        self.name, self.url, self.key = name, url.rstrip("/"), key

    def call(self, method, path, body=None):
        req = urllib.request.Request(
            f"{self.url}/api/v3{path}", method=method,
            data=None if body is None else json.dumps(body).encode(),
            headers={"X-Api-Key": self.key, "Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=60) as resp:
            data = resp.read()
        return json.loads(data) if data else None


def audio_verdict(media_info):
    """'spanish', 'none' (known tracks, none Spanish) or 'unknown'."""
    raw = (media_info or {}).get("audioLanguages") or ""
    langs = [p.strip().lower() for p in raw.replace(",", "/").split("/")]
    if not langs or any(l in UNKNOWN_CODES for l in langs):
        return "unknown"
    return "spanish" if any(l in SPANISH_CODES for l in langs) else "none"


def promised_spanish(file):
    return any(cf["name"] in SPANISH_FORMATS for cf in file.get("customFormats") or [])


def grab_for_import(history):
    """The grab history record behind the newest import in a history list, or None."""
    imports = [h for h in history if h["eventType"] == "downloadFolderImported" and h.get("downloadId")]
    if not imports:
        return None
    download_id = max(imports, key=lambda h: h["date"])["downloadId"]
    grabs = [h for h in history if h["eventType"] == "grabbed" and h.get("downloadId") == download_id]
    return max(grabs, key=lambda h: h["date"]) if grabs else None


def suspects(arr):
    """Yields (file, label, search_command, history) for each mislabeled file."""
    if arr.name == "radarr":
        for movie in arr.call("GET", "/movie"):
            file = movie.get("movieFile")
            if file and promised_spanish(file) and audio_verdict(file.get("mediaInfo")) == "none":
                history = lambda m=movie: arr.call("GET", f"/history/movie?movieId={m['id']}")
                yield file, f"{movie['title']} ({movie.get('year')})", \
                    {"name": "MoviesSearch", "movieIds": [movie["id"]]}, history
    else:
        for series in arr.call("GET", "/series"):
            if not (series.get("statistics") or {}).get("episodeFileCount"):
                continue
            for file in arr.call("GET", f"/episodefile?seriesId={series['id']}"):
                if not (promised_spanish(file) and audio_verdict(file.get("mediaInfo")) == "none"):
                    continue
                episodes = arr.call("GET", f"/episode?episodeFileId={file['id']}")
                ids = [e["id"] for e in episodes]

                def history(s=series, ids=ids):
                    return [h for h in arr.call("GET", f"/history/series?seriesId={s['id']}")
                            if h.get("episodeId") in ids]
                yield file, f"{series['title']} {file.get('relativePath', '')}", \
                    {"name": "EpisodeSearch", "episodeIds": ids}, history


def fix(arr, file, label, command, history, failed_grabs):
    grab = grab_for_import(history())
    if not grab:
        log(f"  {arr.name}: no grab in history for {label} (manual import?), leaving it")
        return
    if grab["id"] not in failed_grabs:  # season packs: one grab covers many files
        try:
            arr.call("POST", f"/history/failed/{grab['id']}")
        except urllib.error.HTTPError as e:
            log(f"  {arr.name}: couldn't mark grab {grab['id']} failed ({e.code}), leaving {label}")
            return
        failed_grabs.add(grab["id"])
    path = "/moviefile" if arr.name == "radarr" else "/episodefile"
    arr.call("DELETE", f"{path}/{file['id']}")
    arr.call("POST", "/command", command)
    log(f"  {arr.name}: blocklisted {grab.get('sourceTitle')}, deleted the file, searching again")


def local_path(path):
    """Radarr/Sonarr paths are /data/...; on the host (--once) they live under the repo's data/."""
    if os.path.exists(path) or not path.startswith("/data/"):
        return path
    return str(ROOT / path.lstrip("/"))


def has_latino_track(path):
    """True/False from the file's audio streams, or None if ffprobe couldn't read it."""
    try:
        out = subprocess.run(
            ["ffprobe", "-v", "error", "-select_streams", "a",
             "-show_entries", "stream_tags=language,title", "-of", "json", local_path(path)],
            capture_output=True, text=True, timeout=120, check=True).stdout
    except (subprocess.SubprocessError, OSError):
        return None
    for stream in json.loads(out).get("streams", []):
        tags = {k.lower(): v for k, v in (stream.get("tags") or {}).items()}
        lang, title = tags.get("language", ""), tags.get("title", "")
        spanish = lang.lower() in SPANISH_CODES or lang.lower().startswith("es-") or SPANISH_TITLE.search(title)
        if LATINO_LANG.match(lang) or (spanish or lang.lower() in UNKNOWN_CODES) and LATINO_TITLE.search(title):
            return True
    return False


def latino_candidates(arr):
    """Yields (file_id, path, label, unmonitor) for monitored files whose name didn't match ES Latino."""
    named_latino = lambda f: any(cf["name"] == "ES Latino" for cf in f.get("customFormats") or [])
    if arr.name == "radarr":
        for movie in arr.call("GET", "/movie"):
            file = movie.get("movieFile")
            if movie.get("monitored") and file and not named_latino(file):
                yield file["id"], file["path"], f"{movie['title']} ({movie.get('year')})", \
                    lambda m=movie: arr.call("PUT", "/movie/editor", {"movieIds": [m["id"]], "monitored": False})
    else:
        for series in arr.call("GET", "/series"):
            if not (series.get("statistics") or {}).get("episodeFileCount"):
                continue
            monitored = {}
            for ep in arr.call("GET", f"/episode?seriesId={series['id']}"):
                if ep.get("monitored") and ep.get("episodeFileId"):
                    monitored.setdefault(ep["episodeFileId"], []).append(ep["id"])
            for file in arr.call("GET", f"/episodefile?seriesId={series['id']}"):
                ids = monitored.get(file["id"])
                if ids and not named_latino(file):
                    yield file["id"], file["path"], f"{series['title']} {file.get('relativePath', '')}", \
                        lambda ids=ids: arr.call("PUT", "/episode/monitor", {"episodeIds": ids, "monitored": False})


def check_latino(arr, do_fix, probed):
    if not shutil.which("ffprobe"):
        if ("ffprobe", None) not in probed:
            log("ffprobe not found: skipping the Latino-track check")
            probed.add(("ffprobe", None))
        return
    for file_id, path, label, unmonitor in latino_candidates(arr):
        if (arr.name, file_id) in probed:  # each file is probed once; a new import gets a new id
            continue
        probed.add((arr.name, file_id))
        if has_latino_track(path):
            if do_fix:
                unmonitor()
                log(f"{arr.name}: {label} already has a Latino track, unmonitored (no more upgrades)")
            else:
                log(f"{arr.name}: {label} already has a Latino track (report only)")


def run_once(apps, do_fix, reported, probed):
    """Returns False if an app couldn't be reached."""
    ok = True
    for arr in apps:
        failed_grabs = set()
        try:
            check_latino(arr, do_fix, probed)
            for file, label, command, history in suspects(arr):
                key = (arr.name, file["id"])
                if key not in reported:
                    log(f"{arr.name}: no Spanish audio in {label} "
                        f"(tracks: {file['mediaInfo'].get('audioLanguages')}, "
                        f"release: {file.get('sceneName') or file.get('relativePath')})")
                if do_fix:
                    fix(arr, file, label, command, history, failed_grabs)
                elif key not in reported:
                    log("  report only (AUDIO_CHECK_FIX is not true)")
                reported.add(key)
        except (urllib.error.URLError, OSError) as e:
            log(f"{arr.name}: unreachable ({e}), will retry")
            ok = False
    return ok


def load_env_file():
    for line in (ROOT / ".env").read_text().splitlines():
        if "=" in line and not line.lstrip().startswith("#"):
            k, v = line.split("=", 1)
            os.environ.setdefault(k.strip(), v.strip())


def main():
    once, dry_run = "--once" in sys.argv, "--dry-run" in sys.argv
    if once:  # on the host
        load_env_file()
        default_host = "localhost"
    else:     # inside the compose network
        default_host = None
    apps = [
        Arr("radarr", os.environ.get("RADARR_URL", f"http://{default_host or 'radarr'}:7878"),
            os.environ["RADARR_API_KEY"]),
        Arr("sonarr", os.environ.get("SONARR_URL", f"http://{default_host or 'sonarr'}:8989"),
            os.environ["SONARR_API_KEY"]),
    ]
    do_fix = os.environ.get("AUDIO_CHECK_FIX", "true").lower() == "true" and not dry_run
    interval = int(os.environ.get("AUDIO_CHECK_INTERVAL", "1800"))
    reported, probed = set(), set()
    log(f"audio check: fix={'on' if do_fix else 'off'}" + ("" if once else f", every {interval}s"))
    while True:
        ok = run_once(apps, do_fix, reported, probed)
        if once:
            return
        time.sleep(interval if ok else min(60, interval))  # apps still starting: retry soon


if __name__ == "__main__":
    main()
