#!/bin/bash
set -eo pipefail

# ============================================================================
# Cadence — CD ripper add-on (stage 1: local rips)
# Rips to FLAC on this Pi with cyanrip (AccurateRip verified), tagged against a
# MusicBrainz release you confirm, cover art embedded. Network transfer to the
# LMS library comes in a later stage.
#   bash cadence-ripper.sh
# Additive: adds cadence-ripper.service (localhost:8081) + the cadence-rip CLI.
# Safe to re-run: keeps an already-measured drive offset.
# ============================================================================

USER_HOME=$(eval echo "~$USER")
APP_DIR="$USER_HOME/cadence"
CONF="/etc/cadence-ripper.conf"
PY="/usr/bin/python3"

echo ""
echo "💿 Cadence ripper add-on"
echo "------------------------"

sudo apt update

# --- cyanrip ----------------------------------------------------------------
# (capture first, test after: piping into `grep -q` under pipefail gives a false
#  "not found", because grep exits early and apt-cache dies of a broken pipe)
CAND="$(apt-cache policy cyanrip 2>/dev/null | sed -n 's/^ *Candidate: *//p')"
if [ -z "$CAND" ] || [ "$CAND" = "(none)" ]; then
  echo ""
  echo "❌ cyanrip isn't available from apt on this OS release."
  echo "   ($(. /etc/os-release; echo "$PRETTY_NAME")) — nothing has been changed."
  exit 1
fi
sudo apt install -y cyanrip eject libdiscid0 flac

# --- Python modules: apt first, private venv as fallback --------------------
sudo apt install -y python3-musicbrainzngs 2>/dev/null || true
sudo apt install -y python3-discid 2>/dev/null || true
if ! python3 -c 'import discid, musicbrainzngs' 2>/dev/null; then
  echo "Python modules not all available via apt — using a private venv."
  sudo apt install -y python3-venv
  sudo python3 -m venv --system-site-packages /opt/cadence-ripper
  sudo /opt/cadence-ripper/bin/pip install --quiet discid musicbrainzngs
  PY="/opt/cadence-ripper/bin/python3"
fi
"$PY" -c 'import discid, musicbrainzngs' || { echo "❌ Python modules failed to install"; exit 1; }

# --- Drive ------------------------------------------------------------------
sudo usermod -aG cdrom "$USER"
shopt -s nullglob; DRIVES=( /dev/sr* ); shopt -u nullglob
if [ -n "${CADENCE_RIP_DRIVE:-}" ]; then
  DEV="$CADENCE_RIP_DRIVE"                 # chosen already by cadence-install.sh
elif [ "${#DRIVES[@]}" -eq 0 ]; then
  echo ""
  echo "⚠️  No optical drive found (/dev/sr*). Plug the USB drive in and re-run."
  exit 1
elif [ "${#DRIVES[@]}" -eq 1 ]; then
  DEV="${DRIVES[0]}"
else
  echo "Drives found:"; for i in "${!DRIVES[@]}"; do echo "  $((i+1))) ${DRIVES[$i]}"; done
  read -p "Use which? [1]: " n; DEV="${DRIVES[$(( ${n:-1} - 1 ))]}"
fi
SYS="/sys/block/$(basename "$DEV")/device"
MODEL="$(cat "$SYS/vendor" "$SYS/model" 2>/dev/null | xargs || true)"
echo "Using drive: $DEV  ${MODEL}"

# --- Output folder ----------------------------------------------------------
OLD_OUT=""
[ -f "$CONF" ] && OLD_OUT="$(sed -n 's/^RIP_DIR=//p' "$CONF")"
DEFAULT_OUT="${OLD_OUT:-$USER_HOME/cadence-rips}"
if [ -n "${CADENCE_RIP_DIR:-}" ]; then
  OUT="$CADENCE_RIP_DIR"
else
  read -p "Rip to folder [$DEFAULT_OUT]: " OUT
fi
OUT="${OUT:-$DEFAULT_OUT}"
mkdir -p "$OUT"

# --- Install the service + CLI ------------------------------------------------
mkdir -p "$APP_DIR"
cat > "$APP_DIR/cadence_ripper.py" <<'PYEOF'
#!/usr/bin/env python3
"""
Cadence ripper service — owns the CD drive, looks up MusicBrainz, runs cyanrip.

Localhost JSON API (default 127.0.0.1:8081):
  GET  /status   state, disc, matches, progress, result, error, log tail
  POST /start    {"release_id": "<mbid>"}   rip against a chosen release
                 {"unknown": true}          rip with no MusicBrainz match
  POST /cancel   stop a rip in progress
  POST /eject    eject the disc
  POST /lookup   re-run the lookup for the disc in the drive
  GET  /history  recent rips in RIP_DIR, newest first, with AccurateRip verdicts
  GET  /cover?dir=<album folder, relative to RIP_DIR>   embedded front cover
  POST /covers   find and embed covers for past rips that have none (background)

States: idle -> lookup -> matches | notfound -> ripping -> done | stopped | error
"""
import os, re, json, time, fcntl, threading, subprocess, glob, struct, shutil
import urllib.request, urllib.error
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import urlparse, parse_qs
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DEVICE     = os.environ.get('RIP_DEVICE', '/dev/sr0')
RIP_DIR    = os.environ.get('RIP_DIR', os.path.expanduser('~/cadence-rips'))
PORT       = int(os.environ.get('RIP_PORT', '8081'))
BIND       = os.environ.get('RIP_BIND', '127.0.0.1')   # 0.0.0.0 if the player is another Pi
OFFSET     = os.environ.get('RIP_OFFSET', '').strip()
DIR_S      = os.environ.get('RIP_DIR_SCHEME', '{album_artist}/{album}')
FILE_S     = os.environ.get('RIP_FILE_SCHEME',
                            '{if #totaldiscs# > #1#|disc|.}{track}. {artist} - {title}')
COVER_MAX  = os.environ.get('RIP_COVER_SIZE', '1200')
CAA        = os.environ.get('RIP_CAA_URL', 'https://coverartarchive.org').rstrip('/')
REPLAYGAIN = os.environ.get('RIP_REPLAYGAIN', '1') == '1'
EJECT_DONE = os.environ.get('RIP_EJECT_WHEN_DONE', '1') == '1'
CONTACT    = os.environ.get('RIP_CONTACT', 'cadence-appliance')

CDROM_DRIVE_STATUS = 0x5326
CDSL_CURRENT       = 0x7fffffff
CDS_DISC_OK        = 4
UUID_RE = re.compile(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')

S = {'state': 'idle', 'disc': None, 'matches': [], 'exact': False, 'stub': None, 'release': None,
     'progress': None, 'result': None, 'error': None, 'stopped_at': None, 'log': [],
     'covers': None}
L = threading.Lock()
proc = None
cancelled = False


def log(msg):
    print(msg, flush=True)


def setS(**kw):
    with L:
        S.update(kw)


def snapshot():
    with L:
        return json.loads(json.dumps(S))


def drive_status():
    """CDROM ioctl: 4 = disc present & readable. -1 = no drive / can't open."""
    try:
        fd = os.open(DEVICE, os.O_RDONLY | os.O_NONBLOCK)
    except OSError:
        return -1
    try:
        return fcntl.ioctl(fd, CDROM_DRIVE_STATUS, CDSL_CURRENT)
    except OSError:
        return -1
    finally:
        os.close(fd)


# --------------------------------------------------------------------------
# Lookup
# --------------------------------------------------------------------------
def summarise(rel, did, lens=None):
    """Flatten a MusicBrainz release into what the picker needs to show."""
    media = rel.get('medium-list', []) or []
    pos = tc = fmt = None
    medium = None
    for m in media:
        if any(d.get('id') == did for d in (m.get('disc-list') or [])):
            pos, tc, fmt, medium = m.get('position'), m.get('track-count'), m.get('format'), m
            break
    if medium is None and len(media) == 1:
        medium = media[0]
    album_artist = rel.get('artist-credit-phrase')
    tracklist = []
    for i, t in enumerate((medium or {}).get('track-list') or []):
        rec = t.get('recording') or {}
        sectors = (lens[i] if lens and i < len(lens)
                   else int(int(t.get('length') or rec.get('length') or 0) * 75 / 1000))
        tracklist.append({'n': i + 1,
                          'title': t.get('title') or rec.get('title') or f'Track {i + 1}',
                          'artist': t.get('artist-credit-phrase') or rec.get('artist-credit-phrase') or album_artist,
                          'sectors': sectors})
    li = [x for x in (rel.get('label-info-list') or []) if x]
    label = next((x['label'].get('name') for x in li if x.get('label')), None)
    catno = next((x.get('catalog-number') for x in li if x.get('catalog-number')), None)
    rg = rel.get('release-group') or {}
    return {
        'id': rel['id'],
        'rgid': rg.get('id'),
        'title': rel.get('title'),
        'artist': rel.get('artist-credit-phrase'),
        'date': rel.get('date'),
        'country': rel.get('country'),
        'label': label, 'catno': catno,
        'barcode': rel.get('barcode') or None,
        'disambiguation': rel.get('disambiguation') or None,
        'type': rg.get('primary-type') or rg.get('type'),
        'disc': int(pos) if pos else None,
        'discs': int(rel.get('medium-count') or len(media) or 1),
        'tracks': int(tc) if tc else None,
        'format': fmt,
        'cover': f"https://coverartarchive.org/release/{rel['id']}/front-250",
        'tracklist': tracklist,
    }


# --------------------------------------------------------------------------
# Cover art: this pressing first, then any pressing of the same album
# --------------------------------------------------------------------------
UA = {'User-Agent': 'Cadence/0.2 (cadence-appliance)'}
_cover_cache = {}


def _caa_front(kind, mbid):
    """Front image URL from the Cover Art Archive JSON API, or None."""
    try:
        req = urllib.request.Request(f'{CAA}/{kind}/{mbid}', headers=UA)
        with urllib.request.urlopen(req, timeout=6) as r:
            data = json.loads(r.read().decode('utf-8', 'replace'))
    except Exception:
        return None
    imgs = data.get('images') or []
    front = next((i for i in imgs if i.get('front')), None) or (imgs[0] if imgs else None)
    if not front:
        return None
    th = front.get('thumbnails') or {}
    for k in (COVER_MAX, '1200', 'large', '500'):
        if th.get(k):
            return th[k]
    return front.get('image')


def resolve_cover(release_id, rgid):
    """(url, source) where source is 'release' or 'album'; (None, None) if no art."""
    key = (release_id, rgid)
    if key not in _cover_cache:
        url, src = (_caa_front('release', release_id), 'release') if release_id else (None, None)
        if not url and rgid:
            url, src = _caa_front('release-group', rgid), 'album'
        _cover_cache[key] = (url, src) if url else (None, None)
    return _cover_cache[key]


def download_cover(url, dest):
    """Fetch an image to dest; True only if it really is a JPEG or PNG."""
    try:
        req = urllib.request.Request(url, headers=UA)
        with urllib.request.urlopen(req, timeout=15) as r:
            data = r.read(12_000_000)
    except Exception as e:
        log(f'cover download failed: {e}')
        return False
    if not (data[:3] == b'\xff\xd8\xff' or data[:8] == b'\x89PNG\r\n\x1a\n'):
        log('cover download was not an image')
        return False
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    with open(dest, 'wb') as f:
        f.write(data)
    return True


def lookup():
    setS(state='lookup', disc=None, matches=[], exact=False, stub=None, release=None,
         progress=None, result=None, error=None, stopped_at=None)
    try:
        import discid
        import musicbrainzngs as mb
    except ImportError as e:
        return setS(state='error', error=f'missing Python module: {e.name}')
    try:
        d = discid.read(DEVICE)
    except Exception as e:
        return setS(state='error', error=f'could not read disc TOC: {e}')
    try:
        lens = [int(t.sectors) for t in d.tracks]
    except Exception:
        lens = []
    disc = {'id': d.id, 'tracks': d.last_track_num - d.first_track_num + 1,
            'lens': lens, 'toc': d.toc_string, 'submit_url': d.submission_url}
    setS(disc=disc)
    log(f'disc {d.id} ({disc["tracks"]} tracks) — looking up')

    mb.set_useragent('Cadence', '0.1', CONTACT)
    try:
        r = mb.get_releases_by_discid(
            d.id, includes=['artists', 'labels', 'release-groups', 'recordings', 'artist-credits'],
            toc=d.toc_string, cdstubs=True)
    except mb.ResponseError as e:
        if getattr(getattr(e, 'cause', None), 'code', None) == 404:
            log('not on MusicBrainz')
            return setS(state='notfound')
        return setS(state='error', error=f'MusicBrainz error: {e}')
    except Exception as e:
        return setS(state='error', error=f'MusicBrainz lookup failed: {e}')

    exact = 'disc' in r
    rels = (r.get('disc') or {}).get('release-list') or r.get('release-list') or []
    if rels:
        ms = [summarise(x, d.id, disc['lens']) for x in rels]
        with ThreadPoolExecutor(max_workers=4) as ex:
            found = list(ex.map(lambda m: resolve_cover(m['id'], m.get('rgid')), ms[:8]))
        for m, (url, src) in zip(ms, found + [(None, None)] * (len(ms) - len(found))):
            m['cover'], m['cover_source'] = url, src
        log(f'{len(ms)} {"exact" if exact else "fuzzy (TOC)"} match(es)')
        return setS(state='matches', matches=ms, exact=exact)
    if 'cdstub' in r:
        cs = r['cdstub']
        return setS(state='notfound',
                    stub={'title': cs.get('title'), 'artist': cs.get('artist')})
    setS(state='notfound')


# --------------------------------------------------------------------------
# Rip
# --------------------------------------------------------------------------
# cyanrip prints e.g. "Ripping and encoding track 1, progress - 33.48%, ETA - 30m"
# (percentage is per track; ETA is for the whole disc)
PROG_RE  = re.compile(r'track\s+(\d+)(?:\s+of\s+(\d+))?.*?progress\s*-\s*(\d{1,3}(?:\.\d+)?)\s*%', re.I)
ETA_RE   = re.compile(r'ETA\s*-\s*([0-9hms: ]+?)\s*$', re.I)


def overall_pct(track, pct):
    """Whole-disc percentage, weighted by real track lengths from the TOC."""
    disc = S.get('disc') or {}
    lens, n = disc.get('lens') or [], disc.get('tracks') or 0
    if not track:
        return 0.0
    if len(lens) >= track:
        total = sum(lens) or 1
        return round(100.0 * (sum(lens[:track - 1]) + lens[track - 1] * pct / 100.0) / total, 1)
    return round(100.0 * ((track - 1) + pct / 100.0) / n, 1) if n else 0.0


def on_line(line):
    m = PROG_RE.search(line)
    with L:
        if not m:                             # real messages only — progress spam
            S['log'] = (S['log'] + [line])[-40:]   # would bury any error text
            return
        p = S['progress'] or {}
        p['track'] = int(m.group(1))
        if m.group(2):
            p['of'] = int(m.group(2))
        p['pct'] = min(100.0, float(m.group(3)))
        e = ETA_RE.search(line)
        p['eta'] = e.group(1).strip() if e else p.get('eta')
        p['line'] = line
        S['progress'] = p
    with L:
        S['progress']['overall'] = overall_pct(p['track'], p['pct'])


def accuraterip_summary(logfile):
    """Read cyanrip's per-track AccurateRip blocks from the rip log.

    cyanrip logs, per track:
        Accurip:       disc found in database (max confidence: 78)
          Accurip v1:  CAAA518D (accurately ripped, confidence 4)
          Accurip v2:  D04E4CD7 (accurately ripped, confidence 78)
    A track counts as verified if either v1 or v2 says "accurately ripped".
    Returns (summary text, all_accurate: True/False/None if not in database).
    """
    try:
        with open(logfile, encoding='utf-8', errors='replace') as f:
            lines = f.read().splitlines()
    except OSError:
        return None, None
    blocks, cur = [], None
    for ln in lines:
        t = ln.strip()
        if re.match(r'Accurip:\s', t):                 # per-track block header
            cur = {'ok': False, 'conf': 0}
            blocks.append(cur)
        elif cur is not None and re.match(r'Accurip v[12]:', t):
            m = re.search(r'accurately ripped,\s*confidence\s*(\d+)', t, re.I)
            if m:
                cur['ok'] = True
                cur['conf'] = max(cur['conf'], int(m.group(1)))
    if not blocks:
        head = next((ln.strip() for ln in lines if re.match(r'\s*AccurateRip:', ln)), '')
        if 'not' in head.lower():
            return 'disc not in the AccurateRip database', None
        return None, None
    ok = [b for b in blocks if b['ok']]
    text = f'{len(ok)}/{len(blocks)} tracks accurately ripped'
    if ok:
        lo, hi = min(b['conf'] for b in ok), max(b['conf'] for b in ok)
        text += f' (confidence {lo})' if lo == hi else f' (confidence {lo}\u2013{hi})'
    return text, len(ok) == len(blocks)


def rip(release_id=None, unknown=False):
    global proc, cancelled
    cancelled = False
    rel = None if unknown else next((m for m in S.get('matches') or [] if m['id'] == release_id), None)
    setS(release=({k: rel.get(k) for k in ('id', 'title', 'artist', 'cover', 'cover_source', 'tracklist')} if rel else None))
    if not re.match(r'^[+-]?\d+$', OFFSET):
        return setS(state='error', error='drive read offset not set (RIP_OFFSET in /etc/cadence-ripper.conf)')
    os.makedirs(RIP_DIR, exist_ok=True)
    cmd = ['cyanrip', '-d', DEVICE, '-s', OFFSET, '-o', 'flac', '-D', DIR_S, '-F', FILE_S]
    cover_file = None
    if unknown:
        cmd += ['-N', '-a', 'album_artist=Unknown Artist']
    else:
        cmd += ['-R', release_id]
        cover_url = (rel or {}).get('cover')
        cover_file = os.path.join(RIP_DIR, '.covers', f'{release_id}.img')
        if os.path.exists(cover_file):
            os.remove(cover_file)
        if cover_url and download_cover(cover_url, cover_file):
            cmd += ['-C', f'Front={cover_file}']   # cyanrip embeds + copies it; post_rip_covers() checks
        else:
            cover_file = None
            cmd.append('-U')                        # nothing to find: skip cyanrip's own lookup
    if not REPLAYGAIN:
        cmd.append('-K')
    if EJECT_DONE:
        cmd.append('-Q')                      # cyanrip ejects only on success
    tracks = (S.get('disc') or {}).get('tracks')
    setS(state='ripping', result=None, error=None, log=[],
         progress={'track': 0, 'of': tracks, 'pct': 0, 'line': 'starting…'})
    log('rip: ' + ' '.join(cmd))
    started = time.time()
    try:
        proc = subprocess.Popen(cmd, cwd=RIP_DIR, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, bufsize=0)
    except FileNotFoundError:
        return setS(state='error', error='cyanrip is not installed')

    buf = b''
    while True:
        chunk = proc.stdout.read(256)
        if not chunk:
            break
        buf += chunk
        parts = re.split(rb'[\r\n]', buf)
        buf = parts.pop()
        for p in parts:
            line = p.decode('utf-8', 'replace').strip()
            if line:
                on_line(line)
    rc = proc.wait()
    proc = None
    secs = int(time.time() - started)

    if rc != 0 and cancelled:
        at = (snapshot().get('progress') or {}).get('track') or 1
        log(f'rip stopped by user during track {at}')
        return setS(state='stopped', stopped_at=at, progress=None)
    if rc != 0:
        tail = snapshot()['log'][-6:]
        log(f'rip failed rc={rc}')
        return setS(state='error', error=f'cyanrip exited {rc}: ' + ' / '.join(tail))

    logs = [f for f in glob.glob(os.path.join(RIP_DIR, '**', '*.log'), recursive=True)
            if os.path.getmtime(f) >= started - 5]
    logfile = max(logs, key=os.path.getmtime) if logs else None
    folder = os.path.dirname(logfile) if logfile else RIP_DIR
    ar, accurate = accuraterip_summary(logfile) if logfile else (None, None)
    flacs = len(glob.glob(os.path.join(glob.escape(folder), '**', '*.flac'), recursive=True))
    post_rip_covers(folder, cover_file if not unknown else None)
    log(f'rip done in {secs}s -> {folder} ({flacs} flac) AR: {ar}')
    setS(state='done', result={'dir': folder, 'log': logfile, 'files': flacs,
                               'accuraterip': ar, 'accurate': accurate, 'seconds': secs},
         progress=None)


# --------------------------------------------------------------------------
# Recent rips + covers
# --------------------------------------------------------------------------
_hist_cache = {}


def history(limit=40):
    root = os.path.realpath(RIP_DIR)
    logs = glob.glob(os.path.join(glob.escape(root), '**', '*.log'), recursive=True)
    items = []
    for lf in logs:
        try:
            mt = os.path.getmtime(lf)
        except OSError:
            continue
        key = (lf, mt)
        if key not in _hist_cache:
            folder = os.path.dirname(lf)
            rel = os.path.relpath(folder, root)
            parts = rel.split(os.sep)
            ar, ok = accuraterip_summary(lf)
            _hist_cache[key] = {
                'dir': rel, 'title': parts[-1], 'artist': parts[-2] if len(parts) > 1 else '',
                'files': len(glob.glob(os.path.join(glob.escape(folder), '**', '*.flac'), recursive=True)),
                'when': int(mt), 'accuraterip': ar, 'accurate': ok}
        items.append(dict(_hist_cache[key], has_cover=is_embedded(os.path.join(root, _hist_cache[key]['dir']))))
    items.sort(key=lambda x: x['when'], reverse=True)
    return items[:limit]


def flac_picture(path):
    """Return (mime, bytes) of the front cover embedded in a FLAC file, if any."""
    try:
        with open(path, 'rb') as f:
            if f.read(4) != b'fLaC':
                return None
            best = None
            while True:
                hdr = f.read(4)
                if len(hdr) < 4:
                    break
                last, btype = hdr[0] & 0x80, hdr[0] & 0x7F
                size = int.from_bytes(hdr[1:4], 'big')
                if btype == 6:
                    b = f.read(size)
                    ptype, ml = struct.unpack('>II', b[:8])
                    mime = b[8:8 + ml].decode('ascii', 'replace')
                    o = 8 + ml
                    dl = struct.unpack('>I', b[o:o + 4])[0]
                    o += 4 + dl + 16
                    n = struct.unpack('>I', b[o:o + 4])[0]
                    pic = (mime or 'image/jpeg', b[o + 4:o + 4 + n])
                    if ptype == 3:
                        return pic
                    best = best or pic
                else:
                    f.seek(size, 1)
                if last:
                    break
            return best
    except (OSError, struct.error):
        return None


def cover_for(rel):
    root = os.path.realpath(RIP_DIR)
    folder = os.path.realpath(os.path.join(root, rel or ''))
    if not folder.startswith(root + os.sep):
        return None
    for name in ('cover.jpg', 'folder.jpg', 'Cover.jpg', 'front.jpg'):
        fp = os.path.join(folder, name)
        if os.path.isfile(fp):
            with open(fp, 'rb') as f:
                return 'image/jpeg', f.read()
    for fp in sorted(glob.glob(os.path.join(glob.escape(folder), '**', '*.flac'), recursive=True)):
        pic = flac_picture(fp)
        if pic:
            return pic
    return None


def local_cover(folder):
    """An album image already in the folder (ours, or cyanrip's Front copy), if any."""
    for name in ('cover.jpg', 'cover.png', 'Front.jpg', 'Front.jpeg', 'Front.png', 'front.jpg', 'folder.jpg'):
        fp = os.path.join(folder, name)
        if os.path.isfile(fp) and os.path.getsize(fp) > 0:
            return fp
    return None


def is_embedded(folder):
    """True when the album's first FLAC carries a picture (what LMS and other players read)."""
    flacs = sorted(glob.glob(os.path.join(glob.escape(folder), '**', '*.flac'), recursive=True))
    return bool(flacs) and flac_picture(flacs[0]) is not None


def post_rip_covers(folder, downloaded=None):
    """Don't trust the encoder: make sure every track has the cover and the folder has cover.jpg."""
    img = local_cover(folder) or (downloaded if downloaded and os.path.isfile(downloaded) else None)
    if img and not os.path.exists(os.path.join(folder, 'cover.jpg')):
        with open(img, 'rb') as f:
            head = f.read(3)
        if head == b'\xff\xd8\xff':
            shutil.copyfile(img, os.path.join(folder, 'cover.jpg'))
    if img:
        n = embed_cover(folder, img)
        if n:
            log(f'embedded cover into {n} track(s) that were missing it')
    ensure_folder_cover(folder)


def ensure_folder_cover(folder):
    """Give an album folder a cover.jpg from cyanrip's Front copy or the embedded art."""
    dest = os.path.join(folder, 'cover.jpg')
    if os.path.exists(dest):
        return True
    for name in ('Front.jpg', 'Front.jpeg', 'Front.png', 'front.jpg'):
        src = os.path.join(folder, name)
        if os.path.isfile(src):
            shutil.copyfile(src, dest if name.endswith(('jpg', 'jpeg')) else os.path.join(folder, 'cover.png'))
            return True
    flacs = sorted(glob.glob(os.path.join(glob.escape(folder), '**', '*.flac'), recursive=True))
    pic = flac_picture(flacs[0]) if flacs else None
    if pic:
        with open(dest if 'png' not in pic[0] else os.path.join(folder, 'cover.png'), 'wb') as f:
            f.write(pic[1])
        return True
    return False


def flac_tags(path):
    """Vorbis comments of a FLAC file as an upper-case-keyed dict."""
    tags = {}
    try:
        with open(path, 'rb') as f:
            if f.read(4) != b'fLaC':
                return tags
            while True:
                hdr = f.read(4)
                if len(hdr) < 4:
                    break
                last, btype, size = hdr[0] & 0x80, hdr[0] & 0x7F, int.from_bytes(hdr[1:4], 'big')
                if btype == 4:
                    b = f.read(size)
                    o = 4 + struct.unpack('<I', b[:4])[0]
                    n = struct.unpack('<I', b[o:o + 4])[0]
                    o += 4
                    for _ in range(n):
                        ln = struct.unpack('<I', b[o:o + 4])[0]
                        o += 4
                        k, _, v = b[o:o + ln].decode('utf-8', 'replace').partition('=')
                        tags.setdefault(k.upper(), v)
                        o += ln
                    break
                f.seek(size, 1)
                if last:
                    break
    except (OSError, struct.error):
        pass
    return tags


def find_album_ids(tags):
    """(release_id, release_group_id) from tags, else a MusicBrainz search by artist + album."""
    rid = tags.get('MUSICBRAINZ_ALBUMID') or tags.get('MUSICBRAINZ ALBUM ID')
    rgid = tags.get('MUSICBRAINZ_RELEASEGROUPID') or tags.get('MUSICBRAINZ RELEASE GROUP ID')
    if rid or rgid:
        return rid, rgid
    album = tags.get('ALBUM')
    artist = tags.get('ALBUMARTIST') or tags.get('ALBUM_ARTIST') or tags.get('ALBUM ARTIST') or tags.get('ARTIST')
    if not album:
        return None, None
    try:
        import musicbrainzngs as mb
        mb.set_useragent('Cadence', '0.2', CONTACT)
        r = mb.search_release_groups(releasegroup=album, artist=artist or '', limit=5)
        for g in r.get('release-group-list') or []:
            if int(g.get('ext:score', 0)) >= 90:
                return None, g['id']
    except Exception as e:
        log(f'MusicBrainz search failed: {e}')
    return None, None


def embed_cover(folder, img):
    """Embed img as the front cover in every FLAC in folder (needs metaflac)."""
    if not shutil.which('metaflac'):
        return 0
    n = 0
    for fp in sorted(glob.glob(os.path.join(glob.escape(folder), '**', '*.flac'), recursive=True)):
        if flac_picture(fp):
            continue
        if subprocess.run(['metaflac', f'--import-picture-from={img}', fp],
                          capture_output=True).returncode == 0:
            n += 1
    return n


def fix_covers():
    """Background job: covers for past rips that have none."""
    todo = [h for h in history(limit=500) if not h.get('has_cover')]
    setS(covers={'running': True, 'total': len(todo), 'done': 0, 'found': 0})
    root = os.path.realpath(RIP_DIR)
    found = 0
    for i, h in enumerate(todo):
        folder = os.path.join(root, h['dir'])
        img, src = local_cover(folder), 'folder'
        if not img:
            flacs = sorted(glob.glob(os.path.join(glob.escape(folder), '**', '*.flac'), recursive=True))
            rid, rgid = find_album_ids(flac_tags(flacs[0]) if flacs else {})
            url, src = resolve_cover(rid, rgid) if (rid or rgid) else (None, None)
            img = os.path.join(folder, 'cover.jpg')
            if not (url and download_cover(url, img)):
                img = None
        if img and embed_cover(folder, img):
            post_rip_covers(folder, img)
            found += 1
            log(f'cover added: {h["dir"]} (from {src})')
        elif img and not shutil.which('metaflac'):
            log('metaflac is missing: sudo apt install flac')
        else:
            log(f'no cover found: {h["dir"]}')
        setS(covers={'running': True, 'total': len(todo), 'done': i + 1, 'found': found})
    setS(covers={'running': False, 'total': len(todo), 'done': len(todo), 'found': found})


# --------------------------------------------------------------------------
# Drive poller
# --------------------------------------------------------------------------
def poller():
    while True:
        st = S['state']
        if st not in ('ripping', 'lookup'):
            ds = drive_status()
            if ds == CDS_DISC_OK and st == 'idle':
                setS(state='lookup')          # claim it before the thread starts
                threading.Thread(target=lookup, daemon=True).start()
            elif ds != CDS_DISC_OK and st != 'idle':
                # disc removed: back to idle, but keep the last result (and its release) visible
                setS(state='idle', disc=None, matches=[], exact=False, stub=None,
                     progress=None, error=None, stopped_at=None)
        time.sleep(2)


# --------------------------------------------------------------------------
# HTTP API
# --------------------------------------------------------------------------
class H(BaseHTTPRequestHandler):
    def _json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self.wfile.write(body)

    def _body(self):
        n = int(self.headers.get('Content-Length') or 0)
        try:
            return json.loads(self.rfile.read(n) or b'{}')
        except ValueError:
            return {}

    def do_GET(self):
        u = urlparse(self.path)
        if u.path in ('/', '/status'):
            return self._json(200, snapshot())
        if u.path == '/history':
            return self._json(200, {'items': history(), 'dir': RIP_DIR})
        if u.path == '/cover':
            pic = cover_for((parse_qs(u.query).get('dir') or [''])[0])
            if not pic:
                return self._json(404, {'error': 'no cover'})
            mime, data = pic
            self.send_response(200)
            self.send_header('Content-Type', mime)
            self.send_header('Content-Length', str(len(data)))
            self.send_header('Cache-Control', 'max-age=3600')
            self.end_headers()
            self.wfile.write(data)
            return
        self._json(404, {'error': 'not found'})

    def do_POST(self):
        p = self.path.split('?')[0]
        st = S['state']
        if p == '/start':
            b = self._body()
            if st not in ('matches', 'notfound', 'done', 'error', 'stopped') or not S.get('disc'):
                return self._json(409, {'error': f'cannot start from state {st}'})
            if b.get('unknown'):
                threading.Thread(target=rip, kwargs={'unknown': True}, daemon=True).start()
                return self._json(202, {'ok': True})
            rid = str(b.get('release_id', '')).lower()
            if not UUID_RE.match(rid):
                return self._json(400, {'error': 'release_id must be a MusicBrainz UUID'})
            threading.Thread(target=rip, kwargs={'release_id': rid}, daemon=True).start()
            return self._json(202, {'ok': True})
        if p == '/cancel':
            global cancelled
            if proc:
                cancelled = True
                proc.terminate()
                return self._json(200, {'ok': True})
            return self._json(409, {'error': 'nothing ripping'})
        if p == '/eject':
            if st == 'ripping':
                return self._json(409, {'error': 'rip in progress'})
            subprocess.run(['eject', DEVICE], check=False)
            return self._json(200, {'ok': True})
        if p == '/covers':
            if (S.get('covers') or {}).get('running'):
                return self._json(409, {'error': 'already finding covers'})
            threading.Thread(target=fix_covers, daemon=True).start()
            return self._json(202, {'ok': True})
        if p == '/lookup':
            if st in ('ripping', 'lookup'):
                return self._json(409, {'error': f'busy ({st})'})
            setS(state='lookup')
            threading.Thread(target=lookup, daemon=True).start()
            return self._json(202, {'ok': True})
        self._json(404, {'error': 'not found'})

    def log_message(self, *a):
        pass


if __name__ == '__main__':
    log(f'cadence-ripper: device {DEVICE}, offset {OFFSET or "UNSET"}, output {RIP_DIR}, port {PORT}')
    threading.Thread(target=poller, daemon=True).start()
    ThreadingHTTPServer((BIND, PORT), H).serve_forever()
PYEOF
sudo tee /usr/local/bin/cadence-rip >/dev/null <<'PYEOF'
#!/usr/bin/env python3
"""cadence-rip — drive the Cadence ripper from a terminal (for testing).
  cadence-rip              show state / matches
  cadence-rip start N      rip match number N      cadence-rip start unknown
  cadence-rip watch        live progress until done
  cadence-rip eject | cancel | lookup
  cadence-rip covers       find and embed covers for past rips that have none
"""
import sys, json, time, urllib.request, urllib.error, os

BASE = f"http://127.0.0.1:{os.environ.get('RIP_PORT', '8081')}"


def call(path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(BASE + path, data=data,
                                 method='POST' if data is not None else 'GET',
                                 headers={'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        return json.load(e)
    except OSError as e:
        sys.exit(f'ripper service not reachable ({e}) — systemctl status cadence-ripper')


def show(s):
    st = s['state']
    d = s.get('disc') or {}
    print(f"state: {st}" + (f"   disc {d['id']} · {d['tracks']} tracks" if d else ''))
    if st == 'matches':
        print('exact disc-ID match' if s.get('exact') else 'fuzzy match on TOC — check carefully')
        for i, m in enumerate(s['matches'], 1):
            disc = f" · disc {m['disc']}/{m['discs']}" if (m.get('discs') or 1) > 1 else ''
            meta = ' · '.join(str(x) for x in (m.get('date'), m.get('country'), m.get('label'),
                                                m.get('catno'), m.get('format')) if x)
            dis = f" ({m['disambiguation']})" if m.get('disambiguation') else ''
            print(f"  [{i}] {m['artist']} — {m['title']}{dis}{disc}\n      {meta}")
        print('\nrip with:  cadence-rip start <number>')
    elif st == 'notfound':
        stub = s.get('stub')
        print('not on MusicBrainz' + (f" (CD stub: {stub.get('artist')} — {stub.get('title')})" if stub else ''))
        print('rip anyway with generic tags:  cadence-rip start unknown')
        if d.get('submit_url'):
            print('add it to MusicBrainz:', d['submit_url'])
    elif st == 'ripping':
        p = s.get('progress') or {}
        eta = f" · ETA {p['eta']}" if p.get('eta') else ''
        print(f"track {p.get('track') or '?'} of {p.get('of') or '?'} · {p.get('pct', 0):.0f}%"
              f" · disc {p.get('overall', 0):.0f}%{eta}")
    elif st == 'stopped':
        rel = s.get('release') or {}
        print(f"stopped during track {s.get('stopped_at') or '?'}" + (f" of {rel.get('title')}" if rel else ''))
        print('rip again:  cadence-rip start 1   (or eject)')
    elif st == 'error':
        print('error:', s.get('error'))
    r = s.get('result')
    if r and st in ('done', 'idle'):
        print(f"last rip: {r['files']} FLAC in {r['seconds'] // 60}m{r['seconds'] % 60:02d}s\n"
              f"  {r['dir']}\n  AccurateRip: "
              + {True: '✔ ', False: '⚠ '}.get(r.get('accurate'), '')
              + (r.get('accuraterip') or 'no summary found'))


def main(a):
    cmd = a[0] if a else 'status'
    if cmd == 'status':
        return show(call('/status'))
    if cmd == 'start':
        if len(a) < 2:
            sys.exit('usage: cadence-rip start <number>|unknown')
        if a[1] == 'unknown':
            print(call('/start', {'unknown': True}))
        else:
            s = call('/status')
            try:
                m = s['matches'][int(a[1]) - 1]
            except (ValueError, IndexError, KeyError):
                sys.exit('no such match — run cadence-rip to list them')
            print(f"ripping: {m['artist']} — {m['title']}")
            print(call('/start', {'release_id': m['id']}))
        return main(['watch'])
    if cmd == 'watch':
        time.sleep(1)                       # let the rip thread claim the state
        while True:
            s = call('/status')
            if s['state'] not in ('ripping', 'lookup'):
                print()
                return show(s)
            p = s.get('progress') or {}
            eta = f"ETA {p['eta']}" if p.get('eta') else ''
            line = (f"\r{s['state']:8} track {p.get('track') or '?'}/{p.get('of') or '?'} "
                    f"{p.get('pct', 0):5.1f}%   disc {p.get('overall', 0):5.1f}%   {eta:12}")
            print(line, end='', flush=True)
            time.sleep(1)
    if cmd == 'covers':
        print(call('/covers', {}))
        while True:
            time.sleep(1)
            c = call('/status').get('covers') or {}
            print(f"\rfinding covers {c.get('done', 0)}/{c.get('total', 0)}  found {c.get('found', 0)}", end='', flush=True)
            if not c.get('running'):
                return print()
    if cmd in ('eject', 'cancel', 'lookup'):
        return print(call('/' + cmd, {}))
    sys.exit(__doc__)


if __name__ == '__main__':
    main(sys.argv[1:])
PYEOF
sudo sed -i "1s|.*|#!$PY|" /usr/local/bin/cadence-rip
sudo chmod +x /usr/local/bin/cadence-rip

# --- Drive read offset (before the service claims the drive) ---------------
OFFSET=""
[ -f "$CONF" ] && OFFSET="$(sed -n 's/^RIP_OFFSET=//p' "$CONF")"
# cadence-install.sh: a number = use it; "later" = leave for now (no disc needed during the install)
if [[ "${CADENCE_RIP_OFFSET:-}" =~ ^[+-]?[0-9]+$ ]]; then OFFSET="$CADENCE_RIP_OFFSET"; fi
if [ -n "$OFFSET" ]; then
  echo "✔ Drive offset set: $OFFSET"
elif [ "${CADENCE_RIP_OFFSET:-}" = "later" ]; then
  echo "ℹ️  Drive offset: to be measured later (run cadence-install.sh → Change settings → CD ripper)"
else
  sudo systemctl stop cadence-ripper 2>/dev/null || true
  echo ""
  echo "One-time drive setup: every drive reads slightly early or late, and a"
  echo "bit-perfect rip needs that offset. cyanrip can measure it using a common"
  echo "commercial CD that's in the AccurateRip database (a well-known album)."
  read -p "Insert the disc and press Enter (or type s to skip): " go
  if [ "$go" != "s" ]; then
    sleep 5
    echo "→ Measuring offset (a few minutes)…"
    sudo -H -u "$USER" -g cdrom cyanrip -d "$DEV" -f 2>&1 | tee /tmp/cadence-offset.txt || true
    GUESS="$(grep -oiE 'offset[^0-9+-]*[+-]?[0-9]+' /tmp/cadence-offset.txt | tail -1 | grep -oE '[+-]?[0-9]+$' || true)"
    sudo eject "$DEV" 2>/dev/null || true
    echo ""
    if [ -n "$GUESS" ]; then echo "Detected offset: $GUESS"; else echo "Couldn't read an offset from that output."; fi
    echo "(Your drive's offset is also listed at accuraterip.com/driveoffsets.htm)"
    read -p "Drive offset [${GUESS:-none}]: " OFFSET
    OFFSET="${OFFSET:-$GUESS}"
  fi
  [ -z "$OFFSET" ] && echo "⚠️  No offset set — rips will refuse to start until RIP_OFFSET is set in $CONF"
fi

# ReplayGain holds a whole disc of FLAC in RAM (300-600 MB) — skip on small Pis
MEM_MB=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) / 1024 ))
RG=1; [ "$MEM_MB" -lt 1800 ] && RG=0

# keep any settings added by hand (RIP_BIND, RIP_CONTACT, ...): only our own keys are rewritten
RKEEP=""
[ -f "$CONF" ] && RKEEP="$(grep -vE '^(RIP_DEVICE|RIP_OFFSET|RIP_DIR|RIP_PORT|RIP_DIR_SCHEME|RIP_FILE_SCHEME|RIP_COVER_SIZE|RIP_REPLAYGAIN|RIP_EJECT_WHEN_DONE)=' "$CONF" || true)"
sudo tee "$CONF" >/dev/null <<CONFEOF
RIP_DEVICE=$DEV
RIP_OFFSET=$OFFSET
RIP_DIR=$OUT
RIP_PORT=8081
RIP_DIR_SCHEME="{album_artist}/{album}"
RIP_FILE_SCHEME="{if #totaldiscs# > #1#|disc|.}{track}. {artist} - {title}"
RIP_COVER_SIZE=1200
RIP_REPLAYGAIN=$RG
RIP_EJECT_WHEN_DONE=1
CONFEOF
[ -n "$RKEEP" ] && printf '%s\n' "$RKEEP" | sudo tee -a "$CONF" >/dev/null

# --- systemd ----------------------------------------------------------------
sudo tee /etc/systemd/system/cadence-ripper.service >/dev/null <<UNITEOF
[Unit]
Description=Cadence CD ripper
After=network-online.target
Wants=network-online.target

[Service]
User=$USER
SupplementaryGroups=cdrom
EnvironmentFile=$CONF
ExecStart=$PY $APP_DIR/cadence_ripper.py
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
UNITEOF
sudo systemctl daemon-reload
sudo systemctl enable cadence-ripper.service
sudo systemctl restart cadence-ripper.service

echo ""
echo "✅ Ripper installed — rips land in $OUT   (offset ${OFFSET:-UNSET}, ReplayGain $([ $RG = 1 ] && echo on || echo off))"
echo ""
echo "Test it:"
echo "  1. Insert a CD, wait ~10 s"
echo "  2. cadence-rip              → lists MusicBrainz matches"
echo "  3. cadence-rip start 1      → rips match 1 and shows progress"
echo "  Logs: journalctl -fu cadence-ripper"
