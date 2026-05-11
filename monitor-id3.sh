#!/bin/bash
# Usage: ./monitor-id3.sh [-c|--continuous] <hls_url> [station_label]
# Modes:
#   défaut         : démuxe le stream avec ffmpeg et affiche les ID3 lors des changements
#   -c, --continuous : télécharge chaque segment HLS et affiche tous les ID3 trouvés dedans
#
# Ex: ./monitor-id3.sh https://hls.rtl.fr/radio/m6dd_no_token/national/rtl/short/index.m3u8 RTL
# Ex: ./monitor-id3.sh -c https://hls.rtl.fr/radio/m6dd_no_token/national/rtl/short/index.m3u8 RTL

set -euo pipefail

MODE="stream"
ARGS=()
for arg in "$@"; do
  case "$arg" in
    -c|--continuous) MODE="segment" ;;
    -h|--help)
      sed -n '2,7p' "$0"
      exit 0
      ;;
    *) ARGS+=("$arg") ;;
  esac
done

URL="${ARGS[0]:?Usage: $0 [-c|--continuous] <hls_url> [station_label]}"
LABEL="${ARGS[1]:-$(echo "$URL" | sed -E 's|.*/national/([^/]+)/.*|\1|')}"
export LABEL MODE URL

# Couleurs
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

echo -e "${BOLD}${BLUE}━━━ Monitoring ID3 : ${LABEL} (${MODE}) ━━━${NC}"
echo -e "${CYAN}URL:${NC} ${URL}"
echo -e "${CYAN}Démarré:${NC} $(date '+%Y-%m-%d %H:%M:%S')"
echo ""

# ───────── Parser ID3 commun (en Python) ─────────
read -r -d '' PY_PARSER <<'PY' || true
import struct

def synchsafe(b):
    return (b[0]<<21) | (b[1]<<14) | (b[2]<<7) | b[3]

def parse_text_frame(body):
    if not body: return ''
    enc = body[0:1]
    txt = body[1:].split(b'\x00', 1)[0]
    try:
        if enc == b'\x03': return txt.decode('utf-8', 'replace')
        elif enc == b'\x01': return txt.decode('utf-16', 'replace')
        elif enc == b'\x02': return txt.decode('utf-16-be', 'replace')
        else: return txt.decode('latin-1', 'replace')
    except: return repr(txt)

def parse_wxxx(body):
    if not body: return ('', '')
    rest = body[1:]
    parts = rest.split(b'\x00', 1)
    desc = parts[0].decode('utf-8', 'replace') if parts else ''
    url = parts[1].decode('latin-1', 'replace').rstrip('\x00') if len(parts) > 1 else ''
    return (desc, url)

def parse_id3(data):
    if data[:3] != b'ID3': return None
    size = synchsafe(data[6:10])
    pos = 10
    frames = {'_artworks': {}}
    while pos < 10 + size and pos + 10 <= len(data):
        fid = data[pos:pos+4]
        if fid == b'\x00\x00\x00\x00': break
        fsize_ss = synchsafe(data[pos+4:pos+8])
        fsize_be = struct.unpack('>I', data[pos+4:pos+8])[0]
        fsize = fsize_ss if 0 < fsize_ss < fsize_be else fsize_be
        body = data[pos+10:pos+10+fsize]
        try: fid_s = fid.decode('ascii')
        except: break
        if fid_s.startswith('T'):
            frames[fid_s] = parse_text_frame(body)
        elif fid_s == 'WXXX':
            desc, url = parse_wxxx(body)
            if 'artwork' in desc.lower():
                frames['_artworks'][desc] = url
            else:
                frames[fid_s] = (desc, url)
        elif fid_s.startswith('W'):
            frames[fid_s] = body.split(b'\x00',1)[0].decode('latin-1','replace')
        pos += 10 + fsize
    return frames

def find_all_id3(data):
    """Scan un buffer (segment TS/AAC) à la recherche de tous les tags ID3."""
    out = []
    pos = 0
    n = len(data)
    while pos < n:
        idx = data.find(b'ID3', pos)
        if idx < 0 or idx + 10 > n:
            break
        version = data[idx+3]
        if version > 4:
            pos = idx + 1
            continue
        size = synchsafe(data[idx+6:idx+10])
        if size <= 0 or size > 1_000_000 or idx + 10 + size > n:
            pos = idx + 1
            continue
        parsed = parse_id3(data[idx:idx+10+size])
        if parsed is not None:
            out.append(parsed)
        pos = idx + 10 + size
    return out
PY
export PY_PARSER

# ───────── Mode 1 : stream continu via ffmpeg ─────────
if [[ "$MODE" == "stream" ]]; then
  ffmpeg -hide_banner -loglevel error \
    -rw_timeout 8000000 \
    -reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 5 \
    -i "$URL" \
    -map 0:p:0:d:0 -c copy -f data - 2>/dev/null \
    | python3 -u -c "
import sys, time, os
from datetime import datetime
$PY_PARSER

LABEL = os.environ.get('LABEL', 'STREAM')
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; MAGENTA='\033[0;35m'
BOLD='\033[1m'; DIM='\033[2m'; NC='\033[0m'

def fmt_change(label, old, new):
    if old is None:
        return f'{GREEN}+ {label}:{NC} {BOLD}{new}{NC}'
    elif new != old:
        return f'{YELLOW}~ {label}:{NC} {DIM}{old}{NC} → {BOLD}{new}{NC}'
    return None

buf = b''
last = None
count = 0
start_time = time.time()

while True:
    chunk = sys.stdin.buffer.read(4096)
    if not chunk:
        sys.stderr.write(f'{RED}[!] Stream terminé{NC}\n')
        break
    buf += chunk
    while True:
        idx = buf.find(b'ID3')
        if idx < 0 or len(buf) < idx + 10:
            if len(buf) > 65536: buf = buf[-1024:]
            break
        size = synchsafe(buf[idx+6:idx+10])
        total = 10 + size
        if size <= 0 or size > 65536:
            buf = buf[idx+3:]
            continue
        if len(buf) < idx + total:
            break
        frame_data = buf[idx:idx+total]
        buf = buf[idx+total:]
        parsed = parse_id3(frame_data)
        if not parsed: continue
        count += 1

        key_fields = ('TIT2', 'TPE1', 'TRSN', 'TRSO')
        sig = tuple(parsed.get(f, '') for f in key_fields)
        if last is None or sig != last['_sig']:
            ts = datetime.now().strftime('%H:%M:%S')
            elapsed = int(time.time() - start_time)
            h, m, s = elapsed//3600, (elapsed%3600)//60, elapsed%60
            uptime = f'{h:02d}:{m:02d}:{s:02d}'

            print(f'{BOLD}{BLUE}┌─[{ts}]─[{LABEL}]─[paquet #{count}, uptime {uptime}]{NC}')

            labels = {
                'TIT2': '🎵 Titre  ',
                'TPE1': '🎤 Artiste',
                'TRSN': '📻 Station',
                'TRSO': '🏢 Owner  ',
            }
            for f, lbl in labels.items():
                old_v = last.get(f) if last else None
                new_v = parsed.get(f, '')
                line = fmt_change(lbl, old_v, new_v)
                if line:
                    print(f'{BOLD}{BLUE}│{NC} {line}')
                else:
                    print(f'{BOLD}{BLUE}│{NC} {DIM}  {lbl}: {new_v}{NC}')

            if 'WORS' in parsed:
                old_v = last.get('WORS') if last else None
                new_v = parsed['WORS']
                if not last or old_v != new_v:
                    print(f'{BOLD}{BLUE}│{NC} {CYAN}🔗 URL    :{NC} {new_v}')

            arts = parsed.get('_artworks', {})
            if arts:
                old_arts = last.get('_artworks', {}) if last else {}
                for desc, url in arts.items():
                    if old_arts.get(desc) != url:
                        print(f'{BOLD}{BLUE}│{NC} {MAGENTA}🖼  {desc}:{NC} {DIM}{url}{NC}')

            print(f'{BOLD}{BLUE}└─{NC}')
            sys.stdout.flush()

            parsed['_sig'] = sig
            last = parsed
" 2>&1
  exit 0
fi

# ───────── Mode 2 : analyse segment par segment ─────────
python3 -u -c "
import sys, time, os, urllib.request, urllib.parse, urllib.error
from collections import deque
from datetime import datetime
$PY_PARSER

URL   = os.environ['URL']
LABEL = os.environ.get('LABEL', 'STREAM')

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; MAGENTA='\033[0;35m'
BOLD='\033[1m'; DIM='\033[2m'; NC='\033[0m'

UA = 'monitor-id3/1.0'

def fetch(url, timeout=10):
    req = urllib.request.Request(url, headers={'User-Agent': UA})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read(), r.geturl()

def parse_playlist(text, base):
    lines = [l.strip() for l in text.splitlines() if l.strip()]
    is_master = any(l.startswith('#EXT-X-STREAM-INF') for l in lines)
    target_duration = 6.0
    media_seq = 0
    entries = []
    variants = []
    last_extinf_dur = None
    last_program_date = None
    discontinuity = False
    for line in lines:
        if line.startswith('#EXT-X-TARGETDURATION:'):
            try: target_duration = float(line.split(':',1)[1])
            except: pass
        elif line.startswith('#EXT-X-MEDIA-SEQUENCE:'):
            try: media_seq = int(line.split(':',1)[1])
            except: pass
        elif line.startswith('#EXTINF:'):
            try: last_extinf_dur = float(line.split(':',1)[1].split(',',1)[0])
            except: last_extinf_dur = None
        elif line.startswith('#EXT-X-PROGRAM-DATE-TIME:'):
            last_program_date = line.split(':',1)[1]
        elif line.startswith('#EXT-X-DISCONTINUITY'):
            discontinuity = True
        elif line.startswith('#EXT-X-STREAM-INF'):
            pass
        elif line.startswith('#'):
            pass
        else:
            absolute = urllib.parse.urljoin(base, line)
            if is_master:
                variants.append(absolute)
            else:
                entries.append({
                    'url': absolute,
                    'duration': last_extinf_dur,
                    'pdt': last_program_date,
                    'discontinuity': discontinuity,
                })
                last_extinf_dur = None
                last_program_date = None
                discontinuity = False
    return is_master, variants, entries, target_duration, media_seq

def resolve_media_playlist(initial_url):
    \"\"\"Suit un éventuel master playlist jusqu'à la media playlist.\"\"\"
    url = initial_url
    for _ in range(3):
        data, final = fetch(url)
        text = data.decode('utf-8', 'replace')
        is_master, variants, _, _, _ = parse_playlist(text, final)
        if not is_master:
            return final, text
        if not variants:
            raise RuntimeError('Master playlist sans variante exploitable')
        sys.stderr.write(f'{DIM}[i] Master playlist détectée, variante choisie: {variants[0]}{NC}\n')
        url = variants[0]
    raise RuntimeError('Trop de redirections master playlist')

def fmt_pdt(pdt):
    if not pdt: return ''
    return f' {DIM}@ {pdt}{NC}'

def print_segment_block(seq, entry, id3_list, total_count, start_time):
    ts = datetime.now().strftime('%H:%M:%S')
    elapsed = int(time.time() - start_time)
    h, m, s = elapsed//3600, (elapsed%3600)//60, elapsed%60
    uptime = f'{h:02d}:{m:02d}:{s:02d}'
    dur_str = f'{entry[\"duration\"]:.2f}s' if entry['duration'] else '?s'
    seg_name = entry['url'].rsplit('/', 1)[-1].split('?',1)[0]

    print(f'{BOLD}{BLUE}┌─[{ts}]─[{LABEL}]─[seg #{seq} ({dur_str}), tags {len(id3_list)}, total {total_count}, uptime {uptime}]{NC}{fmt_pdt(entry[\"pdt\"])}')
    print(f'{BOLD}{BLUE}│{NC} {DIM}📦 {seg_name}{NC}')
    if entry['discontinuity']:
        print(f'{BOLD}{BLUE}│{NC} {YELLOW}⚠  DISCONTINUITY{NC}')

    if not id3_list:
        print(f'{BOLD}{BLUE}│{NC} {DIM}(aucun ID3 dans ce segment){NC}')
    else:
        labels = {
            'TIT2': '🎵 Titre  ',
            'TPE1': '🎤 Artiste',
            'TRSN': '📻 Station',
            'TRSO': '🏢 Owner  ',
        }
        for i, parsed in enumerate(id3_list):
            prefix = f'{BOLD}{BLUE}│{NC}'
            if len(id3_list) > 1:
                print(f'{prefix} {DIM}── tag {i+1}/{len(id3_list)} ──{NC}')
            for f, lbl in labels.items():
                v = parsed.get(f, '')
                if v:
                    print(f'{prefix}   {lbl}: {BOLD}{v}{NC}')
            if 'WORS' in parsed:
                print(f'{prefix}   {CYAN}🔗 URL    :{NC} {parsed[\"WORS\"]}')
            for desc, url in parsed.get('_artworks', {}).items():
                print(f'{prefix}   {MAGENTA}🖼  {desc}:{NC} {DIM}{url}{NC}')
    print(f'{BOLD}{BLUE}└─{NC}')
    sys.stdout.flush()

try:
    media_url, _ = resolve_media_playlist(URL)
except Exception as e:
    sys.stderr.write(f'{RED}[!] Impossible de résoudre la playlist: {e}{NC}\n')
    sys.exit(1)

seen = deque(maxlen=512)
seen_set = set()
total_count = 0
start_time = time.time()
consecutive_errors = 0

while True:
    try:
        data, _ = fetch(media_url)
        text = data.decode('utf-8', 'replace')
        is_master, _, entries, target_duration, media_seq = parse_playlist(text, media_url)
        if is_master:
            sys.stderr.write(f'{RED}[!] La playlist est redevenue master{NC}\n')
            time.sleep(2)
            continue
        consecutive_errors = 0
    except (urllib.error.URLError, urllib.error.HTTPError, TimeoutError) as e:
        consecutive_errors += 1
        sys.stderr.write(f'{RED}[!] Erreur playlist ({consecutive_errors}): {e}{NC}\n')
        if consecutive_errors > 10:
            sys.stderr.write(f'{RED}[!] Trop d échecs, arrêt{NC}\n')
            break
        time.sleep(min(2 ** consecutive_errors, 30))
        continue

    new_entries = []
    for i, entry in enumerate(entries):
        key = entry['url']
        if key in seen_set:
            continue
        seen_set.add(key)
        seen.append(key)
        if len(seen_set) > seen.maxlen:
            seen_set = set(seen)
        new_entries.append((media_seq + i, entry))

    for seq, entry in new_entries:
        try:
            seg_data, _ = fetch(entry['url'], timeout=15)
        except Exception as e:
            sys.stderr.write(f'{RED}[!] Erreur segment {entry[\"url\"]}: {e}{NC}\n')
            continue
        id3_list = find_all_id3(seg_data)
        total_count += 1
        print_segment_block(seq, entry, id3_list, total_count, start_time)

    sleep_for = max(target_duration / 2, 1.0)
    time.sleep(sleep_for)
" 2>&1
