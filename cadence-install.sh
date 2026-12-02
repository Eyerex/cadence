#!/bin/bash
# ============================================================================
# Cadence — all-in-one installer                                   2026.11.10
#
#   bash cadence-install.sh
#
# Fresh Pi: asks everything up front (LMS server, audio output, quality, player
# name, meters, CD ripper, Bluetooth), then installs it all unattended and reboots once.
# Cadence already here: Update (keeps every setting), Change settings, or a full
# reinstall.
#
# Inside are the five separate installers (kiosk, audio, meters, ripper, bluetooth), run
# with your answers passed in. Everything is logged to ~/cadence-install.log.
# ============================================================================
set -o pipefail

USER_HOME=$(eval echo "~$USER")
LOG="$USER_HOME/cadence-install.log"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"; [ -n "${SUDO_KEEP:-}" ] && kill "$SUDO_KEEP" 2>/dev/null' EXIT
KCONF=/etc/cadence-kiosk.conf
PCONF=/etc/cadence-player.conf
RCONF=/etc/cadence-ripper.conf

say()  { printf '%s\n' "$*"; }
hr()   { say "────────────────────────────────────────────────────────────"; }
ask()  { local __v; read -r -p "$1" __v || true; printf '%s' "${__v:-$2}"; }    # ask "Question [default]: " default
yes_no() { case "$(ask "$1" "$2")" in [yY]*) return 0 ;; *) return 1 ;; esac; }

# ---------------------------------------------------------------- the five parts
unpack() {
cat > "$WORK/cadence-kiosk.sh" <<'CADENCE_KIOSK_SH_END'
#!/bin/bash
set -euo pipefail

# ============================================================================
# Cadence — artist-grid kiosk (test build)
# A stripped-down kiosk installer: boots straight into a full-screen wall of
# your LMS artists. No Squeezelite, no weather, no audio setup — just the view.
# Asks only for your LMS server address and port on first install.
# Structure follows the MPTDWT kiosk installer.
# ============================================================================

USER_HOME=$(eval echo "~$USER")
WEB_PORT=8080

# Update and install only what the kiosk needs
sudo apt update
sudo apt install -y chromium labwc xwayland python3 mpg123   # mpg123: MP3s for devices playing as rooms

###############################################
# LMS SERVER DETAILS (the only questions)
###############################################

echo ""
echo "🎛️  Cadence artist-grid kiosk"
echo "-----------------------------"
# (cadence-install.sh passes the answers in, so nothing is asked twice)
if [ -n "${CADENCE_LMS_HOST:-}" ]; then
  SERVER_HOST="$CADENCE_LMS_HOST"; SERVER_PORT="${CADENCE_LMS_PORT:-9000}"
  echo "LMS server: $SERVER_HOST:$SERVER_PORT"
else
  read -p "Enter your LMS server address (IP or hostname): " SERVER_HOST
  read -p "Enter your LMS server port [9000]: " SERVER_PORT
fi
SERVER_PORT="${SERVER_PORT:-9000}"

if [ -z "$SERVER_HOST" ]; then
  echo "❌ No server address given. Re-run and enter your LMS address."
  exit 1
fi

# Quick, non-fatal reachability check (curl not required — uses bash /dev/tcp)
echo ""
echo "Checking LMS at $SERVER_HOST:$SERVER_PORT ..."
if timeout 3 bash -c "echo > /dev/tcp/$SERVER_HOST/$SERVER_PORT" 2>/dev/null; then
  echo "✅ Reached $SERVER_HOST:$SERVER_PORT"
else
  echo "⚠️  Couldn't reach it right now. Install will continue; the kiosk retries"
  echo "    on its own, but double-check the address if the wall stays empty."
fi

###############################################
# KIOSK SERVER (serves the page + proxies LMS)
###############################################

mkdir -p "$USER_HOME/cadence"

# Config the service reads (edit here later to point at a different server).
# Re-running keeps every other setting (PLAYER_MAC from the audio add-on, RIP_URL, ...).
KCONF=/etc/cadence-kiosk.conf
KEEP=""
[ -f "$KCONF" ] && KEEP="$(grep -vE '^(LMS_URL|WEB_PORT)=' "$KCONF" || true)"
sudo tee "$KCONF" >/dev/null <<EOF
LMS_URL="http://$SERVER_HOST:$SERVER_PORT/jsonrpc.js"
WEB_PORT="$WEB_PORT"
EOF
[ -n "$KEEP" ] && printf '%s\n' "$KEEP" | sudo tee -a "$KCONF" >/dev/null
# A local player exists but its MAC is missing here (lost by an older version of
# this installer): recover it from the player's own config so playback works again.
if ! grep -q '^PLAYER_MAC=' "$KCONF" && [ -f /etc/cadence-player.conf ]; then
  PMAC="$(grep -oE -- '-m [0-9a-fA-F:]{17}' /etc/cadence-player.conf | awk '{print tolower($2)}' | head -1 || true)"
  if [ -n "$PMAC" ]; then
    echo "PLAYER_MAC=\"$PMAC\"" | sudo tee -a "$KCONF" >/dev/null
    echo "✔ Local player restored: $PMAC"
  fi
fi

# The server: serves the artist wall at / and relays API calls at /lms.
# LMS_URL and WEB_PORT come from the environment (see the conf above).
cat > "$USER_HOME/cadence/artist_grid_server.py" <<'PY'
#!/usr/bin/env python3
# Cadence kiosk server — browse + playback control
# Drop-in replacement for ~/cadence/artist_grid_server.py
#   then:  sudo systemctl restart cadence-kiosk
# Playback targets the local player via PLAYER_MAC (set by the audio installer).
# CD ripper: if cadence-ripper answers at RIP_URL (default this Pi, port 8081), a disc
# icon appears in the header; otherwise the ripper UI stays completely hidden.
# Manual test:  LMS_URL="http://192.168.1.10:9000/jsonrpc.js" PLAYER_MAC="aa:bb:cc:dd:ee:ff" python3 artist_grid_server.py
import os, re, json, math, time, mmap, array, queue, base64, struct, socket, shutil, platform, subprocess, threading, http.server, urllib.request, urllib.error
from urllib.parse import urlparse, parse_qs, quote, unquote

LMS  = os.environ.get("LMS_URL", "http://192.168.1.10:9000/jsonrpc.js")
BASE = LMS.rsplit("/jsonrpc.js", 1)[0]
PORT = int(os.environ.get("WEB_PORT", "8080"))

# ---- fonts: kept on the Pi, so the screen draws in the right typeface straight away, internet or not ----
FONT_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fonts")
FONT_SRC = "https://raw.githubusercontent.com/google/fonts/main/ofl/"
FONTS = {   # file: (where Google keeps it, family, weight(s))
    "SpaceGrotesk.ttf":          ("spacegrotesk/SpaceGrotesk%5Bwght%5D.ttf", "Space Grotesk", "300 700"),
    "Manrope.ttf":               ("manrope/Manrope%5Bwght%5D.ttf", "Manrope", "200 800"),
    "IBMPlexMono-Regular.ttf":   ("ibmplexmono/IBMPlexMono-Regular.ttf", "IBM Plex Mono", "400"),
    "IBMPlexMono-Medium.ttf":    ("ibmplexmono/IBMPlexMono-Medium.ttf", "IBM Plex Mono", "500"),
    "BarlowCondensed-Medium.ttf":   ("barlowcondensed/BarlowCondensed-Medium.ttf", "Barlow Condensed", "500"),
    "BarlowCondensed-SemiBold.ttf": ("barlowcondensed/BarlowCondensed-SemiBold.ttf", "Barlow Condensed", "600"),
}
GOOGLE_FONTS = ("https://fonts.googleapis.com/css2?family=Space+Grotesk:wght@400;500;600&family=IBM+Plex+Mono:wght@400;500"
                "&family=Barlow+Condensed:wght@500;600&family=Manrope:wght@200;400&display=swap")


def fonts_local():
    return all(os.path.getsize(os.path.join(FONT_DIR, f)) > 10000 if os.path.exists(os.path.join(FONT_DIR, f)) else False for f in FONTS)


def fonts_css():
    if not fonts_local():                                 # not saved yet: borrow Google's, as before
        return f"@import url('{GOOGLE_FONTS}');\n"
    return "".join(f"@font-face{{font-family:'{fam}';src:url('/fonts/{f}') format('truetype');font-weight:{w};font-style:normal;font-display:swap}}\n"
                   for f, (_, fam, w) in FONTS.items())


def fetch_fonts():
    """Save any missing fonts next to the app (once; the installer normally does this already)."""
    try:
        os.makedirs(FONT_DIR, exist_ok=True)
        for f, (src, _, _) in FONTS.items():
            dest = os.path.join(FONT_DIR, f)
            if os.path.exists(dest) and os.path.getsize(dest) > 10000:
                continue
            with urllib.request.urlopen(FONT_SRC + src, timeout=30) as r:
                data = r.read()
            if len(data) > 10000 and data[:4] in (b"\x00\x01\x00\x00", b"true"):
                with open(dest + ".part", "wb") as fh:
                    fh.write(data)
                os.replace(dest + ".part", dest)
    except Exception as e:
        print(f"fonts: couldn't save them yet ({e}); using Google's for now")
PLAYER_MAC = os.environ.get("PLAYER_MAC", "")
# ---- the Cadence icon: browser tabs, bookmarks and phone/tablet home screens ----
ICON_SVG = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64"><rect width="64" height="64" rx="14" fill="#e8a93b"/><path d="M43 19.5A17 17 0 1 0 43 44.5" fill="none" stroke="#17181a" stroke-width="6.5" stroke-linecap="round"/><g fill="#17181a"><rect x="23.9" y="30" width="3.6" height="10" rx="1.8"/><rect x="29.6" y="24" width="3.6" height="16" rx="1.8"/><rect x="35.3" y="27.5" width="3.6" height="12.5" rx="1.8"/></g><circle cx="52.5" cy="48.5" r="4.4" fill="#17181a"/></svg>'.encode()
ICON_PNG = {"/apple-touch-icon.png": base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAALQAAAC0CAIAAACyr5FlAAAQAElEQVR4nOydCXRUVZrHb+17VVKVyk5C2GICCQJCoEE2W8WNON2A3YOAR1qYUQR6GtdWZ9qxFeeMigvdYhTsUURGwQZlExd2kH1L2EKAQEKSSiqV2veaG3KG5pjcUHXrvVfvVb7fyWE59UhRL/9377fd75M2rB6NAKArpAgACIA4ACIgDoAIiAMgAuIAiIA4ACIgDoAIiAMgAuIAiIA4ACIgDoAIiAMgAuIAiIA4ACIgDoAIiAMgAuIAiIA4ACIgDoAIiAMgAuIAiIA4ACIgDoAIiAMgAuIAiIA4ACIgDoAIiAMgAuIAiIA4ACIgDoAIiAMg0oPEUW8NXmkJXLEErtpClrag1RGyucIWO/5D2BuIdFyTohGrFSKVXKyWiwwaSUGGLDdNmpcmy0+X5ZhkqIeRzOLAP/6dp9x7qjyn6/wXmwLR/BMsF5sL/x7q+OuuU54bXy3Jkw/MUxbmyIp6KfAXSnaSUBwnLnl3VHp2n3JX1voRo5yo9Z/4/++pkqEJpZryMt3IQhVKUkRJ0xPs/FX/xkPOzYddV1qCiEPS9OJJQ7UPlmn7ZyfbWpIM4vh0W9tX+xzVV6PaONijbIBy+jj9uEEalCwIWBzBUGTtXkfFt7amthDiDf2yZDMnGu4dqpFJxUjgCFIckUhk40HXXza1cryDRE+OUfKHB013DBb2KiI8cZyr97/0maXqMsPGJhsM66t88SFTQYYcCRMhicPjD7+/yfbJtrZQGAkFiRg9dlcK/pJKREhoCEYc+895XlppudrKI/Miem7Jkb8209wnU2BLiADEEQpH3lxn/XSbHQkZuRTNuy91xniDWCyYJYTv4rA6QwsrGo9d9KGkYHBvxaszzLlpwojE89rdOnHJN2VxXdIoA4M/y5TX6/AWiYQAf8Wx/aT7kSX1LQ5BGhnd4PFH5i5t+Hq/A/Eenopj82Hngg8bg8LxSmIiHEEvrGx+e30L4jd8FMeaPfZn/maJRFBys/x7+183tSIewztx4Pv18mq+P1JMsWyL7UiNF/EVfokDK+P9zTbUY8Cr46IVjVa+2lU8qufAuwlnyjBqxTkmWW6aJNfUXuKVnSoRiUWtzlCTLdhsDzfaAhZ7qNEWstiDXpbD9Pjt1u93PHJHCuIffBHHj8ddrO4mSjkaVaiaUKIu7qXAYQaVPNols6bBv7/ac+Cs92C11+ZixUI+xdc8ES/EceyCB1ugiAXMesnYgarxpeqxxZQJUhzzxl+/GWPAf66q9R2o9uw749lzmklDofIyTwM5iY+Q4pUcx4Xa3Aw/lNlGyb/ck1o+QodY4Fy9790NNhyJQQxx7O0CxD8SvHKEw5GnPm5iVhnpBsmcu1P+aaSOvURo/2zFO49lnLzke/tr6/5z8a4iqRqeZlsSLI6lG1uPXmBsUcV3+dFfpjx0u14h48ILG5SvqJiXhX3R/1rbEk99SX46T7O1iRQHTjF8uLUNMYFGIZo5QT9zYopawbVzPqSPctWinJXb2t5YZ6UrNMk38zQPlzBxtNhDi5Y3ISbIN0vxE5yRkkihTx9vKC1QLqhopEgGTR3NimEUPwkLgv3pcwsjpsatBYqVf8hJrDI6KMlXfPlsDk7Kx/Svfj1KW9JbiXhJYsSBN5TtlQykrSeWqj98Mkun4kuc16iVrFiQNWuiIdrrdeLfl5sQX0nMbf2PVc0obn53p+Gt2RkyntVmSsSifys3LpmdflMfpF+WbPmT2fxRdmcSsBpXbGmti+9IgViEXv7ntAdG8HSrxkwo1Qzvr3z3G9vqXW0R1IVKpvxC+/SvTNx4VdRwHQRraA2U/7nu+ql2Ol6cZpoyWo+EQPVV/84q97EL3qM1Xn8QlRUqRxWqRxercowCqBTkeuX4YIstTmU8MFwrFGWg9r1Djr+QMOFUHHZ3aN1+J4qDQXnyf/9tGgI4gVNxrNxuD8ZRupCml7w7N5NvFmgSw504AsEIFgeiRSZB783NwL4iYprjF71n6/w46JJtlA7tq8hI6XEdfEhwJ45vj7gcHvqo1ysPm4tyGW6A4Q+G3/y7ddXOfxSCG9TiPz9svn2gGgFcxjk2HKIvxr+jVD1pqBYxzetrWm5UBgavH/MrGiprk+ekTDxwJA6rI7SXtkBGJELz709FTHOi1vvlni6s43BE9KfPm8PhZC9+jwKOxLHpkJP6bj8wQtubhS4G3x91kV46E3WDueSGI3FsOETpwUrFaN69zC8b6NpZy25exfpAPR4uDNIrzQHqxn4PjdElJOPqT9bTdrHAxX3/8YQLUaGUi+ZOYmXZAKKBC3FQFwLeNURj0DAf2ACihAtxHKAtwR1XDPGGRMK6OOpaAnQVX1IJGlPMu+bA2Bb5nx/t1fU+/KGyUqWji9RCbxnYDayL42gN5Z5SNkCplPOr3KHeGnxqRePJG4zrNXud08fqFpYb5cLvOtoZ1j/S2XpKP2Uc/2LYr37RfLKT27Vyh2PTobhSzbyFdXHUWSmjSRNL+bVc/3DctbOq67rXN9e1un1J6PqyLg4c5ECxU5gjNxv4NdEBJ29JL9lc4eqrSRg0Y10ctRaactGBvXhXPdV9zPT0lSQUB7tPZ5sr5PLR5FT4tmyga/k/6lcFCrs/g2Y7ZeGX2UAf+zpwznOpKdBRvHNrgTLLCHPsKGH3xrkDlGZaOpU4Llv8L69uufHYu0qG5t7T3jdYiK3HEw67NofHSymONH3Mqg2FIy9+1vyzhgieAFqyvnVHJWONNHoU7IrD5aUs4qBYOb454DhCCLi99mVLMATFOzHDrjjcPsofSZo+ZnEcJ3fBbmoL1VqgeCdmWF45qEJDZr1EFLv1f6ZbZxKKdyhg1yClmx4RpmtenJTeZEJhd+VQUWXOWhxYHmAiJB52xaFWUD7NrU6o0ks8LK8ctB26rM5km6QhRNjeVhAdVgdPZ4L2KNg1SKl7+2GzAwGJhl1xmHSUKRLeDhLoUbC7rRh1Ug2VTZp807uECOv1HHlmmsWpiq+94nsUHIiDxij96azX4wezI8GwLo5eaTQrRziCIJWacFgXxy25lO4sgwMrADpYF8fw/pQHk7A4QtAkI6GwLo4UjYTOJnV6I4fP83dyYk+Ai3NaQwooG79vg50loXAhjqF9KRu9rd/vdHrBZ0kYXIhjDO1hebs7/OG3vJ7ZnNxwIY40vfS2fpSLx8rtjkYbJOESA0dnw+8eQtko0h+MvLchqsWjMEfW7as/96h7p3d3fUGnFnUDsuUxff8kgDNxaMS0VXxfH3BGcxJ1SB+i2WvUivM6zVEbXaTu5vrOUujm+2uVou6lI1A4EodBIykbQOmzRCLojb/ffFj1/cN1E0u7iKmIUOT1R9I7H2qaWKqZPEJLur5za5Bxg7q+HvPKdDPfWokwgmTR1DzECXKpaOtRStf0cnMwyyi95WbtrSeUqCVi0fGL3utTGvtkSpfMzhjWr+tA3NiBarVCdKzGG6S9PtckfeNR85ji5Gzuw90wnnA4cv8rV6hnNEnFaMWCrNIoZuU5PKGD57wNttDQPor+2XLxzfYzty98sNqD9XdrgbIoN7brcXJAIk7aqndOJzWt2mFfvObmGwSJVK147bO5Rh30F+QITnfKB0dq9Wr6d2x1hudXNAbgYCNXcCoOlVw8Lb4Buycu+f7zcwYmSwLRwHXviofHG1bvsjs89E//uv3Okt6KqQIZ87Z2r6OjX8jFpkA4EhmUpxxcoMDGiiBGunDnrXSAFw+1UrSrKq6JwzurPGa9pLgXw7N5mKXZHlxQ0fjZDvu5qwGLPRQIoWCovVnl4RrfxkOuqsu+CYPUMimvjVmuxYHah/gpvzvmssZ3pm17pcfjj4y6hXddbDv48bhrztKGC01E1+ySJbj1qGv4ABUbg8mYIjGhm+enMDDh8W8/tD35QYMvwK+0bSgcwSG7hR81OW/WmwTrY857DS4ep50TsHJgso3SC42B8w3x9szA9xfvUBNKNNSnp5gFbyWP/7Xx26hjfXjxc3jDY/lqfyTsnj43xZSiYeDdT13x/+a/6843JL79xtEL3imL645djO1Qxf/ucvB2pFxiVg50zTLFFiVOqqG4cfki635y4vxtSZ4iUSbe8u9sz3/S5KGSqFiM+Ll4JEwcqD0xIQuGIodrGHhucLLj0HnvV/scerWkMFsu4rCRy85K93OfNH19wBVBlG+K8zXlZXGFf1iC0/B5Z3DCZcZb9SdrmdwU+mbKnvm1qWwA647MvjOepRtbj1+MV9wmnfiHV/KjubKq1ocdvYPV3qa2YIsjpFGK0/SSol6KOwerRxWqZExPbkiwONA1I+7hN+uvtjJ8OHbcQNXCycY+mayUWeC41nsbWqknUHXm2NsF3byKH6EtR1wffWc7V0804bEB99vbddPHG3QqxnzjxIsDU9Pgx/pw+RhOmogQjkgqcCzy9mJ1cV68ETO3vz0Zu7vSu/u0G6dkEXPgpW7tc7mI/L5PLW/adSqqsGFmiqRiXibdEdTO8EIcGHzf5y5tYG8kY5pePKaoXSW/KFLF5PdWN/j3VLl3n/YcPu/1s1PMOnW07oVpXQd+HJ4Qvi2Vl2PYdo1a8TtzMkryKUurboQv4kDtSRPHSyu5SKrh24cDLXi3zkiRZqZK0w2S9p64IlGrM9RkCzbbw4229oB3oy1ksQe97PvIi2ea7xnWdY3ZvGUNO2NPNeAPuObZHKMu3sQZj5rGl4/Q4dTD+5tsiGVw5N7q5Etb0nyzdHxJ137sR1ttO6mSUPgDLlrRtOzxzDhNVH5VPv7rpNQn7k1BPQaJGL0+K73Lhpztz8lm+jM7h877vtoXbwyJd2Wxc+5O/eNUE+oZPH5PShEht7xkvTVOE+cvm1qdnrh8QD7WTE8bo391hjnpGxI/eod+9p1dL5MNrYEtR+J97lud4e+PU84C74CnBfX33aZ9a3Z6Mo7jbAfvJlj9CyabSJHcn856EGLg4dh9Kq42Bfy9/TjX+vHC7HRDspUT61Ti5fOzsPq7uQanrBETxDkOgNfPZkm+4stncqhPQ/GQXmnS1U9l33qznhRMtWHF0WcUB3xfuA0aCXbJsAuDw51I4PxqpPaLp3NyTLKbXllvZWblcHoj3jj67glgOB7emLELM7pI/cdPLUyttxxj1Ilfm5E+sjDaXGC2EQuIgcSNVimK55ymYEy+gXmKL57OfvK+FAW/i3I7M2mIZt3zudErA13L0yImoBiVdyNCGquJ432/uyt10lDtCystR2oE0MW2IEP2wjTTbf1iLh4ozGGmsD7OxhDCm7mamyb7eEH29pMuHECsuszTXQbn+Z641/hgmVZMdZJ2TLFKJkGBuKsYJpTEVWAm1IG84wZp8BeWyLLNtpiSlmyTZ5bOGG8oL9MqZPRbg04lwam49fvjioPh9FsPFUcHHRLByfS1e+1bj7q9gUR6NIN7K2ZNNEwsVTNSpPjYXYYNB52hOFxaHH6Ns2sIj1L2ceLwhPDdXLPHebaeUw6yLQAAAYZJREFU04UEh+nwU14+Qts3i+GqM5yVfecbytzbsL6K+LOyySOO65yo9e446dld5WZ1u1HJ0J1DtfcN08bkhsTK/A8atlcmrJ4jCcVxHasjtPe0Z0el+0y970IjM1VcIwuVQ/soh/VTUvggFNjdoVlL6mti+c/jxWLZE5mM/PeSWRw/o94arGsJXLYErtpCzdeqt22usMUetDrC142VFI1YrRC1n/aWi3RqMY4TpOnafzXpxTgwFU1fIcaJRCLvb7FVbLFFY3+MKlQunmVO0TBjSvYgcQia6gb/y6uauzlOh7eS3082Tmb0/AuIQ0icutx+buXYBV/khkxTtkn2y1I1Nn3icZ67RNiubE+jqJeiiMOuJCAOgAiIAyAC4gCIgDgAIiAOgAiIAyAC4gCIgDgAIiAOgAiIAyAC4gCIgDgAIiAOgAiIAyAC4gCIgDgAIiAOgAiIAyAC4gCIgDgAIiAOgAiIAyAC4gCIgDgAIiAOgAiIAyAC4gCIgDgAIiAOgAiIAyDyfwAAAP//y3eUXgAAAAZJREFUAwAKqlmbAZT/bQAAAABJRU5ErkJggg=="),
            "/icon-192.png": base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAMAAAADACAIAAADdvvtQAAAQAElEQVR4nOydeXiTVbrAT9Zmb5p0SRf2skhbtrKJ7CCrULmCwx1wAFlERTbRhxnnuXe89+qMqMOAsiMg6lxARxEvFEQGr1RgoEXZQVIodEvbJE3bNGmzzqk6DANNCd/58n3nS9/fkyd/NE2eL8kvZ3nfc94jtex+BAEAU6QIAAgAgQAiQCCACBAIIAIEAogAgQAiQCCACBAIIAIEAogAgQAiQCCACBAIIAIEAogAgQAiQCCACBAIIAIEAogAgQAiQCCACBAIIAIEAogAgQAiQCCACBAIIAIEAogAgQAiQCCACBAIIAIEAogAgQAiQCCACBAIIAIEAogAgQAiWrtALk+gsNxT6fBXO3++2evxfcDnD+JHY2QipVyslP94HyPSKsTJBmmbeGmaUWbUwW+viVb3KRRVeC4Ve66VNRZavNfKPWV2P2KEQo7SDLLOqbLeHRS9Oii6psWgVomoNRTZdNT7/vZDw6kf3HmX3BYHQ2NaRh0j6tUxJruTclwfdapRhloN0SyQtda375TzyNn6C7c8iEO6pckf7ama0FebYoj+Bj4KBXI1Bg4WOHPP1J+61oB4JbOt/Mkhupz+WhS9RJVANqd/55Ga3Xk1bk5bnPtg0ktmDNNNfUSnihGjqCNKBLLV+rYdqfnkeG0DTerciUYhemKQbuYwXaI+qvo1wQtUVePb8qVj70lnoy+IqEcuRbNH6eeOjlXIo6Q1ErBA/kBw+5GazQcdglDnTlIMkpemGEf2UCPhI1SBrpV5Vu6sNJd7kWAZmqF8bWaCTiVBQkZ4Anl8gU0HHbjt8QeQ0DFqJb//VcKALkokWAQmUHm1b9Emi6Abnnv5xWDt8hyDQEdFQrrofLN76h9KoswezO68umlvlF4uaUQCRDACbTlUPe+dcmeDwMbLYXLL6pv5dtkXp+qQ0JCsmNYW0U0gEPzNB1UffYM/XBGKXgJB9NfzLo83gIdEIpFg3intLZDPH1z2XuWBgnrUOth2pHbxlopGr2AmCLQLtGRrxdcXXKg18c1F98L1FiQQ6BXI3RiYvaYs75IbtT7OXG9cs8+GhAClAjnd/nnvln93XZATE1bAfdmJKwL48VCa2MM9F8eLeO6kbYI0QdcUILY7/VU1fr6mfutzqx/uRnuMkUaBVmyvyDdz0fYo5KhXB0WqQZpqlKUYpMlxkhSDrNlseYnVW1WLZfJZ6/ylNt/Jq24OwlHnihpxS6xRUp3roE6g1z+2Hv4+sqPmOLVoaIZ6VE/VwK7KGFlYnXhavAzf7vyLvc537LL7xBXXyasN1c5ITZrwi4/uRXXOlS6Bth9x4LAsigw4Bz4iUzWih7pPJ4VETBpoMWilOf21+BYMBr86W49zcxcj0OeeuOoCgcLl1DX3n/ZVowiQapQumRQ3trcGRQAc9Hu0lwbfTpvdO76qybvM5si31kV75J0WgWy1/hXbKhHbxKrE88fETh+ik0kjPt/sl67EN7PFs+2w4+CZelYWC7RLpH35IhXXh5MVy7dV1LjYHEnIpQh788xYPceD0HST/PWnEpdO8u34a82nx2vdZEPtdgm07xCiQqB1B6q/v8HitCs4rrdm6WRDMn+7avBU7uV/M84aGbtoU8UPZczHRu0TaReI/0AiHvpsPVyDWEIqQX98OumN2YnJFOzJStJLP3oxZWxvhqPgLinyjLa0b3jlWaAGT2Dl+1WIJbRK8Y7FyaN6UjRtkUtFq2YnvjzFIHnATxr//xuzEsRi2tPyPAu0+ZDDVsfOXmOTXrJrRUpWewWijxnDY7cuSsYj+vCfsnCcvqNJjqiHT4GKqzzvfcVO55XRVr7rpdS7Yn1UgYNPu19K7d4mrCt8brx+wdg4JAT4FOjVXewknIdmKLcvTo7T0L69AQ/LPliWumiCXhb6SuN1kh1Lkp8ZJwx7EI+zsKPn6k+bWdi7/mgv1VtzkpBAkEpE88fGjeyhfmuv7UqJx/6PHAjOrgzJVOP3MrS7wDaL8bYrI+e1kqJK0nxk5xTZzmUpKsHu8nR5AkUWbyCIMtsJtbwQPy0Qbn7I7cFzrncXmIRrDwZffHfqJ+otw49Am790IDLw9PadBUmmOKgzxzM8fAEFZvelYtLE9conDL070jhjb23wIND2I6RT94l91b8YEosiw3WLZ9ex2tPX3NVOf6+OCpzDH9dHLaB9NhzD9SC6wuEb85/FiAAc8nl/aYpMEpFvdENu9eZD1YHgv7x4Vlv5n+YnxUNZ1ubgegS6P9+JCMBDn1WzEiNkz7eXXRsPOu6yB3P+lue/d1sR0BxcC3SggEignAGayIWbcWwm1ENfX3Cfv8VzxUU64VSgQovnWhnz2TtufhZGLESLQzI3LC1d2+VbtFbP4xVO+/X9p4manycGaSM3bzeXeYIt7r2/Wtp6N6m1AKcCfUEgkFTSlKBGEUMM8yxGcCeQudxTWcN85cbUh3UwD6IQ7r6SszeIBqHThkRzuW7hwp1AJKueUwzSdCGsrmqFcCkQ8xZoRJYK0U2d219gbiy1eXu0j8H5UQn1S1HZgiOBHPX+W1U+xJThmfTWGHDU+zbmOvZ8W3d7I1iSXrJssqGVJEA4EuhKCfMgijpGlJ1OqUAeX2Deu5a7glsVDv/KnVVldt/cRyM4baQEjgKJt6qYxw+HZiip7RG2flkTKjSK02o4L4uiHQEINCyT3lWeh74LWbzR60fHhVAhihCuBLIyHADhpmdIBqUjaJz9uFnZUhtzoyL6WyCOxkDFVoYfZZt4qUZBax0+V6Dl7EdVTUSO16QKjgQqqmDYAhm1wj6LJOrhQiA80Q0wLXNj1BEJdK6o4dMTdQWFDU53IDtdMb6PhqqNz1EAFwK5CNLYBoLtgv+zx/rxt/+sd3b4exe+9U2PeWeBKSpPn+QFLj5HPNhETGHche3Jq73Tntvkmxvf3iuMEsyCgAuB3I1cCxQIBNcfsId69JPjzuIqWB3GDtEpUFGlt7q+pWHXBVheyBK0j4GYDaLvu+2VfF8s8BNcCCQWMy81GmA0f5PAEJkruBBISbB93VYn/JNRoxraBbI7oz+YK2i4EYh5Lt1Wy3wVEcABnAhEELWzOaELoxraWyB7HXRhVMPFdEWvFjOeFtlAILrhQiCRSJRmZNjUQQtEORwFTNowrYhQbPWRBLKBSMORQKlMWyAcR/zmUus6tVlYcNYCMR+ts3sCF8AuHK1ITDMyL+pzrJWdGy8sOGqBMgjqIFfXBy7chNIqlMKRQImx0hQD87WFxy5DI0Qp3KWtszsxr8qbdxEEohTuBOrTifn25Au3PJBVpRMuWyCimv6782oRQB/cCdQuUZ5AsEdnx5EaiEpTCKdL94ZmMO/FGjzB9bkROVUeIIFTgSb21SAC/nK8Lsy1zPc9qzbrnrBCx2SZCLW0fLZr6t1PSdRLDZqWPsCH2gj7JJ5w4FSg7HRlkp55L4bTGqs/D2tLV7zuPl9tt7S7C+ap5GLcyT7QU0L98TZZgj0FLHy4Xn3+GFkj9PUFd5il8mYOD3kay+T+mmYLvj49WhfqKf3SFZnNtWqzRupDtVsdTdI+6dF/nhDXAk0gEwjzygdVrjDy83NGxQ7o0sz3h+OZv55mbPYpOQN02K17/44bs1AncA/sqpw9qhlTFXL05pwkQR+GFyaSFdPaIg4xaCX5ZneZnfl8qtYd+KHUMz77PhUI8aOT+mtTjNJKh6/RGxSLgm0TpU88rF09LylGGvJ7HdlD3TVVXmb3ef24XQniHPBj/TRr5yfpVCF73oFdVQO6KIurvPgpfn9TQdkRmaqNz5qS4+g9QppFeDgzNe+S6/lNFYiMZ8fFLhxvQADf8NDGDu6u6pxC+uvccLDm5FVY5sE//HTSc0ezUL70xW0VxVbYocwz/Ag0PlvDeI3ibZwNwcVbLEJf8Gou95wranB7hPoueDs3PrfAuXJnFSJmdE/V208nIUHhdPv//E1tvrnh4q1G/DP46Y/pJln3djHTB+syBHUQOG8CYeasLTtTyMJKsYe7KVfPTVQKYc4cDAY/PVH37v5qe4gNk3Kp6LWZCWN6C6YOH9fT+DvJaCPf01wRsQelxOrLu+wemaWivHAdjg4s3GD55LjT7QmZM/EH0OHv6/E/4F8FEgJ8CmTUSqud/ots1Hqy1vpzz9QP7KIkLMoZOXDwYsG68lJbWAGwszcaZRKiFVScwfNPdtHEOK2SnWuorPE/tbrsOH2LXwOB4Jp9tuc3WW4Pd8Jh40GHpVoAhSX4bIEwMTKcwpS1cGDAA+ELoAMF9Qk6SXdq0uB2p3/Rpgp8VQg9WIEAnDm+UeGdSJz5iTQ8C4TpmCS31fkvFbNWtPD/L7ov3Gx8KE0ep+G5Ozt/s/HpteWFFobBqmKrb8pAjUZJdal1Kk4hfWmK4UxhA+MP+l7wmPrE1dKpg7TPTdDr1Ty8x1Kbd0Nu9f58ZyBIdM7QtTKvie6cGp/T+Du5WeWd+odSj495NcVm0SpF88fofzlUJ5NyNNqrcHg35jo+P+X0sxEaXDo5bs6ocKP29jr/0fP1heUea12gxuWPVUniteJOyfIRWWpDxE6MoEUgDA6QvLrLiiJAmlG6PMcQ6UMOqmp8mw85PjtZ52Vv6fbEvurXn0q87799d71h/YHq09fczR7+IkLBfp2Vix+Ly2rP/vokigTCvP6xdXceC5GhZsEajeyhGtlD3bN9jJi9E+xwk3PknOvoORfuhX1sJyRy+mv+a0ZCC/+A+8o3P7MdPR9OXjk4Plu9aIIhLZ7NPpEugXCg9pUPq/bnszMpC4VBIx6eqRrRUzWgsxJPAxEjLhc3fn3BdfS862ppBGuW/+7f46cMDHneeYnV+8IWy3XLA8z2O5qk78w3segQXQKhplBsEM97uTnrD4+LcE63TYKsbXzTfRujrF2iNMUgk0r+2T75/MEyuxcHu3Hmv9TedF9i9ZfYvK5GlodrzbLvldRQK7Vxg7f8PUvLBfmbJU4tWrcwma2MG3UCYXBq+pl1lrNFvBVUwFaZ9JJgEFkcPpLFk4TglvLoa+2afQinY2evLQ91XOt96Zoq3/aCiZUAAY3JI5wWXbcwqUd73oKBpTZfQWHjmeuNPNqDfpyChXpo9T47Y3swuNvFr4DYgNLso1Yp2fK8qX/n6N/VEIppj2hzBjS/S8Rs8eAZKyIDv4KZjUOl6U1fK+TiLYuSR/Wg9MTdiNKnY8xvn4wP9ejbn9kI45OoKVUiwq+DiKF9Dc1bcxInZLeuQyrxDHHjc6ZQj+J5+/ErYe2Muy/4dfCrITJoFwgHbH7/q8QXJupb3nccNcwdHbtmflILwYV8M5vz03PEMxVh7HybNyZu/UITWws/6EQqQW/OTlw86T57lXCKHrEH+blpgvlKBj2k2vNyaidTdO7Wi1WJ31+SEs5KVnbPv7ISn2UjpN90ikH65xdTxgpnvXCY9E1XfPbrtMzwKjFYWT2+yFpLGqegYjlH+OCp2arZiSOyI3A+3wAAArRJREFUnKs+tdmFf5CPUoaWPm6YPjg2/Kc0WxaCMfHEK4AFJtBPjM/WDOqm/OPn9r1/cyLBgpucVbMSUh+wgrZRy2anQa6jIAXCxKolr/4yIWeA9rcfVeHAMRIU8TrxoomGxwdoWq4P0Sz31rkioX0i6ZhSqAL9RJ9Oir2/Sd170rn1sKPCIYAKigqZ6KkRurmj9YwP4RvcXSmXIg8bPxmZpOnVEBnCFgg17cQTPzlY9/hADY7Nv3e4prKGWo2CE7I1yyYbEvVEnzlO8uAsYb6ZhUxzv84KrbJVjoHuBWs0fUjslIHavzRp5LDWUjS+VsrR5P7aGcN0LZfQC58Zw2LzzZWImGmP6BAxNC7nIMTrCxy75P7idN2xi24vr+1R2wTp9KbWUatWsBwueXZDOWFCY3imcs18EyImCgW6TZ3bn1tQ/3+nnRwvLcIj05FZypE91VntIrWaoNLhm7O2vITp7CHNKP1weQor256iWaDb2Ot8x6+4880N3152R2iQpI4R9ewQ06+zcmimKt3ETlfVMsVVnpmryx31D9xZ69XiD5clt0lg5yJbhUB3UlThuVTsMZf/fCtlumRMIUdpBlmXVHmvDjG9Oii6pvGw/A3WRPOPyxMoLPdUOvzVzp9vdnxfH/A1FdlEMTKRUi5Wyn+8jxFpFeJkg7RNvDTNKDPqqJh/4G76d/9r/epsWBUBxvRS/8d0o5bVra6tXaDo4LTZvfmgo+V9YUsmGTIjUPgcBIoeWvvOVECIREkgEeALEAggAgQCiACBACJAIIAIEAggAgQCiACBACJAIIAIEAggAgQCiACBACJAIIAIEAggAgQCiACBACJAIIAIEAggAgQCiACBACJAIIAIEAggAgQCiACBACJAIIAIEAggAgQCiACBACJAIIAIEAggAgQCiACBACL+DgAA///Iabl9AAAABklEQVQDAOO5sKMTPRzNAAAAAElFTkSuQmCC")}
HEXSET = set("0123456789abcdefABCDEF-")
RIP_URL = os.environ.get("RIP_URL", "http://127.0.0.1:8081").rstrip("/")
CADENCE_VERSION = "2026.11.10"
METER_LOW_LATENCY = os.environ.get("METER_LOW_LATENCY", "1") != "0"   # desynchronized canvas: skip the compositor wait
METER_DELAY_MS = int(os.environ.get("METER_DELAY_MS", "0"))   # extra hold-back for the meters; the browser already adds ~100 ms
# Jivelite-Vis VU meter packs (a folder per meter, described by meta.json) - copy them in from piCorePlayer
SAVED_FILE = os.environ.get("SAVED_FILE", os.path.join(os.path.dirname(os.path.abspath(__file__)), "saved.json"))
SAVED_LOCK = threading.Lock()


def saved_read():
    try:
        with open(SAVED_FILE, encoding="utf-8") as f:
            d = json.load(f)
        return d if isinstance(d, dict) else {}
    except (OSError, ValueError):
        return {}


def saved_change(room, op, item):
    """Saved TuneIn stations / shows, one list per room (LMS player)."""
    key = str(item.get("key", "")).lower()
    if not room or op not in ("add", "del") or not re.fullmatch(r"[sp]\d+", key):
        return None
    kind = "stations" if key[0] == "s" else "shows"
    with SAVED_LOCK:
        d = saved_read()
        r = d.setdefault(room, {"stations": [], "shows": []})
        lst = [x for x in r.get(kind, []) if x.get("key") != key]
        if op == "add":
            keep = {k: str(item.get(k, ""))[:600] for k in ("url", "title", "sub", "icon", "type")}
            if not keep["url"]:
                return None
            lst.append(dict(keep, key=key))
        r[kind] = lst
        tmp = SAVED_FILE + ".tmp"
        try:
            with open(tmp, "w", encoding="utf-8") as f:
                json.dump(d, f, indent=1)
            os.replace(tmp, SAVED_FILE)
        except OSError:
            return None
        return {"stations": r.get("stations", []), "shows": r.get("shows", [])}


# SoundCloud: LMS's plugin sends no artist for the playing track, but its lists carry the uploader on each
# track's second line ("Title (3:49)\nMichael Cassette (2026)"). Cadence learns those as the lists pass through
# /lms and fills the gap in status replies, so every screen (kiosk, Fire Stick, PC) sees the name.
SC_FILE = os.environ.get("SC_FILE", os.path.join(os.path.dirname(os.path.abspath(__file__)), "soundcloud-artists.json"))
SC_LOCK = threading.Lock()
SC_ART = {}
SC_MAX = 6000


def _sc_load():
    try:
        with open(SC_FILE, encoding="utf-8") as f:
            d = json.load(f)
        if isinstance(d, dict):
            SC_ART.update({str(k): str(v) for k, v in d.items()})
    except (OSError, ValueError):
        pass


_sc_load()


def _sc_learn(items):
    new = {}
    for it in items or []:
        if not isinstance(it, dict):
            continue
        url = str((it.get("presetParams") or {}).get("favorites_url") or "")
        lines = [x.strip() for x in str(it.get("text") or "").split("\n") if x.strip()]
        if not url.startswith("soundcloud://") or len(lines) < 2:
            continue
        who = re.sub(r"\s*\(\d{4}\)\s*$", "", lines[1]).strip()
        title = re.sub(r"\s*\(\d+:\d{2}\)\s*$", "", lines[0]).strip()
        if not who or len(who) > 120:
            continue
        new[url] = who
        if title:
            new["t:" + title.lower()] = who
    if not new:
        return
    with SC_LOCK:
        if all(SC_ART.get(k) == v for k, v in new.items()):
            return
        for k in new:
            SC_ART.pop(k, None)              # re-insert: newest last, so the oldest go first when trimming
        SC_ART.update(new)
        while len(SC_ART) > SC_MAX:
            SC_ART.pop(next(iter(SC_ART)))
        tmp = SC_FILE + ".tmp"
        try:
            with open(tmp, "w", encoding="utf-8") as f:
                json.dump(SC_ART, f)
            os.replace(tmp, SC_FILE)
        except OSError:
            pass


def _sc_fill(tracks):
    changed = False
    for t in tracks or []:
        if not isinstance(t, dict) or t.get("artist"):
            continue
        url = str(t.get("url") or "")
        if not (url.startswith("soundcloud://") or t.get("album") == "SoundCloud"):
            continue
        who = SC_ART.get(url) or SC_ART.get("t:" + str(t.get("title") or "").strip().lower())
        if who:
            t["artist"] = who
            changed = True
    return changed


def sc_filter(payload, data):
    """Learn from SoundCloud lists and fill the artist into status replies; anything else passes untouched."""
    try:
        cmd = json.loads(payload).get("params", [None, []])[1]
        c0 = str(cmd[0]) if cmd else ""
        if c0 not in ("squeezecloud", "status"):
            return data
        res = json.loads(data)
        r = res.get("result") or {}
        if c0 == "squeezecloud":
            _sc_learn(r.get("item_loop") or r.get("loop_loop"))
            return data
        if SC_ART and _sc_fill(r.get("playlist_loop")):
            return json.dumps(res).encode()
    except Exception:
        pass
    return data


# Bluetooth add-on (cadence-bluetooth.sh): the player can send its sound to a Bluetooth speaker or radio,
# or give one Bluetooth device a room of its own in LMS (one Bluetooth device at a time).
# All the work is done by one root helper, allowed by /etc/sudoers.d/cadence-bt; Cadence only asks it.
BT_HELPER = os.environ.get("BT_HELPER", "/usr/local/bin/cadence-bt")
BT_SUDO = [] if os.environ.get("BT_NOSUDO") else ["sudo", "-n"]
BT_JOB = {"op": None, "mac": None, "msg": "", "at": 0.0}
BT_LOCK = threading.Lock()
BT_MAC_RE = re.compile(r"[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}")
BT_NAMES = {}


def bt_installed():
    return bool(PLAYER_MAC) and os.path.exists(BT_HELPER)


def _bt_run(args, timeout=10):
    try:
        r = subprocess.run(BT_SUDO + [BT_HELPER] + args, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout
    except Exception as e:
        return 1, str(e)


def bt_status():
    code, out = _bt_run(["status"], 10)
    try:
        st = json.loads(out)
    except ValueError:
        st = {"error": "The Bluetooth helper didn't answer"}
    for d in st.get("devices", []):
        if d.get("mac") and d.get("name"):
            BT_NAMES[d["mac"].upper()] = d["name"]
    with BT_LOCK:
        st["job"] = dict(BT_JOB) if BT_JOB["op"] or time.time() - BT_JOB["at"] < 8 else None
    return st


def bt_start(op, mac):
    """Run one helper action in the background; the screen follows it through /bt."""
    if op not in ("scan", "pair", "connect", "disconnect", "forget", "power-on", "power-off", "output", "room-on", "room-off", "link"):
        return False
    if op in ("pair", "connect", "disconnect", "forget", "room-on", "room-off", "link") and not BT_MAC_RE.fullmatch(mac or ""):
        return False
    if op == "output" and mac != "dac" and not BT_MAC_RE.fullmatch(mac or ""):
        return False
    with BT_LOCK:
        if BT_JOB["op"]:
            return False
        BT_JOB.update(op=op, mac=mac, msg="", at=time.time())

    def work():
        was = None
        if op in ("output", "connect", "disconnect", "forget", "power-off"):        # these can restart the player: carry on playing afterwards
            try:
                st = _lms_call(["status", "-", 1], PLAYER_MAC) or {}
                if st.get("mode") == "play":
                    was = float(st.get("time") or 0)
            except Exception:
                was = None
        code, out = _bt_run([op] + ([mac] if mac else []), 60)
        if was is not None and "Sound now goes" in (out or ""):
            for _ in range(30):                             # wait for the restarted player to rejoin LMS
                time.sleep(1)
                try:
                    if int((_lms_call(["connected", "?"], PLAYER_MAC) or {}).get("_connected", 0)):
                        break
                except Exception:
                    pass
            # LMS usually carries on by itself when the player rejoins; nudging it then would replay a
            # bit (a jump back). So only step in if it hasn't picked up again within a few seconds.
            resumed = False
            for _ in range(8):
                time.sleep(0.5)
                try:
                    st = _lms_call(["status", "-", 1], PLAYER_MAC) or {}
                    if st.get("mode") == "play" and float(st.get("time") or 0) >= was - 1:
                        resumed = True
                        break
                except Exception:
                    pass
            if not resumed:
                try:
                    _lms_call(["time", str(round(was, 1))] if was > 3 else ["play"], PLAYER_MAC)   # straight to the right place
                except Exception:
                    pass
        msg = (out or "").strip().splitlines()[-1:] if out else []
        with BT_LOCK:
            BT_JOB.update(op=None, msg=(msg[0] if msg else "")[:200], ok=(code == 0), done=op, at=time.time())
    threading.Thread(target=work, daemon=True).start()
    return True


METERS_DIR = os.environ.get("METERS_DIR", os.path.join(os.path.dirname(os.path.abspath(__file__)), "vumeters"))
METER_TYPES = {".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".webp": "image/webp"}


def meter_packs():
    """Jivelite-Vis 'frames' meters: single image, one image per channel, or discrete frames."""
    packs = []
    try:
        names = sorted(os.listdir(METERS_DIR))
    except OSError:
        return packs
    for d in names:
        base = os.path.join(METERS_DIR, d)
        try:
            with open(os.path.join(base, "meta.json"), encoding="utf-8", errors="replace") as f:
                m = json.load(f)
        except (OSError, ValueError):
            continue
        if m.get("kind") != "vumeter" or m.get("vutype") != "frames":
            continue                                   # composite ("compose1") meters aren't supported yet
        fmt = str(m.get("format") or m.get("format:") or "singleimage").lower()   # the fork's docs spell it both ways
        files = [x for x in ((m.get("files") or {}).get("frames") or [])
                 if isinstance(x, str) and os.path.isfile(os.path.join(base, x))]
        if not files:
            continue
        url = lambda x: "/meters/" + quote(d) + "/" + quote(x)
        fc = int(m.get("framecount") or 0)
        if fmt == "discrete":
            if fc and len(files) >= 2 * fc:            # twice the frame count: first set left, second set right
                left, right = files[:fc], files[fc:2 * fc]
            else:
                left, right = files[:fc or len(files)], None
            if len(left) < 2:
                continue
            packs.append({"id": d, "name": m.get("name") or d, "format": "discrete", "framecount": len(left),
                          "left": [url(x) for x in left], "right": [url(x) for x in right] if right else None})
        else:                                          # all frames side by side in one image (optionally one per channel)
            packs.append({"id": d, "name": m.get("name") or d, "format": "strip", "framecount": fc or 25,
                          "left": url(files[0]), "right": url(files[1]) if len(files) > 1 else None})
    return packs


# ---------------------------------------------------------------------------
# Full-screen now playing: the audio path, and live levels for the meters.
# Levels come from Squeezelite's visualiser export (-v): a shared-memory ring
# of 16-bit stereo samples, written as the audio goes out (output_vis.c).
# ---------------------------------------------------------------------------
def output_info():
    opts = _conf_value("/etc/cadence-player.conf", "SQUEEZELITE_OPTS")
    m = re.search(r"-o\s+(\S+)", opts)
    dev = m.group(1) if m else ""
    card = re.search(r"CARD=([^,\s]+)", dev)
    bt = re.search(r"bluealsa:.*DEV=([0-9A-Fa-f:]{17})", dev)
    if not bt and dev == "default":                          # the PipeWire build: the device is in the add-on's own config
        bt = re.search(r"([0-9A-Fa-f:]{17})", _conf_value("/etc/cadence-bt.conf", "BT_DEVICE") or "")
    if bt:                                                    # the Bluetooth add-on sends the sound to a speaker / radio
        if bt.group(1).upper() not in BT_NAMES and bt_installed():
            try:
                bt_status()                                   # learn the speaker's name once
            except Exception:
                pass
        return {"mode": "bluetooth", "dac": BT_NAMES.get(bt.group(1).upper()) or "Bluetooth",
                "visualiser": bool(re.search(r"(^|\s)-v(\s|$)", opts)),
                "levels": bool(PLAYER_MAC) and os.path.exists(_vis_path()), "delay_ms": METER_DELAY_MS}
    return {
        "mode": "bitperfect" if dev.startswith("hw:") else ("standard" if dev else "unknown"),
        "dac": card.group(1) if card else (dev or None),
        "visualiser": bool(re.search(r"(^|\s)-v(\s|$)", opts)),
        "levels": bool(PLAYER_MAC) and os.path.exists(_vis_path()),
        "delay_ms": METER_DELAY_MS,
    }


def _vis_path():
    return "/dev/shm/squeezelite-" + PLAYER_MAC.lower()


class VisReader:
    """Reads Squeezelite's visualiser ring. Layout found from the file itself:
    [rwlock][u32 buf_size=16384][u32 buf_index][bool running][u32 rate][time_t updated][s16 buffer x 16384]"""
    BUF = 16384

    def __init__(self):
        self.mm = None
        self.ino = None

    def _open(self):
        path = _vis_path()
        st = os.stat(path)
        if self.mm is not None and st.st_ino == self.ino:
            return
        self.close()
        with open(path, "rb") as f:
            self.mm = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
        self.ino = st.st_ino
        size = len(self.mm)
        self.buf_off = size - 2 * self.BUF
        head = self.mm[:self.buf_off]
        bs = next(o for o in range(0, self.buf_off - 12, 4) if struct.unpack_from("<I", head, o)[0] == self.BUF)
        self.idx_off, self.run_off, self.rate_off = bs + 4, bs + 8, bs + 12
        self.upd_off, self.upd_fmt = (self.buf_off - 8, "<q") if self.buf_off - (self.rate_off + 4) >= 8 else (self.buf_off - 4, "<i")

    def close(self):
        try:
            if self.mm is not None:
                self.mm.close()
        except Exception:
            pass
        self.mm = None

    def frame(self, frames=2048, pcm=False):          # 2048 samples per channel, exactly as JiveLite measures
        """Levels over the most recent `frames` stereo frames (plus the raw samples on request)."""
        try:
            self._open()
        except Exception:
            self.close()
            return {"avail": False}
        mm = self.mm
        running = mm[self.run_off] != 0
        rate = struct.unpack_from("<I", mm, self.rate_off)[0] or 44100
        updated = struct.unpack_from(self.upd_fmt, mm, self.upd_off)[0]
        if not running or time.time() - updated > 2:
            return {"avail": True, "run": False, "rate": rate}
        idx = struct.unpack_from("<I", mm, self.idx_off)[0] % self.BUF
        n = frames * 2
        start = (idx - n) % self.BUF
        a = array.array("h")
        if start < idx:
            a.frombytes(mm[self.buf_off + 2 * start:self.buf_off + 2 * idx])
        else:
            a.frombytes(mm[self.buf_off + 2 * start:self.buf_off + 2 * self.BUF])
            a.frombytes(mm[self.buf_off:self.buf_off + 2 * idx])
        L, R = a[0::2], a[1::2]

        def db(x):
            return round(20 * math.log10(x), 2) if x > 0 else -120.0
        rms = [db(math.sqrt(sum(v * v for v in ch) / len(ch)) / 32768) if len(ch) else -120.0 for ch in (L, R)]
        pk = [db(max(max(ch), -min(ch)) / 32768) if len(ch) else -120.0 for ch in (L, R)]
        out = {"avail": True, "run": True, "rate": rate, "rms": rms, "pk": pk}
        if pcm:                                          # stereo samples, for the kiosk spectrum looks
            out["st"] = base64.b64encode(a.tobytes()).decode()
        return out

# ---------------------------------------------------------------------------
# Browser players: a browser can join LMS as a real player (Slimproto), so LMS's own sync
# engine keeps it in step with the hi-fi and every other room, with the main Pi as the clock.
# Cadence speaks the player protocol for the browser, asks LMS for plain PCM, and stamps
# every chunk with when it should be heard (Pi clock). The browser plays to the stamps and
# reports how closely it manages, so what LMS is told is what is really being heard.
# A device's own speaker delay (a TV, a soundbar) is set in LMS: Player settings > Audio >
# Player Audio Delay, exactly as for any other player.
# ---------------------------------------------------------------------------
PCM_RATES = {b"0": 11025, b"1": 22050, b"2": 32000, b"3": 44100, b"4": 48000, b"5": 8000,
             b"6": 12000, b"7": 16000, b"8": 24000, b"9": 96000}
PCM_SIZES = {b"0": 1, b"1": 2, b"2": 3, b"3": 4}
MPG123 = shutil.which("mpg123")   # LMS has no MP3-to-PCM converter of its own, so MP3s are decoded here
START_LEAD = 0.5          # seconds between "start" and the first sample being heard (network cushion)
BP_MAC_RE = re.compile(r"02:ca:de(:[0-9a-f]{2}){3}")


def bp_now_ms():
    return time.time() * 1000.0


def jiffies_to_ms(j):
    """LMS gives start times in our own 32-bit millisecond clock: map back to full time."""
    n = bp_now_ms()
    diff = (int(j) - int(n)) & 0xFFFFFFFF
    if diff >= 0x80000000:
        diff -= 0x100000000
    return n + diff


class BrowserPlayer:
    """One browser = one LMS player. Uses a thread rather than being one (Python 3.13 added Thread._handle)."""

    def __init__(self, lms_host, mac, name, log=None):
        self.thread = threading.Thread(target=self.run, daemon=True, name="bp-" + name)
        self.status = "Connecting to LMS…"
        self.host, self.mac, self.name = lms_host, mac, name
        self.log = log or (lambda *a: print("[browser player]", name, *a, flush=True))
        self.sock = None
        self.out = queue.Queue(maxsize=4000)     # frames for the browser: (kind, rate, t_ms, bytes)
        self.alive = True
        self.gain = 1.0
        self.mp3, self.dec, self.autostart, self.sample_size, self.endian = False, None, b"1", 2, b"1"
        self._reset_stream()
        self.state = "stopped"                   # stopped | buffering | playing | paused
        self.t0 = None                           # Pi-clock ms when sample 0 of the timeline is heard
        self.pause_at = None                     # Pi-clock ms when paused (position frozen)
        self.resume_at = None
        self.track_starts = []                   # timeline frame where each queued track begins
        self.started_reported = 0
        self.lag_ms = 0.0                        # how late the browser really plays against the stamps (its reports)
        self.report = {}
        self.detached_at = None
        self.gen = 0

    def start(self):
        self.thread.start()

    def join(self, timeout=None):
        self.thread.join(timeout)

    def _status(self, text):
        self.status = text
        self.push(4, 0, 0.0, text.encode())

    def _reset_stream(self):
        self.rate, self.frames_sent, self.chunks = 44100, 0, []   # chunks: (first_frame, bytes, frame size, kind)
        self.fb, self.kind = 4, 1
        self.carry = b""                                           # a partial sample between reads (this stream only)
        self.http = None
        self.http_done = True
        self.bytes_rx = 0

    def played_frames(self):
        """Frames really heard so far: the timeline, less how late the browser says it is playing."""
        if self.t0 is None:
            return 0
        ref = self.pause_at if self.pause_at is not None else bp_now_ms() - self.lag_ms
        return max(0, min(self.frames_sent, int((ref - self.t0) * self.rate / 1000.0)))

    # ------------------------------------------------------------------ slimproto out
    def _send(self, op, payload):
        try:
            self.sock.sendall(op + struct.pack(">I", len(payload)) + payload)
        except OSError:
            self.alive = False

    def _helo(self):
        mac = bytes(int(x, 16) for x in self.mac.split(":"))
        caps = (b"Model=squeezelite,AccuratePlayPoints=1,HasDigitalOut=1,Firmware=v1.9-cadence,"
                b"ModelName=Cadence browser,MaxSampleRate=96000,pcm" + (b",mp3" if MPG123 else b""))
        body = struct.pack(">BB6s16sHQ2s", 12, 0, mac, b"\0" * 16, 0x4000, 0, b"en") + caps
        self._send(b"HELO", body)

    def stat(self, event, server_ts=0):
        played = self.played_frames()
        elapsed_ms = int(self._track_elapsed_ms(played))
        buffered = max(0, self.frames_sent - played) * self.fb
        body = struct.pack(">4sBBBIIIIHIIIIHIIH", event, 0, 0, 0,
                           2 * 1024 * 1024, min(buffered, 2 * 1024 * 1024),
                           (self.bytes_rx >> 32) & 0xFFFFFFFF, self.bytes_rx & 0xFFFFFFFF, 0xFFFF,
                           int(bp_now_ms()) & 0xFFFFFFFF, 4 * 1024 * 1024, min(buffered, 4 * 1024 * 1024),
                           elapsed_ms // 1000, 0, elapsed_ms & 0xFFFFFFFF, server_ts & 0xFFFFFFFF, 0)
        self._send(b"STAT", body)

    def _track_elapsed_ms(self, played):
        start = 0
        for s in self.track_starts:
            if s <= played:
                start = s
        return (played - start) * 1000.0 / self.rate

    # ------------------------------------------------------------------ browser out
    def push(self, kind, rate=0, t=0.0, data=b""):
        try:
            self.out.put_nowait((kind, rate, t, data))
        except queue.Full:
            pass

    def attach(self):
        """A browser (re)connects: give it everything from the current play position."""
        while not self.out.empty():
            try:
                self.out.get_nowait()
            except queue.Empty:
                break
        self.push(3, 0, self.gain)
        self.push(4, 0, 0.0, self.status.encode())
        if self.state == "playing":
            self._resume(bp_now_ms() + START_LEAD * 1000)

    def on_report(self, r):
        """What the browser really managed: its average scheduling error (ms, + = late)."""
        try:
            self.lag_ms = max(-200.0, min(200.0, float(r.get("err", 0))))
        except (TypeError, ValueError):
            pass
        self.report = r

    # ------------------------------------------------------------------ main loop
    def run(self):
        try:
            self.sock = socket.create_connection((self.host, LMS_SLIMPROTO), timeout=10)
            self.sock.settimeout(0.05)
            self._helo()
            self._send(b"SETD", b"\0" + self.name.encode() + b"\0")   # our name, straight away (as squeezelite does)
            self.log("connected to LMS as", self.name, self.mac)
            self._status("Connected to LMS as “" + self.name + "”"
                         + ("" if MPG123 else " · MP3s need mpg123 on the main Pi: sudo apt install mpg123"))
            buf, last_t = b"", 0.0
            while self.alive:
                try:
                    d = self.sock.recv(65536)
                    if not d:
                        break
                    buf += d
                except socket.timeout:
                    pass
                while len(buf) >= 2:
                    n = struct.unpack(">H", buf[:2])[0]
                    if len(buf) < 2 + n:
                        break
                    try:
                        self._on_msg(buf[2:6], buf[6:2 + n])
                    except Exception as e:                    # one odd message must never end the connection
                        self.log("skipped a message", buf[2:6], repr(e))
                    buf = buf[2 + n:]
                self._pump_http()
                self._tick()
                if time.time() - last_t > 1.0:            # heartbeat, like squeezelite
                    self.stat(b"STMt"); last_t = time.time()
        except OSError as e:
            self.log("LMS connection ended:", e)
            self._status("Can’t reach LMS at " + str(self.host) + " (" + (e.strerror or str(e)) + ")")
        except Exception as e:
            self.log("stopped:", repr(e))
            self._status("Player stopped: " + repr(e))
        finally:
            self.alive = False
            self._dec_close()
            try:
                self.sock and self.sock.close()
            except OSError:
                pass

    # ------------------------------------------------------------------ commands from LMS
    def _on_msg(self, op, p):
        if op == b"strm":
            self._strm(p)
        elif op == b"audg" and len(p) >= 18:
            self.gain = struct.unpack(">I", p[10:14])[0] / 65536.0   # new left gain, 16.16 fixed point
            self.push(3, 0, self.gain)
        elif op == b"setd" and p[:1] == b"\0" and len(p) == 1:      # name query
            self._send(b"SETD", b"\0" + self.name.encode() + b"\0")

    def _strm(self, p):
        cmd, autostart, fmt = p[0:1], p[1:2], p[2:3]
        size, rate, endian = p[3:4], p[4:5], p[6:7]
        rgain = struct.unpack(">I", p[14:18])[0]                     # also: a time or interval, by command
        port, ip = struct.unpack(">HI", p[18:24])
        req = p[24:]
        if cmd == b"t":                                       # status request: echo the server timestamp
            self.stat(b"STMt", rgain)
        elif cmd in (b"q", b"f"):                             # stop + flush
            self._bp_stop(); self.stat(b"STMf")
        elif cmd == b"p":
            if rgain:                                         # sync correction: hold back this many ms, then carry on
                self._shift(rgain)
            elif self.state == "playing":                     # a real pause
                self.pause_at = bp_now_ms() - self.lag_ms; self.state = "paused"; self.push(2)
                self.stat(b"STMp")
        elif cmd == b"u":                                     # unpause / start, optionally at jiffies rgain (synced start)
            when = jiffies_to_ms(rgain) if rgain else bp_now_ms() + 150
            if self.state == "paused":
                self._resume(when); self.stat(b"STMr")
            elif self.state == "buffering" and self.t0 is None:
                self._bp_start(when); self.stat(b"STMr")
        elif cmd == b"a":                                     # sync correction: skip ahead rgain ms
            if rgain:
                self._shift(-float(rgain))
        elif cmd == b"s":
            if fmt not in (b"p", b"m") or (fmt == b"m" and not MPG123):
                self.stat(b"STMn"); return
            self.mp3 = fmt == b"m"
            fresh = self.t0 is None or self.state == "stopped"
            if fresh:
                self._reset_stream()                          # a new session: a new timeline from sample 0
            self.rate = PCM_RATES.get(rate, 44100)
            self.sample_size = PCM_SIZES.get(size, 2)
            self.endian = endian
            host = self.host if ip == 0 else socket.inet_ntoa(struct.pack(">I", ip))
            self._open_http(host, port, req)
            self.autostart = autostart
            if fresh:
                self.t0 = None
                self.state = "buffering"
                self.track_starts = [0]
                self.started_reported = 0
            else:
                self.track_starts.append(self.frames_sent)      # gapless: the next track follows on the same timeline

    def _open_http(self, host, port, req):
        try:
            h = socket.create_connection((host, port), timeout=10)
            h.sendall(req)
            h.settimeout(0.0)
            self.http, self.http_hdr, self.http_done, self.hbuf = h, b"", False, b""
            self.carry = b""                                   # a cut-off stream's leftover bytes belong to nothing (no hiss)
            self._dec_close()
            if self.mp3:                                       # MP3: decode here with mpg123 (WAV out)
                self.dec = subprocess.Popen([MPG123, "-q", "--stereo", "-e", "s16", "-w", "-", "-"],
                                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
                os.set_blocking(self.dec.stdin.fileno(), False); os.set_blocking(self.dec.stdout.fileno(), False)
                self.dec_in, self.dec_hdr, self.http_eof = b"", b"", False
            self.stat(b"STMc")
        except OSError as e:
            self.log("stream connect failed", e); self.stat(b"STMn")

    def _dec_close(self):
        d = self.dec
        if d:
            for f in (d.stdin, d.stdout):
                try:
                    f.close()
                except OSError:
                    pass
            try:
                d.kill(); d.wait(timeout=1)
            except Exception:
                pass
        self.dec = None

    def _pump_mp3(self):
        """MP3: LMS's stream -> mpg123 -> WAV header (rate) -> the same PCM path as everything else."""
        if not self.http_eof and len(self.dec_in) < 256 * 1024:
            try:
                d = self.http.recv(65536)
                if d:
                    self.bytes_rx += len(d)
                    if self.http_hdr is not None:
                        self.hbuf += d
                        if b"\r\n\r\n" in self.hbuf:
                            _, d = self.hbuf.split(b"\r\n\r\n", 1); self.http_hdr = None; self.stat(b"STMh")
                        else:
                            d = b""
                    self.dec_in += d
                else:
                    self.http_eof = True
            except BlockingIOError:
                pass
            except OSError:
                self.http_eof = True
        if self.dec_in:
            try:
                n = os.write(self.dec.stdin.fileno(), self.dec_in); self.dec_in = self.dec_in[n:]
            except BlockingIOError:
                pass
            except OSError:
                self.dec_in = b""
        if self.http_eof and not self.dec_in and not self.dec.stdin.closed:
            try:
                self.dec.stdin.close()
            except OSError:
                pass
        if self.frames_sent - self.played_frames() > 8 * self.rate:
            return
        try:
            out = os.read(self.dec.stdout.fileno(), 65536)
        except BlockingIOError:
            return
        if not out:                                                       # decoder finished: track decoded
            self.http_done = True; self._dec_close()
            try:
                self.http.close()
            except OSError:
                pass
            self.stat(b"STMd")
            return
        if self.dec_hdr is not None:                                      # WAV header: sample rate and format
            self.dec_hdr += out
            i = self.dec_hdr.find(b"data")
            if i < 0 or len(self.dec_hdr) < i + 8:
                return
            f = self.dec_hdr.find(b"fmt ")
            if f >= 0:
                self.rate = struct.unpack_from("<I", self.dec_hdr, f + 12)[0] or self.rate
            out = self.dec_hdr[i + 8:]; self.dec_hdr = None
            self.sample_size, self.endian = 2, b"1"
        self._take_pcm(out)

    def _pump_http(self):
        """Read audio from LMS while we're less than ~8 s ahead of what's being heard."""
        if not self.http or self.http_done:
            return
        if self.dec:
            return self._pump_mp3()
        if self.frames_sent - self.played_frames() > 8 * self.rate:
            return
        try:
            d = self.http.recv(65536)
        except BlockingIOError:
            return
        except OSError:
            d = b""
        if not d:                                             # stream finished
            self.http_done = True
            try:
                self.http.close()
            except OSError:
                pass
            self.stat(b"STMd")
            return
        self.bytes_rx += len(d)
        if self.http_hdr is not None:
            self.hbuf += d
            if b"\r\n\r\n" not in self.hbuf:
                return
            _, d = self.hbuf.split(b"\r\n\r\n", 1)
            self.http_hdr = None
            self.stat(b"STMh")
        self._take_pcm(d)

    def _take_pcm(self, d):
        """LMS's PCM -> the browser: 16-bit stays 16-bit; 24/32-bit keeps 24 bits (full hi-res resolution)."""
        ss = self.sample_size
        fb = ss * 2                                          # bytes per stereo frame from LMS
        d = self.carry + d
        whole = len(d) - (len(d) % fb)
        d, self.carry = d[:whole], d[whole:]
        big = self.endian == b"0"
        if ss == 2:
            self.fb, self.kind = 4, 1
            if big:
                a = bytearray(d); a[0::2], a[1::2] = d[1::2], d[0::2]; d = bytes(a)
        elif ss in (3, 4):                                   # keep the top 24 bits of each sample, little-endian
            self.fb, self.kind = 6, 5
            n = len(d) // ss; a = bytearray(n * 3)
            if big:
                a[0::3], a[1::3], a[2::3] = d[2::ss], d[1::ss], d[0::ss]
            else:
                a[0::3], a[1::3], a[2::3] = d[ss - 3::ss], d[ss - 2::ss], d[ss - 1::ss]
            d = bytes(a)
        else:
            return
        if not d:
            return
        first = self.frames_sent
        self.chunks.append((first, d, self.fb, self.kind))
        self.frames_sent += len(d) // self.fb
        if self.t0 is None and self.state == "buffering" and self.autostart in (b"1", b"3"):
            if self.frames_sent >= self.rate // 2:             # half a second buffered: start
                self._bp_start(bp_now_ms() + START_LEAD * 1000)
        if self.t0 is not None and self.state == "playing":
            self.push(self.kind, self.rate, self.t0 + first * 1000.0 / self.rate, d)
        if self.state == "buffering" and self.autostart in (b"0", b"2") and self.frames_sent >= self.rate // 2:
            self.stat(b"STMl")                                 # buffer ready: LMS sends 'u' with a start time (sync)
            self.autostart = b"x"

    def _push_from(self, played):
        """(Re)send everything from timeline frame 'played' on, stamped on the current timeline."""
        for first, d, fb, kind in self.chunks:
            end = first + len(d) // fb
            if end <= played:
                continue
            if first < played:                                # cut the chunk at that point (by its own format)
                d = d[(played - first) * fb:]; first = played
            self.push(kind, self.rate, self.t0 + first * 1000.0 / self.rate, d)

    def _bp_start(self, when_ms):
        self.t0, self.state, self.pause_at = when_ms, "playing", None
        self._push_from(0)

    def _resume(self, when_ms, played=None):
        played = self.played_frames() if played is None else played
        self.t0 = when_ms - played * 1000.0 / self.rate        # shift the timeline: carry on where we stopped
        self.pause_at, self.state = None, "playing"
        self._push_from(played)

    def _shift(self, ms):
        """LMS's sync corrections: + holds the audio back ms (a tiny pause), - skips ahead ms. No pause reported."""
        if self.state != "playing" or self.t0 is None:
            return
        held = self.played_frames()
        self.t0 += ms
        self.push(2)                                          # drop what the browser has queued, then resend on the new timing
        self._push_from(held if ms > 0 else self.played_frames())

    def _bp_stop(self):
        self._dec_close()
        if self.http:
            try:
                self.http.close()
            except OSError:
                pass
        self._reset_stream()
        self.t0, self.pause_at, self.state, self.resume_at = None, None, "stopped", None
        self.track_starts, self.started_reported = [], 0
        self.push(2)

    def _tick(self):
        """Report track starts (STMs) as they're reached, and the end of output (STMu)."""
        if self.state == "playing":
            played = self.played_frames()
            while self.started_reported < len(self.track_starts) and played >= self.track_starts[self.started_reported]:
                self.started_reported += 1; self.stat(b"STMs")
            if self.http_done and played >= self.frames_sent and self.frames_sent:
                self.state = "stopped"; self.stat(b"STMu")
            while self.chunks and self.chunks[0][0] + len(self.chunks[0][1]) // self.chunks[0][2] < played - 10 * self.rate:
                self.chunks.pop(0)                              # keep memory bounded: drop audio 10 s behind


LMS_HOST = urlparse(LMS).hostname or "127.0.0.1"
LMS_SLIMPROTO = int(os.environ.get("LMS_SLIMPROTO_PORT", "3483"))
BP, BP_LOCK = {}, threading.Lock()


def bp_reaper():
    """Release a browser's player from LMS a minute after its page goes away."""
    while True:
        time.sleep(10)
        with BP_LOCK:
            for mac, pl in list(BP.items()):
                if not pl.alive or (pl.detached_at and time.time() - pl.detached_at > 60):
                    pl.alive = False
                    BP.pop(mac, None)


threading.Thread(target=bp_reaper, daemon=True).start()


# Settings -> Power. Exactly these commands are allowed by /etc/sudoers.d/cadence-power
# (installed by cadence-kiosk.sh); they only run when asked from the player's own screen.
SYSTEMCTL = "/usr/bin/systemctl"
POWER_CMDS = {
    "shutdown":    [SYSTEMCTL, "poweroff"],
    "reboot":      [SYSTEMCTL, "reboot"],
    "restart-app": [SYSTEMCTL, "--no-block", "restart", "cadence-kiosk"],
}


def _read(path):
    try:
        with open(path, errors="replace") as f:
            return f.read().replace("\x00", "").strip()
    except OSError:
        return ""


def _conf_value(path, key):
    for line in _read(path).splitlines():
        if line.startswith(key + "="):
            return line.split("=", 1)[1].strip().strip('"')
    return ""


def _lms_call(cmd, pid="-", timeout=2.5):
    body = json.dumps({"id": 1, "method": "slim.request", "params": [pid, cmd]}).encode()
    req = urllib.request.Request(LMS, data=body, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read()).get("result") or {}


def _rip_call(path, body=None, timeout=1.5):
    try:
        req = urllib.request.Request(RIP_URL + path, data=body, method="POST" if body is not None else "GET",
                                     headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.loads(r.read())
    except Exception:
        return None


def _disk(path):
    try:
        u = shutil.disk_usage(path)
        return {"path": path, "total": u.total, "used": u.used, "free": u.free, "dev": os.stat(path).st_dev}
    except OSError:
        return None


def _ips():
    try:
        out = subprocess.run(["hostname", "-I"], capture_output=True, text=True, timeout=2).stdout.split()
    except Exception:
        out = []
    return [a for a in out if ":" not in a] or out


def system_info():
    """Everything Settings -> System shows. Each part fails soft on its own."""
    up = _read("/proc/uptime").split()
    t = _read("/sys/class/thermal/thermal_zone0/temp")
    mem = {}
    for line in _read("/proc/meminfo").splitlines():
        k, _, v = line.partition(":")
        if v.split():
            mem[k] = int(v.split()[0]) * 1024
    info = {
        "version": CADENCE_VERSION, "hostname": socket.gethostname(), "ips": _ips(),
        "model": _read("/proc/device-tree/model") or platform.machine(),
        "os": _conf_value("/etc/os-release", "PRETTY_NAME"), "kernel": platform.release(),
        "uptime": int(float(up[0])) if up else None,
        "temp": round(int(t) / 1000, 1) if t.isdigit() else None,
        "memory": {"total": mem.get("MemTotal"), "available": mem.get("MemAvailable")},
        "disk": _disk("/"),
    }
    lms = {"url": BASE, "ok": False}
    player = {"mac": PLAYER_MAC or None, "name": None, "connected": None}
    try:
        r = _lms_call(["serverstatus", 0, 99])
        lms.update(ok=True, version=r.get("version"), albums=r.get("info total albums"),
                   tracks=r.get("info total songs"), artists=r.get("info total artists"))
        me = next((p for p in r.get("players_loop") or []
                   if PLAYER_MAC and str(p.get("playerid", "")).lower() == PLAYER_MAC.lower()), None)
        if PLAYER_MAC:
            player.update(name=me.get("name") if me else None,
                          connected=bool(me and str(me.get("connected", "0")) == "1"))
    except Exception:
        pass
    info["lms"], info["player"] = lms, player
    rs = _rip_call("/status")
    rip_dir = _conf_value("/etc/cadence-ripper.conf", "RIP_DIR")
    info["ripper"] = {"installed": rs is not None or bool(rip_dir), "running": rs is not None,
                      "state": (rs or {}).get("state"), "dir": rip_dir or None,
                      "disk": _disk(rip_dir) if rip_dir else None}
    return info
RIP_GET = ("/status", "/history", "/cover")
RIP_POST = ("/start", "/cancel", "/eject", "/lookup", "/covers")

PAGE = r'''<!DOCTYPE html>
<html lang="en"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<script>try{ document.documentElement.dataset.cover=localStorage.getItem("cadence.cover")||"m"; document.documentElement.dataset.accent=localStorage.getItem("cadence.accent")||"amber"; }catch(e){ document.documentElement.dataset.cover="m"; }</script>
<title>Cadence</title>
<link rel="icon" type="image/svg+xml" href="/favicon.svg"><link rel="icon" type="image/png" sizes="192x192" href="/icon-192.png">
<link rel="apple-touch-icon" href="/apple-touch-icon.png"><meta name="apple-mobile-web-app-title" content="Cadence"><meta name="theme-color" content="#17181a">
<link rel="stylesheet" href="/fonts.css">
<style>
  :root{--bg:#17181a;--line:#2c2f33;--line-2:#3a3e43;--ink:#ece7dd;--ink-2:#9a968d;
        --ink-3:#6b6862;--amber:#e6a94b;--amber-dim:#8a6c34;--on-accent:#1a1400;--accent-rgb:230,169,75;--accent-tint:#2e2a22;--sans:'Space Grotesk',system-ui,sans-serif;
        --mono:'IBM Plex Mono',ui-monospace,monospace;--bar:76px;--hdr:60px;}
  *{box-sizing:border-box} html,body{margin:0}
  body{background:var(--bg);color:var(--ink);font-family:var(--sans);-webkit-font-smoothing:antialiased;padding-bottom:var(--bar)}
  .screen{max-width:1400px;margin:0 auto;min-height:100vh}
  .bar{display:flex;align-items:center;justify-content:space-between;padding:16px 28px;
       border-bottom:1px solid var(--line);position:sticky;top:0;background:var(--bg);z-index:5}
  .brand{font-weight:600;letter-spacing:.18em;font-size:15px} .brand .dot{color:var(--amber)}
  .status{font-family:var(--mono);font-size:12px;color:var(--ink-2)}
  .brandrow{display:flex;align-items:center;gap:22px;min-width:0}
  @media (max-width:560px){ .brandrow{gap:12px} .navseg button{padding:6px 11px} .bar .status{display:none} }   /* phone-width: the count gives way to the switch */
  .navseg{display:inline-flex;gap:2px;padding:3px;border:1px solid var(--line);border-radius:10px;background:rgba(23,24,26,.6)}
  .navseg button{border:0;background:none;color:var(--ink-2);font:500 13.5px var(--sans);padding:6px 14px;border-radius:7px;cursor:pointer}
  .navseg button[aria-pressed="true"]{background:#2a2c30;color:var(--ink)}
  /* rooms: which LMS player this screen controls, and linking rooms together */
  .barR{display:flex;align-items:center;gap:16px;min-width:0}
  .roombtn{display:inline-flex;align-items:center;gap:8px;height:36px;padding:0 10px 0 12px;border:1px solid var(--line);border-radius:10px;
           background:rgba(23,24,26,.6);color:var(--ink);font:500 13.5px var(--sans);cursor:pointer;max-width:240px;min-width:0}
  .roombtn:hover{border-color:var(--line-2)} .roombtn[hidden]{display:none}
  .roombtn svg{width:16px;height:16px;flex:0 0 auto} .roombtn .ic{color:var(--amber)} .roombtn .chev{opacity:.55;width:13px;height:13px}
  .roombtn .nm{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .roombtn .plus{font:500 11.5px var(--mono);color:var(--on-accent);background:var(--amber);border-radius:6px;padding:1px 6px}
  #rooms{position:fixed;inset:0;z-index:50;display:flex;align-items:center;justify-content:center;background:rgba(10,10,11,.72);
         backdrop-filter:blur(6px);-webkit-backdrop-filter:blur(6px);opacity:0;pointer-events:none;transition:opacity .2s ease}
  #rooms.open{opacity:1;pointer-events:auto}
  #rooms .rbox{width:min(640px,94vw);max-height:88vh;display:flex;flex-direction:column;border:1px solid var(--line-2);border-radius:18px;background:#1d1f22;
               transform:scale(.97);transition:transform .2s ease;overflow:hidden}
  #rooms.open .rbox{transform:none}
  #rooms .rtop{display:flex;align-items:center;justify-content:space-between;padding:18px 18px 6px 22px}
  #rooms .rtop h2{margin:0;font-size:18px;font-weight:600}
  #rooms .rhint{padding:0 22px 12px;font-size:12.5px;line-height:1.5;color:var(--ink-3)} #rooms .rhint b{color:var(--ink-2);font-weight:500}
  #rooms .rlist{overflow-y:auto;padding:0 10px 12px;overscroll-behavior:contain}
  .room{display:flex;align-items:center;gap:14px;padding:12px;border-top:1px solid var(--line)}
  .room:first-child{border-top:0}
  .room .pick{flex:1;min-width:0;display:flex;align-items:center;gap:14px;border:0;background:none;color:inherit;text-align:left;padding:0;cursor:pointer;font:inherit}
  .room .ri{width:40px;height:40px;border-radius:10px;flex:0 0 auto;display:flex;align-items:center;justify-content:center;background:#26282c;color:var(--ink-2)}
  .room .ri svg{width:20px;height:20px}
  .room.cur .ri{background:var(--accent-tint);color:var(--amber);box-shadow:inset 0 0 0 1px var(--amber)}
  .room .rn{font-size:15.5px;font-weight:500;display:flex;align-items:center;gap:8px;min-width:0}
  .room .rn span{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .room .tag{font:500 10.5px var(--mono);letter-spacing:.04em;text-transform:uppercase;padding:2px 7px;border-radius:5px;border:1px solid var(--line-2);color:var(--ink-2);flex:0 0 auto}
  .room.cur .tag.here{border-color:var(--amber);color:var(--amber)}
  .room .tag.link{background:var(--amber);border-color:var(--amber);color:var(--on-accent)}
  .room .rs{font-size:12.5px;color:var(--ink-2);margin-top:3px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .room.off{opacity:.45} .room.off .pick{cursor:default}
  .room .acts{display:flex;gap:6px;flex:0 0 auto}
  .room .acts button{height:36px;padding:0 13px;border-radius:9px;border:1px solid var(--line-2);background:#232528;color:var(--ink);font:500 13px var(--sans);cursor:pointer}
  .room .acts button:hover{border-color:var(--amber)}
  .room .acts button.pri{background:var(--amber);border-color:var(--amber);color:var(--on-accent)}
  .room .acts button:disabled{opacity:.4;cursor:default}
  .rq{display:inline-flex;align-items:flex-end;gap:2px;height:12px;margin-right:2px;vertical-align:-1px}
  .rq i{width:2.5px;height:12px;background:var(--amber);border-radius:1px;transform-origin:bottom;transform:scaleY(.3);animation:eqb .9s ease-in-out infinite}
  .rq i:nth-child(2){animation-delay:-.55s} .rq i:nth-child(3){animation-delay:-.25s}
  @media (max-width:560px){ .roombtn .nm{max-width:90px} .room .acts button{padding:0 10px} }
  #rooms .rdev{display:flex;align-items:center;gap:14px;margin:0 10px 12px;padding:12px 14px;border:1px dashed var(--line-2);border-radius:12px}
  #rooms .rdev[hidden]{display:none}
  #rooms .rdev .t{flex:1;min-width:0;font-size:13px;line-height:1.45;color:var(--ink-2)} #rooms .rdev .t b{color:var(--ink);font-weight:500}
  #rooms .rdev button{height:36px;padding:0 14px;border-radius:9px;border:1px solid var(--amber);background:var(--amber);color:var(--on-accent);font:500 13px var(--sans);cursor:pointer;flex:0 0 auto}
  #rooms .rdev.on button{background:#232528;border-color:var(--line-2);color:var(--ink)}
  .room .tag.dev{border-color:var(--ink-3);color:var(--ink)}
  /* Streams > Radio: the same tiles as the artist wall; a station's picon is shown whole, never cropped */
  .station .tile .photo{padding:14% 14% 30%;box-sizing:border-box;background:#202328}
  /* what's on: the TVH plugin's 'Now:' line as a quieter second line under the station name (only when the plugin sends it) */
  .a-now{display:none;font-size:12.5px;color:var(--ink-2);margin-top:3px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .has-now .a-now{display:block} .has-now .a-now:empty::before{content:'\00a0'}
  .has-now .station .tile .photo{padding:12% 14% 34%}
  html[data-cover="s"] .a-now{font-size:11.5px}
  .chnum{position:absolute;top:10px;left:10px;z-index:3;padding:3px 8px;border-radius:999px;font:500 11px var(--mono);letter-spacing:.03em;background:rgba(15,15,17,.72);color:var(--ink)}
  .eqi{position:absolute;top:10px;right:10px;z-index:3;display:none;align-items:flex-end;gap:2px;height:16px;padding:4px 5px;border-radius:7px;background:rgba(15,15,17,.72)}
  .eqi i{width:3px;height:12px;background:var(--amber);border-radius:1px;transform-origin:bottom;animation:steq .9s ease-in-out infinite}
  .eqi i:nth-child(2){animation-delay:-.5s} .eqi i:nth-child(3){animation-delay:-.2s} @keyframes steq{0%,100%{transform:scaleY(.25)}50%{transform:scaleY(1)}}
  .pl.playing .tile,.pl.playing .cover{box-shadow:0 0 0 3px var(--amber)} .pl.playing .eqi{display:flex} .pl.paused .eqi i{animation-play-state:paused}
  #ctoast{position:fixed;left:50%;bottom:calc(var(--bar) + 18px);transform:translate(-50%,8px);z-index:30;padding:9px 16px;border-radius:10px;border:1px solid var(--line-2);
          background:#232528;color:var(--ink);font-size:14px;opacity:0;pointer-events:none;transition:opacity .2s,transform .2s;box-shadow:0 10px 24px -8px rgba(0,0,0,.7)}
  #ctoast.show{opacity:1;transform:translate(-50%,0)} #ctoast b{color:var(--amber);font-weight:500}
  .svheart{position:absolute;top:7px;left:7px;width:34px;height:34px;padding:0;border-radius:50%;background:rgba(14,15,17,.72);border:1px solid rgba(255,255,255,.22);
    color:#e9e4da;display:flex;align-items:center;justify-content:center;z-index:3;box-shadow:0 2px 6px rgba(0,0,0,.5);cursor:pointer}
  .svheart svg{width:18px;height:18px;pointer-events:none} .svheart.on{color:var(--amber);border-color:var(--amber)} .svheart.on svg path{fill:currentColor}
  .svcount{position:absolute;top:9px;right:9px;z-index:3;min-width:28px;height:28px;padding:0 8px;border-radius:14px;background:var(--amber);color:var(--on-accent);
    font:600 14px/28px var(--mono);text-align:center;box-shadow:0 2px 6px rgba(0,0,0,.45)}
  .srow .svheart{position:static;flex:none;margin-left:10px;box-shadow:none}
  .rart{display:flex;align-items:center;justify-content:center;background:linear-gradient(160deg,#272a2f,#1b1d21)}
  .tile .art.rart svg{width:34%!important;height:34%!important;color:var(--amber);transform:translateY(-16%)}
  .svcwall .photo{object-fit:contain;padding:16% 16% 30%;box-sizing:border-box;background:#202328}      /* app logos: shown whole */
  .streams .albums{padding:8px 28px 40px}                  /* the library's album grid sits in a padded page; here it is the page */
  .streams .head .back{margin:0} .a-sub{margin-top:3px;font-size:12px;font-weight:400;color:rgba(255,255,255,.72);overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
  .srows{padding:6px 28px 40px}                          /* rows and their separator lines run the full width */
  .srow{display:flex;align-items:center;gap:14px;min-height:58px;padding:0 4px 0 2px;border-bottom:1px solid var(--line);cursor:pointer}
  .srow:hover{background:rgba(255,255,255,.03)} .srow.dim{color:var(--ink-3);cursor:default} .srow.dim:hover{background:none}
  .srow .stx{flex:1;min-width:0} .srow .s1{font-size:17px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap} .srow .s2{font-size:13px;color:var(--ink-2);margin-top:2px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
  .srow .sic{width:22px;height:22px;color:var(--ink-3);flex:0 0 auto} .srow .sdur{font:13px var(--mono);color:var(--ink-3)} .sthumb{width:42px;height:42px;border-radius:6px;object-fit:cover;flex:0 0 auto}
  .srow.playing .s1{color:var(--amber)}
  .sav{position:fixed;top:var(--hdr,60px);left:0;right:0;bottom:0;z-index:1;display:flex;flex-direction:column;overflow:hidden}
  .sav .topstrip{flex:0 0 auto}
  .sdet{flex:1;min-height:0;max-width:1400px;width:100%;margin:8px auto 0;padding:0 28px 0}
  body.album-open .sav{top:0}
  .detail.sdet{margin-top:0;padding-top:0}
  .sdet .d-cover{align-self:stretch;min-height:0;overflow-y:auto;padding-bottom:calc(var(--bar) + 12px)}   /* never strands a button under the mini bar */
  .sdet .d-cover .cover{width:clamp(120px,calc(100vh - 230px),100%)}
  .sdet .d-tracks{align-self:stretch;overflow-y:auto;min-height:0;padding-bottom:calc(var(--bar) + 20px)}
  .sdet .sextra{margin-top:18px;padding:0} .sdet .sextra:empty{display:none}
  .sdet .d-cover .cover{position:relative;border-radius:12px;overflow:hidden} .sdet .d-cover .cover img{position:absolute;inset:0;width:100%;height:100%;object-fit:cover}
  .track.strk{grid-template-columns:26px 1fr 46px 34px;align-items:center}
  .track.strk .row-add{width:34px;height:34px;border-radius:50%;border:1px solid var(--line-2);background:none;color:var(--ink);display:flex;align-items:center;justify-content:center;cursor:pointer}
  .track.strk .row-add svg{width:16px;height:16px} .track.strk .row-add:active{transform:scale(.92)}
  @media (max-width:760px){ .sav{position:static;overflow:visible} .sdet{flex-direction:column} .sdet .d-tracks{overflow:visible;min-height:auto} .sdet .d-cover{position:static;flex-basis:auto;width:62%;overflow:visible;padding-bottom:0} .sdet .d-cover .cover{width:100%} }
  .salb{display:grid;grid-template-columns:min(220px,34vw) 1fr;gap:28px;padding:8px 28px 18px;align-items:start}
  .salb .scv{position:relative;width:100%;aspect-ratio:1;border-radius:12px;overflow:hidden;box-shadow:inset 0 0 0 1px rgba(255,255,255,.06),0 18px 40px rgba(0,0,0,.4)}
  .salb .scv img{position:absolute;inset:0;width:100%;height:100%;object-fit:cover} .salb h2{margin:0 0 4px;font-size:24px;font-weight:600;line-height:1.2} .salb .sby{color:var(--ink-2);margin-bottom:16px}
  .sbtn2{display:inline-flex;align-items:center;gap:8px} .sbtn2 svg{width:15px;height:15px}
  .sbox{display:flex;gap:10px;padding:6px 28px 14px;max-width:760px} .sbox .btn{height:48px;padding:0 22px}
  .sin{flex:1;height:48px;border-radius:11px;border:1px solid var(--line-2);background:rgba(23,24,26,.6);color:var(--ink);font:500 18px var(--sans);padding:0 16px;outline:none}
  .sin:focus,.sin.on{border-color:var(--amber)}
  /* Search: a box under the top bar, a preview of the best matches as you type, then everything on "See all" */
  .sbtn{width:40px;height:36px;border-radius:10px;border:1px solid var(--line);background:rgba(23,24,26,.6);color:var(--ink);display:inline-flex;align-items:center;justify-content:center;margin-right:10px;cursor:pointer;flex:0 0 auto}
  .sbtn:hover{background:#232528} .sbtn svg{width:17px;height:17px} .sbtn.on{border-color:var(--amber);color:var(--amber)}
  #srch{position:fixed;left:0;right:0;top:var(--st,70px);bottom:var(--bar);z-index:19;background:var(--bg);overflow-y:auto;overscroll-behavior:contain;padding:16px 28px 24px}
  #srch[hidden]{display:none} body.skb #srch{bottom:0;padding-bottom:300px} body.skb.kbdown #srch{bottom:var(--bar);padding-bottom:24px}
  .sq{display:flex;align-items:center;gap:10px;height:46px;padding:0 6px 0 14px;border:1px solid var(--amber);border-radius:12px;background:#1d1f22;max-width:640px}
  .sq svg{width:18px;height:18px;color:var(--amber);flex:0 0 auto}
  .sq input{flex:1;min-width:0;height:100%;border:0;outline:0;background:none;color:var(--ink);font:400 17px var(--sans)}
  .sq input::placeholder{color:var(--ink-3)}
  .sq .srx{width:36px;height:34px;border:0;border-radius:8px;background:none;color:var(--ink-3);font-size:15px;cursor:pointer} .sq .srx:hover{background:#26282c;color:var(--ink)}
  .srmsg{margin-top:16px;color:var(--ink-2);font-size:14px}
  .pv{margin-top:10px;max-width:640px;border:1px solid var(--line-2);border-radius:14px;background:rgb(22,23,25);box-shadow:0 18px 40px -16px rgba(0,0,0,.7);padding:6px 14px 12px}
  body.skb .pv{max-width:none}
  .pv h4{margin:10px 0 6px;font:500 11px var(--mono);letter-spacing:.1em;text-transform:uppercase;color:var(--ink-3);display:flex;justify-content:space-between}
  .pv h4 b{font-weight:500;color:var(--ink-2)}
  .prow{display:flex;gap:12px}
  .pa,.pb{display:flex;align-items:center;gap:9px;flex:1 1 0;min-width:0;padding:5px;border-radius:10px;border:0;background:none;color:var(--ink);text-align:left;cursor:pointer}
  .pa:hover,.pb:hover,.ps:hover{background:#1f2124}
  .sart{position:relative;display:block;flex:0 0 auto;overflow:hidden;background:#24272b}
  .sart .art,.sart img{position:absolute;inset:0;width:100%;height:100%;object-fit:cover}
  .pa .sart{width:40px;height:40px;border-radius:50%} .pb .sart{width:44px;height:44px;border-radius:7px}
  .pa .n,.pb .n{font-size:14px;font-weight:500;white-space:nowrap;overflow:hidden;text-overflow:ellipsis} .pb .s{font-size:12px;color:var(--ink-2);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .ps{display:grid;grid-template-columns:32px minmax(0,1fr) auto 32px;align-items:center;gap:10px;padding:6px 5px;border-top:1px solid var(--line);border-radius:8px;cursor:pointer}
  .ps:first-of-type{border-top:0} .ps .sart{width:32px;height:32px;border-radius:5px}
  .ps .n{font-size:14px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis} .ps .n small{display:block;font-size:12px;color:var(--ink-2);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .ps .d{font:12px var(--mono);color:var(--ink-2)}
  .ps .add{width:30px;height:30px;border-radius:8px;border:1px solid var(--line-2);background:none;display:flex;align-items:center;justify-content:center;color:var(--amber);font-size:18px;cursor:pointer}
  .ps .add.done{border-color:var(--amber);background:var(--amber);color:var(--on-accent);font-size:14px}
  .mark{color:var(--amber)}
  .sall{margin-top:10px;width:100%;height:40px;border-radius:10px;border:1px solid var(--line-2);background:none;color:var(--ink);display:flex;align-items:center;justify-content:center;gap:8px;font:500 13.5px var(--sans);cursor:pointer}
  .sall:hover{background:#1f2124} .sall span{color:var(--ink-3);font:12px var(--mono)}
  .fr h3{margin:20px 0 10px;font-size:17px;font-weight:500;display:flex;gap:10px;align-items:baseline} .fr h3 span{font:12px var(--mono);color:var(--ink-3)}
  .fgrid{display:grid;grid-template-columns:repeat(auto-fill,minmax(140px,1fr));gap:16px}
  .fa,.fb{border:0;background:none;color:var(--ink);padding:0;text-align:center;cursor:pointer;min-width:0}
  .fa .sart{width:100%;aspect-ratio:1;border-radius:50%} .fb .sart{width:100%;aspect-ratio:1;border-radius:10px}
  .fb{text-align:left} .fa .n,.fb .n{margin-top:8px;font-size:13.5px;font-weight:500;white-space:nowrap;overflow:hidden;text-overflow:ellipsis} .fb .s{font-size:12px;color:var(--ink-2);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .fsongs{max-width:760px}
  @media (max-width:640px){ #srch{padding:12px 16px 24px} .prow{flex-direction:column;gap:2px} }
  /* on-screen keyboard: just the keys, floating over the page (no panel); it slides away and comes back */
  #skb{position:fixed;left:0;right:0;bottom:0;z-index:22;padding:10px 14px 12px;display:none;pointer-events:none;
       transition:transform .26s cubic-bezier(.2,.7,.2,1);touch-action:none}
  body.skb #skb{display:block} body.skb #app{padding-bottom:270px} body.skb.kbdown #app{padding-bottom:0}
  body.kbdown #skb{transform:translateY(calc(100% + 20px))}
  #skb .kr{display:flex;justify-content:center;gap:6px;margin-bottom:6px}
  #skb .kr button{pointer-events:auto;flex:0 0 auto;width:min(72px,8.4vw);height:46px;border-radius:9px;border:1px solid var(--line-2);background:#25272b;
       font:500 19px var(--sans);color:var(--ink);cursor:pointer;box-shadow:0 6px 14px -4px rgba(0,0,0,.75)}
  #skb .kr button:active{background:#303338} #skb .kr .w{width:min(120px,13vw)} #skb .kr .sp2{width:min(380px,40vw)}
  #skb .kr .go{background:var(--amber);color:var(--on-accent);border-color:var(--amber);font-weight:600}
  #skb .kr .hide{font-size:15px;color:var(--ink-2)}
  #kbshow{position:fixed;right:20px;bottom:calc(var(--bar) + 14px);z-index:22;width:52px;height:46px;border-radius:12px;border:1px solid var(--amber);
       background:#25272b;color:var(--amber);display:none;align-items:center;justify-content:center;cursor:pointer;box-shadow:0 6px 16px -4px rgba(0,0,0,.75)}
  #kbshow svg{width:24px;height:24px} body.skb.kbdown #kbshow{display:flex}
  body.skb:not(.kbdown) .npbar,body.skb:not(.kbdown) .npbar *{visibility:hidden!important}      /* keys up: the bottom bar steps aside so it doesn't show between them */
  .sq .srkb{display:none;width:40px;height:34px;border:1px solid var(--amber);border-radius:8px;background:none;color:var(--amber);align-items:center;justify-content:center;cursor:pointer}
  .sq .srkb svg{width:20px;height:20px;color:var(--amber)} body.skb.kbdown .sq .srkb{display:flex} body.sr-open #kbshow{display:none!important}
  .head{padding:26px 28px 10px;display:flex;align-items:baseline;gap:14px}
  .head h1{font-size:26px;font-weight:500;margin:0}
  .head .count{font-family:var(--mono);font-size:12px;color:var(--ink-3)}
  /* A-Z strip beside the Album Artists title (stays in view under the top bar) */
  .head.az-on{position:sticky;top:var(--azbar,60px);z-index:4;align-items:center;background:linear-gradient(var(--bg) 84%,rgba(23,24,26,0))}
  .az{margin-left:auto;display:flex;gap:2px;padding:3px;border:1px solid var(--line);border-radius:12px;background:rgba(23,24,26,.6);
      touch-action:none;user-select:none;-webkit-user-select:none}
  .az button{width:clamp(20px,1.9vw,30px);height:32px;border:0;border-radius:8px;background:none;color:var(--ink-2);
             font:600 14.5px var(--sans);cursor:pointer;padding:0;transition:background .15s,color .15s}
  .az button:hover{color:var(--ink)} .az button.cur{background:var(--amber);color:var(--on-accent)}
  .az button:disabled{color:var(--ink-3);opacity:.35;cursor:default}
  .az-btn{display:none;margin-left:auto;align-items:center;gap:8px;height:40px;padding:0 14px 0 16px;border:1px solid var(--line-2);border-radius:10px;
          background:rgba(23,24,26,.6);color:var(--ink);font:600 19px var(--sans);cursor:pointer}
  .az-btn svg{width:14px;height:14px;opacity:.6}
  .head.az-narrow .az{display:none} .head.az-narrow .az-btn{display:inline-flex}
  .artist{scroll-margin-top:var(--azoff,140px)}
  .artist.az-land .tile{box-shadow:0 0 0 3px var(--amber)} .artist.az-land.az-fade .tile{box-shadow:0 0 0 3px rgba(var(--accent-rgb),0);transition:box-shadow 1s ease}
  #az-big{position:fixed;left:50%;top:50%;transform:translate(-50%,-50%);z-index:30;pointer-events:none;width:140px;height:140px;border-radius:26px;
          display:flex;align-items:center;justify-content:center;font:600 86px var(--sans);color:var(--ink);background:rgba(23,24,26,.8);
          border:1px solid var(--line-2);backdrop-filter:blur(8px);opacity:0;transition:opacity .35s ease}
  #az-big.on{opacity:1;transition:opacity .08s ease}
  #az-pick{position:fixed;inset:0;z-index:31;display:flex;align-items:center;justify-content:center;background:rgba(10,10,11,.72);
           backdrop-filter:blur(6px);opacity:0;pointer-events:none;transition:opacity .2s ease} #az-pick.open{opacity:1;pointer-events:auto}
  #az-pick .pbox{width:min(640px,92vw);padding:20px;border:1px solid var(--line-2);border-radius:18px;background:#1d1f22}
  #az-pick .ptop{display:flex;align-items:center;margin:0 0 14px} #az-pick h2{margin:0;font-size:16px;font-weight:500;color:var(--ink-2)}
  #az-pick .px,#rooms .px{margin-left:auto;width:36px;height:36px;border-radius:9px;border:1px solid var(--line-2);background:none;color:var(--ink-2);font-size:18px;cursor:pointer}
  #az-pick .letters{display:grid;grid-template-columns:repeat(7,1fr);gap:9px}
  #az-pick .letters button{aspect-ratio:1.3;border:1px solid var(--line);border-radius:12px;background:#222428;color:var(--ink);font:600 24px var(--sans);cursor:pointer}
  #az-pick .letters button.cur{background:var(--accent-tint);border-color:var(--amber);color:var(--amber)} #az-pick .letters button:disabled{opacity:.25;cursor:default}
  /* Accent colour (Settings > Display): everything amber follows it. The colours of the meters' own lit segments:
     LED green and red, Neon blue - so the buttons match the meters. Dark icons stay clear on all three. */
  html[data-accent="blue"]{--amber:#0099ff;--amber-dim:#0a5a94;--on-accent:#00131f;--accent-rgb:0,153,255;--accent-tint:#13283a}
  html[data-accent="red"]{--amber:#ff4d4d;--amber-dim:#943434;--on-accent:#1f0505;--accent-rgb:255,77,77;--accent-tint:#3a1a1a}
  html[data-accent="green"]{--amber:#36d17a;--amber-dim:#24794a;--on-accent:#04190d;--accent-rgb:54,209,122;--accent-tint:#163323}
  /* Cover size (Settings > Display): the artist wall and album covers scale together */
  /* one cover size everywhere: the artist wall's. Album grids (an artist's albums, every grid in Streams) use the
     same width and the same space between columns, so Cover size scales every cover in the app together. */
  :root{--wall:170px;--alb:var(--wall);--wgap:16px;--argap:22px}
  html[data-cover="s"]{--wall:120px;--wgap:12px;--argap:18px}
  html[data-cover="l"]{--wall:220px;--wgap:18px;--argap:24px}
  .wall{display:grid;grid-template-columns:repeat(auto-fill,minmax(var(--wall),1fr));gap:var(--wgap);padding:8px 28px 40px}
  .artist{cursor:pointer;border:0;background:none;padding:0;text-align:left;color:inherit;font-family:inherit;width:100%}
  .tile,.cover{position:relative;aspect-ratio:1;border-radius:10px;overflow:hidden;
       border:1px solid var(--line);transition:transform .18s ease,border-color .18s ease}
  .art{position:absolute;inset:0} .art svg{display:block;width:100%;height:100%}
  .photo{position:absolute;inset:0;width:100%;height:100%;object-fit:cover;display:block}
  .artist:hover .tile{transform:translateY(-3px);border-color:var(--line-2)}
  .scrim{position:absolute;inset:auto 0 0 0;padding:26px 12px 10px;z-index:2;
          background:linear-gradient(transparent,rgba(10,10,11,.88))}
  .a-name{font-size:15px;font-weight:500;line-height:1.2}
  /* release sections */
  .view{padding:0 28px calc(48px);animation:rise .26s ease both}
  @keyframes rise{from{opacity:0;transform:translateY(8px)}to{opacity:1;transform:none}}
  /* Back buttons: the same dark outlined style and 36px height as the switches and top-bar buttons, arrow in the accent colour */
  .back{display:inline-flex;align-items:center;gap:6px;height:36px;box-sizing:border-box;margin:14px 0 6px;background:rgba(23,24,26,.6);
        border:1px solid var(--line);border-radius:10px;color:var(--ink);font-family:var(--sans);font-size:13.5px;font-weight:500;cursor:pointer;
        padding:0 14px 0 9px;max-width:62%;min-width:0;transition:background .12s,transform .06s}
  .back:hover{background:#232528} .back:active{background:#2a2c30;transform:scale(.97)}
  .back svg{width:15px;height:15px;flex:0 0 auto;color:var(--amber)} .back .lbl{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
  .topstrip{display:flex;align-items:center;justify-content:space-between;gap:16px;padding:17px 28px 6px}   /* Back sits where the top bar's buttons do */
  .topstrip .back{margin:0}
  .topstrip .d-sub{margin:0;text-align:right;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;min-width:0}
  .v-head{padding:6px 0 20px;border-bottom:1px solid var(--line);margin-bottom:6px;display:flex;
          align-items:flex-end;justify-content:space-between;gap:16px;flex-wrap:wrap}
  .v-head h2{font-size:38px;font-weight:600;margin:0;letter-spacing:-.01em}
  .v-sub{font-family:var(--mono);font-size:13px;color:var(--ink-2);margin-top:12px}
  .v-actions{display:flex;gap:10px;align-items:center;flex-wrap:wrap}
  .asort{height:44px;align-items:center;margin-right:6px} .asort button{height:36px}
  .section-label{font-family:var(--mono);font-size:11px;letter-spacing:.14em;text-transform:uppercase;
        color:var(--ink-3);margin:30px 0 14px}
  .albums{display:grid;grid-template-columns:repeat(auto-fill,minmax(var(--alb),1fr));gap:var(--argap) var(--wgap)}   /* rows: room for the title below; columns: the wall's spacing */
  html[data-cover="s"] .a-name{font-size:13px} html[data-cover="s"] .scrim{padding:20px 9px 8px}
  html[data-cover="s"] .al-title{font-size:13.5px;margin-top:10px} html[data-cover="s"] .al-meta{font-size:11px}
  html[data-cover="s"] .tile-play{width:34px;height:34px} html[data-cover="s"] .tile-play svg{width:15px;height:15px}
  .a-name,.al-title{overflow:hidden;text-overflow:ellipsis;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical}
  .album{cursor:pointer} .album:hover .cover{transform:translateY(-3px)}
  .al-title{font-size:15px;font-weight:500;margin:14px 0 0;line-height:1.25}
  .al-meta{font-family:var(--mono);font-size:11.5px;color:var(--ink-2);margin-top:6px}
  .tile-play{position:absolute;right:8px;bottom:8px;z-index:3;width:40px;height:40px;border-radius:50%;
     border:1px solid rgba(236,231,221,.35);background:rgba(15,15,16,.7);
     color:var(--ink);font-size:15px;cursor:pointer;display:flex;align-items:center;justify-content:center;
     opacity:0;transition:opacity .15s ease}
  .tile-play svg{width:18px;height:18px;margin-left:1px}
  .album:hover .tile-play,.tile-play:focus{opacity:1}
  @media (hover:none){ .tile-play{opacity:1} }
  html.own .tile-play{opacity:1}   /* the player's own touch screen: a finger can't hover, so the cover buttons always show */
  .tile-play.tile-add{right:56px} .tile-add svg{margin-left:0}
  html[data-cover="s"] .tile-play.tile-add{right:48px}
  .srow .row-add{flex:0 0 auto;width:34px;height:34px;margin-left:8px;border-radius:50%;border:1px solid var(--line-2);background:none;color:var(--ink);
    display:flex;align-items:center;justify-content:center;cursor:pointer} .srow .row-add svg{width:16px;height:16px}
  .srow .row-add:active,.tile-add:active{transform:scale(.92)}
  /* buttons */
  .btn{display:inline-flex;align-items:center;justify-content:center;gap:8px;height:46px;font-family:var(--sans);font-size:14px;font-weight:500;color:var(--ink);background:none;
     border:1px solid var(--line-2);border-radius:10px;padding:0 15px;cursor:pointer;transition:background .12s,border-color .12s,transform .06s}
  .btn:hover{border-color:var(--ink-2);background:#1e2023} .btn:active{transform:scale(.96)}
  .btn svg{width:18px;height:18px}
  .btn.primary{background:var(--amber);border-color:var(--amber);color:var(--on-accent);font-weight:600}
  .btn.primary:hover{filter:brightness(1.06);background:var(--amber)}
  /* album detail: static cover + scrolling tracks */
  .detail{display:flex;gap:36px;align-items:flex-start;margin-top:18px}
  .d-cover{flex:0 0 300px;max-width:44vw;align-self:flex-start}
  .d-cover .cover{aspect-ratio:1}
  .d-actions{display:flex;gap:8px;margin-top:16px}
  .d-actions .btn{flex:1;min-width:0;padding:0 10px}
  .d-title{font-size:24px;font-weight:600;margin:16px 0 0;line-height:1.2;
     display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden}
  .avd.playing .d-title{min-height:2.4em}
  .d-sub{font-family:var(--mono);font-size:12.5px;color:var(--ink-2);margin-top:8px;line-height:1.5}
  .d-tracks{flex:1;min-width:0}
  .avd{position:fixed;top:var(--hdr,60px);left:0;right:0;bottom:0;z-index:1;display:flex;flex-direction:column;overflow:hidden;padding:0}
  .avd .detail{flex:1;min-height:0;max-width:1400px;width:100%;margin:0 auto;padding:0 28px 20px}
  .avd .d-tracks{align-self:stretch;overflow-y:auto;min-height:0;padding-bottom:var(--bar)}
  .track{display:grid;grid-template-columns:26px 1fr 56px 135px 46px 30px;align-items:baseline;gap:14px;padding:10px 8px;border-bottom:1px solid var(--line);
     cursor:pointer;border-radius:6px}
  .track:hover{background:#1e2023}
  .t-num{font-family:var(--mono);font-size:12px;color:var(--ink-3);flex:0 0 26px;text-align:right;
     display:flex;align-items:flex-end;justify-content:flex-end;height:16px}
  .t-num .teq{display:none;align-items:flex-end;gap:2px;height:14px}
  .t-num .teq i{width:2.5px;height:14px;background:var(--amber);border-radius:1px;transform-origin:bottom;
     transform:scaleY(.3);animation:eqb .9s ease-in-out infinite}
  .t-num .teq i:nth-child(2){animation-delay:-.55s} .t-num .teq i:nth-child(3){animation-delay:-.25s}
  .track.playing .num{display:none} .track.playing .teq{display:inline-flex}
  .track.playing .t-title{color:var(--amber)}
  .track.playing.paused .teq i{animation-play-state:paused;transform:scaleY(.3)}
  .t-title{flex:1 1 auto;min-width:0}
  .t-artist{font-size:12px;color:var(--ink-2);margin-top:2px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .t-fmt{font-family:var(--mono);font-size:11px;color:var(--ink-2);flex:0 0 56px;text-align:left;white-space:nowrap}
  .t-rate{font-family:var(--mono);font-size:11px;color:var(--ink-2);flex:0 0 135px;text-align:right;white-space:nowrap}
  .t-dur{font-family:var(--mono);font-size:12px;color:var(--ink-2);flex:0 0 46px;text-align:right}
  .t-add{align-self:center;flex:0 0 30px;width:30px;height:30px;margin:-7px 0;border-radius:50%;border:1px solid var(--line-2);background:none;color:var(--ink-2);
     display:flex;align-items:center;justify-content:center;cursor:pointer;padding:0;transition:color .15s,border-color .15s,background .15s}
  .t-add svg{width:14px;height:14px} .t-add:hover{color:var(--amber);border-color:var(--amber)} .t-add:active{transform:scale(.92)}
  .t-add.done{background:var(--amber);border-color:var(--amber);color:var(--on-accent)}
  .msg{padding:60px 28px;color:var(--ink-2);font-size:15px}
  .msg h2{color:var(--ink);font-weight:500;font-size:20px;margin:0 0 10px}
  .msg code{font-family:var(--mono);font-size:13px;color:var(--amber);background:#1f2124;padding:2px 6px;border-radius:4px}
  .msg button{margin-top:20px;font-family:var(--mono);font-size:13px;color:var(--ink);
     background:none;border:1px solid var(--line-2);border-radius:6px;padding:8px 16px;cursor:pointer}
  /* now-playing transport bar */
  .npbar{position:fixed;left:0;right:0;bottom:0;height:var(--bar);z-index:20;display:flex;align-items:center;
     gap:16px;padding:0 20px;background:rgb(20,21,23);border-top:1px solid var(--line)}   /* solid, no live blur: the blur barely showed through 96% but cost every frame */
  .npbar[hidden]{display:none}
  body.nf-open .npbar{visibility:hidden}   /* under full screen: don't keep redrawing its blur and EQ bars */
  .np-cover{width:52px;height:52px;border-radius:6px;overflow:hidden;flex:0 0 auto;background:#111}
  .np-cover img{width:100%;height:100%;object-fit:cover;display:block}
  img[src^="/art?"]{object-fit:contain !important;background:#1d1f22}   /* stream pictures: a wide logo is fitted, not cropped */
  .np-meta{min-width:0;flex:1 1 auto}
  .np-title{font-size:14px;font-weight:500;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .np-sub{font-size:12px;color:var(--ink-2);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;margin-top:2px}
  .np-ctrl{display:flex;align-items:center;gap:8px;flex:0 0 auto}
  .np-ctrl button,.np-vol button{height:42px;min-width:50px;border:1px solid var(--line-2);border-radius:10px;background:none;
     color:var(--ink);cursor:pointer;display:flex;align-items:center;justify-content:center;transition:background .12s,border-color .12s,transform .06s}
  .np-ctrl button:hover,.np-vol button:hover{border-color:var(--ink-2);background:#1e2023}
  .np-ctrl button:active,.np-vol button:active{transform:scale(.94)}
  .np-ctrl .big{background:var(--amber);border-color:var(--amber);color:var(--on-accent)}
  .np-ctrl .big:hover{background:var(--amber);border-color:var(--amber);filter:brightness(1.06)}
  .eq{display:flex;align-items:flex-end;gap:2px;height:20px;flex:0 0 auto}
  .eq i{width:3px;height:20px;background:var(--amber);border-radius:1px;transform-origin:bottom;
     transform:scaleY(.3);animation:eqb .9s ease-in-out infinite}
  .eq i:nth-child(2){animation-delay:-.55s} .eq i:nth-child(3){animation-delay:-.25s} .eq i:nth-child(4){animation-delay:-.8s}
  .eq.paused i{animation-play-state:paused;transform:scaleY(.3)}
  @keyframes eqb{0%,100%{transform:scaleY(.22)}50%{transform:scaleY(1)}}
  .np-vol{flex:0 0 auto;display:flex;align-items:center;gap:8px}
  .np-vol input{width:120px;accent-color:var(--amber)}
  .np-vol button svg{width:20px;height:20px}
  @media (max-width:720px){ .np-vol{display:none} .np-meta{flex-basis:0} }
  @media (max-width:640px){ .head,.wall,.view{padding-left:16px;padding-right:16px} .bar{padding:12px 16px}
     .v-head h2{font-size:28px} .detail{flex-direction:column} .d-cover{position:static;flex-basis:auto;width:70%;max-width:none}
     .avd{position:static} .avd .d-tracks{overflow:visible;min-height:auto;padding-bottom:0}
     .track{display:flex;flex-wrap:wrap} .t-fmt,.t-rate{order:3} .t-add{order:2} }
  @media (prefers-reduced-motion:reduce){ *{animation:none!important;transition:none!important} }
  /* hide scrollbars everywhere (scrolling still works) */
  *{scrollbar-width:none;-ms-overflow-style:none}
  *::-webkit-scrollbar{width:0;height:0;display:none}
  /* rounded icon buttons (mini bar) */
  .np-ctrl button svg{width:20px;height:20px} .np-ctrl .big svg{width:22px;height:22px}
  /* now-playing transport row (shown on the playing album) */
  .d-transport{display:flex;gap:8px;width:100%;margin-top:16px}
  .d-transport[hidden]{display:none} .d-actions[hidden]{display:none} .d-volrow[hidden]{display:none}
  .d-transport button,.d-volrow button{border:1px solid var(--line-2);background:none;color:var(--ink);cursor:pointer;display:flex;align-items:center;justify-content:center;border-radius:10px;transition:background .12s,border-color .12s,transform .06s}
  .d-transport button:hover,.d-volrow button:hover{border-color:var(--ink-2);background:#1e2023}
  .d-transport button:active,.d-volrow button:active{transform:scale(.96)}
  .d-transport .ctl,.d-transport .tog{flex:1;height:46px} .d-transport .ctl svg,.d-transport .tog svg{width:22px;height:22px}
  .d-transport .play{flex:1;height:46px;background:var(--amber);border-color:var(--amber);color:var(--on-accent)} .d-transport .play svg{width:24px;height:24px}
  .d-transport .play:hover{background:var(--amber);border-color:var(--amber);filter:brightness(1.06)}
  .d-transport .on{border-color:var(--amber);color:var(--amber)}
  .d-volrow{display:flex;align-items:center;gap:10px;width:100%;margin-top:10px}
  .d-volrow button{flex:0 0 auto;width:58px;height:46px} .d-volrow button svg{width:22px;height:22px}
  .d-volrow .volbar{flex:1;height:6px;background:rgba(255,255,255,.14);border-radius:3px;position:relative}
  .d-volrow .volbar .vfill{position:absolute;left:0;top:0;bottom:0;background:var(--amber);border-radius:3px;width:0}
  /* progress fill on cover base */
  .cover-progress{position:absolute;left:0;right:0;bottom:0;height:26px;z-index:3;background:linear-gradient(transparent,rgba(8,8,10,.6))}
  .cover-progress .rail{position:absolute;left:0;right:0;bottom:0;height:5px;background:rgba(255,255,255,.12)}
  .cover-progress .fill{position:absolute;left:0;bottom:0;height:5px;background:var(--amber);width:0}
  /* hide top bar on album screens, panel to the top */
  body.album-open .bar{display:none}
  body.album-open .avd{top:0}
  /* ---------- CD ripper (only visible when cadence-ripper is reachable) ---------- */
  :root{--warn:#d98a7a}
  .bar-right{display:flex;align-items:center;gap:18px;min-width:0}
  .ripchip{display:inline-flex;align-items:center;gap:9px;height:36px;padding:0 13px 0 7px;border-radius:18px;
     border:1px solid var(--line-2);background:none;color:var(--ink);font-family:var(--sans);font-size:13px;font-weight:500;
     cursor:pointer;max-width:360px;min-width:0;transition:border-color .12s,background .12s,transform .06s}
  .ripchip[hidden]{display:none}
  .ripchip:hover{border-color:var(--ink-2);background:#1e2023} .ripchip:active{transform:scale(.96)}
  .ripchip.idle{padding:0 5px;width:36px;justify-content:center;border-color:var(--line)}
  .ripchip .lbl{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .ripchip .num{font-family:var(--mono);font-size:12px;color:var(--ink-2)}
  .ripchip.ready{border-color:var(--amber)} .ripchip.warn{border-color:var(--warn)}
  .dglyph{width:26px;height:26px;flex:0 0 auto}
  .dglyph .ring{fill:none;stroke:var(--line-2);stroke-width:3}
  .dglyph .arc{fill:none;stroke:var(--amber);stroke-width:3;stroke-linecap:round;transform:rotate(-90deg);transform-origin:12px 12px;
     transition:stroke-dashoffset .4s linear}
  .dglyph .hub{fill:none;stroke:var(--ink-3);stroke-width:1.5}
  .dglyph.spin .arc{animation:ripspin 1.1s linear infinite}
  @keyframes ripspin{from{transform:rotate(-90deg)}to{transform:rotate(270deg)}}
  .btn:focus-visible,.back:focus-visible,.ripchip:focus-visible,.press:focus-visible{outline:2px solid var(--amber);outline-offset:2px}

  .avd.rip{position:fixed;top:0;z-index:15;background:var(--bg);animation:rise .26s ease both}
  .avd.rip[hidden]{display:none}
  .avd.rip .detail{margin-top:0;padding-top:10px}
  /* left column keeps a readable width; only the cover shrinks to fit the screen height */
  .avd.rip .d-cover{flex-basis:clamp(240px,30vw,300px);
     align-self:stretch;min-height:0;overflow-y:auto;padding-bottom:calc(var(--bar) + 12px)}  /* never strands a button under the mini bar */
  .avd.rip .d-cover .cover{width:clamp(120px,calc(100vh - 330px),100%)}
  .avd.rip[data-kind="result"] .d-cover .cover{width:clamp(90px,calc(100vh - 460px),100%)}  /* result stacks the most below the cover */
  .rip .cover{position:relative}
  .rip .cover > svg{display:block;width:100%;height:100%}
  .rip .rcov{position:absolute;inset:0;width:100%;height:100%;object-fit:cover;display:block}
  .rip .cd-slot{display:flex;align-items:center;justify-content:center;background:#1c1d20}
  .rip .cd-slot .dglyph{width:62%;height:62%}
  .rip .cd-slot .dglyph .ring,.rip .cd-slot .dglyph .arc{stroke-width:1.4} .rip .cd-slot .dglyph .hub{stroke-width:.7}
  .rip .cover-progress .fill{transition:width .6s linear}
  .rip-note{font-size:13.5px;color:var(--ink-2);line-height:1.5;margin-top:10px}
  .rip-note.warn{color:var(--warn)}
  .verdict{display:flex;gap:10px;align-items:flex-start;margin-top:14px;padding:12px 14px;border:1px solid var(--line-2);border-radius:10px;font-size:13.5px;line-height:1.45}
  .verdict svg{width:20px;height:20px;flex:0 0 auto;margin-top:1px}
  .verdict.ok{border-color:var(--amber-dim)} .verdict.ok svg{color:var(--amber)}
  .verdict.bad{border-color:var(--warn)} .verdict.bad svg{color:var(--warn)}
  .verdict .v2{font-family:var(--mono);font-size:12px;color:var(--ink-2);margin-top:3px}
  .rip .path{font-family:var(--mono);font-size:12px;color:var(--ink-2);margin-top:12px;line-height:1.55}
  .btn.confirm{border-color:var(--warn);color:var(--warn)}
  .rip-head{display:flex;align-items:baseline;justify-content:space-between;gap:12px;padding:4px 8px 12px;border-bottom:1px solid var(--line)}
  .rip-head h3{margin:0;font-size:17px;font-weight:500}
  .rip-head .hint{font-size:13px;color:var(--ink-2)} .rip-head .hint.warn{color:var(--warn)}
  .press{display:grid;grid-template-columns:22px 1fr;gap:14px;width:100%;text-align:left;padding:14px 10px;border:0;border-bottom:1px solid var(--line);
     background:none;color:inherit;font-family:inherit;cursor:pointer;border-radius:6px}
  .press:hover{background:#1e2023}
  .press .radio{width:20px;height:20px;border-radius:50%;border:2px solid var(--line-2);margin-top:2px;position:relative}
  .press[aria-checked="true"] .radio{border-color:var(--amber)}
  .press[aria-checked="true"] .radio::after{content:'';position:absolute;inset:3px;border-radius:50%;background:var(--amber)}
  .press .pt{font-size:15px;font-weight:500} .press .pd{font-size:12.5px;color:var(--ink-2);margin-top:2px}
  .facts{display:grid;grid-template-columns:repeat(5,minmax(0,1fr));gap:4px 14px;margin:10px 0 0}
  .facts dt{font-size:11.5px;color:var(--ink-3)}
  .facts dd{margin:0;font-family:var(--mono);font-size:12.5px;color:var(--ink);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .rip .track{position:relative;grid-template-columns:26px 1fr 90px 46px;cursor:default}
  .rip .track:hover{background:none}
  .rip .t-state{font-family:var(--mono);font-size:11.5px;color:var(--ink-3);text-align:right;white-space:nowrap}
  .rip .track.pending .t-title{color:var(--ink-3)}
  .rip .track.done .t-num svg{width:15px;height:15px;color:var(--amber)}
  .rip .track.bad .t-num svg{color:var(--warn);width:16px;height:16px} .rip .track.bad .t-state{color:var(--warn)}
  .rip .track.active .num{display:none} .rip .track.active .teq{display:inline-flex}
  .rip .track.active .t-title{color:var(--amber)} .rip .track.active .t-state{color:var(--amber)}
  .rip .tbar{position:absolute;left:8px;right:8px;bottom:-1px;height:2px}
  .rip .track.active .tbar{background:rgba(255,255,255,.08)}
  .rip .tbar i{display:block;height:100%;width:0;background:var(--amber);transition:width .6s linear}
  .rip .track:not(.active) .tbar i{transition:none}   /* finished tracks drop their bar at once */
  .rip .lookup{display:flex;flex-direction:column;align-items:center;justify-content:center;gap:18px;flex:1;min-height:0;padding-bottom:var(--bar);text-align:center}
  .rip .lookup .dglyph{width:84px;height:84px}
  .rip .lookup .dglyph .ring,.rip .lookup .dglyph .arc{stroke-width:1.6} .rip .lookup .dglyph .hub{stroke-width:.8}
  .rip .lookup h2{margin:0;font-size:22px;font-weight:500} .rip .lookup p{margin:0;color:var(--ink-2);font-size:14px}
  .rr{display:grid;grid-template-columns:48px 1fr auto 22px;gap:14px;align-items:center;padding:10px 8px;border-bottom:1px solid var(--line)}
  .rr-cov{position:relative;width:48px;height:48px;border-radius:6px;overflow:hidden}
  .rr-cov svg{display:block;width:100%;height:100%}
  .rr-cov img{position:absolute;inset:0;width:100%;height:100%;object-fit:cover}
  .rr-t{font-size:14.5px;font-weight:500;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .rr-a{font-size:12.5px;color:var(--ink-2);margin-top:2px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .rr-w{font-family:var(--mono);font-size:11.5px;color:var(--ink-3);text-align:right;white-space:nowrap}
  .rr-v{display:flex;justify-content:center} .rr-v svg{width:17px;height:17px}
  .rr-v.ok{color:var(--amber)} .rr-v.bad{color:var(--warn)} .rr-v.na{color:var(--ink-3)}
  .rip .empty{padding:18px 8px;color:var(--ink-2);font-size:14px}
  @media (max-width:1000px){ .facts{grid-template-columns:repeat(3,minmax(0,1fr))} }
  @media (max-height:620px){ .avd.rip .d-title{font-size:20px;margin-top:12px} .avd.rip .d-actions{margin-top:12px} }
  @media (max-width:760px){ .avd.rip .detail{flex-direction:column;overflow-y:auto} .avd.rip .d-cover{flex-basis:auto;width:62%}
     .avd.rip .d-tracks{overflow:visible} .ripchip .lbl{max-width:130px} }
  /* ---------- Settings: power + system ---------- */
  .gearbtn{display:inline-flex;align-items:center;justify-content:center;width:36px;height:36px;border-radius:18px;border:1px solid var(--line);
     background:none;color:var(--ink-2);cursor:pointer;transition:border-color .12s,color .12s,transform .06s}
  .gearbtn:hover{border-color:var(--ink-2);color:var(--ink)} .gearbtn:active{transform:scale(.94)}
  .gearbtn svg{width:19px;height:19px}
  .gearbtn:focus-visible{outline:2px solid var(--amber);outline-offset:2px}
  .setv{z-index:16}
  .setv .d-title{margin-top:4px}
  .sv-power{display:flex;flex-direction:column;gap:10px;margin-top:18px}
  .sv-power .btn{justify-content:flex-start;width:100%;padding:0 16px}
  .sv-power .btn .sub{margin-left:auto;font-size:12px;color:var(--ink-3);font-weight:400}
  .sv-power .btn.confirm .sub{color:var(--warn)}
  .sv-power .btn[disabled]{opacity:.45;cursor:default}
  .sv-group{font-size:12px;color:var(--ink-3);padding:20px 8px 6px;letter-spacing:.02em}
  .sv-disp{display:flex;flex-direction:column;gap:10px;margin-top:12px}
  .sv-disp .k{font-size:14px;color:var(--ink)} .sv-disp .h{font-size:12.5px;color:var(--ink-3);line-height:1.45}
  .sv-in{height:38px;border:1px solid var(--line-2);border-radius:9px;background:rgba(23,24,26,.6);color:var(--ink);font:500 14px var(--sans);padding:0 12px}
  .sv-in:focus{outline:none;border-color:var(--amber)}
  .sv-seg{display:flex;gap:2px;padding:3px;border:1px solid var(--line);border-radius:10px;background:rgba(23,24,26,.6)}
  .sv-seg button{flex:1;border:0;background:none;color:var(--ink-2);font:500 13.5px var(--sans);padding:9px 6px;border-radius:7px;cursor:pointer}
  .sv-seg button[aria-pressed="true"]{background:#2a2c30;color:var(--ink)}
  .sv-sw button{display:inline-flex;align-items:center;justify-content:center;gap:7px} .sv-sw i{width:12px;height:12px;border-radius:50%;flex:0 0 auto;box-shadow:0 0 0 1px rgba(0,0,0,.35)}
  .sv-group:first-of-type{padding-top:8px}
  .sv-row{display:grid;grid-template-columns:150px 1fr;gap:14px;align-items:baseline;padding:9px 8px;border-bottom:1px solid var(--line)}
  .sv-row .k{font-size:13.5px;color:var(--ink-2)}
  .sv-row .v{font-family:var(--mono);font-size:12.5px;color:var(--ink);min-width:0;overflow-wrap:anywhere}
  .sv-row .v.ok{color:var(--ink)} .sv-row .v.warn{color:var(--warn)} .sv-row .v.dim{color:var(--ink-3)}
  .sv-dot{display:inline-block;width:7px;height:7px;border-radius:50%;margin-right:8px;vertical-align:1px;background:var(--ink-3)}
  .sv-dot.on{background:var(--amber)} .sv-dot.bad{background:var(--warn)}
  .sv-bar{height:6px;border-radius:3px;background:rgba(255,255,255,.09);margin-top:7px;overflow:hidden;max-width:360px}
  .sv-bar i{display:block;height:100%;background:var(--amber)} .sv-bar i.full{background:var(--warn)}
  /* screensaver: a lava lamp behind a 12-hour clock and the date (player's own screen, after a while with no music) */
  html.nocur,html.nocur *{cursor:none!important}   /* the player's own screen: no mouse pointer unless a mouse is moving */
  #ss{position:fixed;inset:0;z-index:60;background:#07070a;opacity:0;pointer-events:none;transition:opacity 1.2s ease;overflow:hidden;cursor:none}
  #ss.on{opacity:1;pointer-events:auto}
  #ss canvas{position:absolute;inset:-4%;width:108%;height:108%;filter:blur(9px) saturate(1.1);transform:translateZ(0)}
  #ss .shade{position:absolute;inset:0;background:radial-gradient(ellipse at center,rgba(7,7,10,0) 30%,rgba(7,7,10,.55) 100%)}
  #ss .face{position:absolute;left:0;top:0;text-align:center;color:#ece7dd;will-change:transform;text-shadow:0 2px 30px rgba(0,0,0,.45),0 1px 3px rgba(0,0,0,.4)}
  #ss .time{font-family:'Manrope',var(--sans);font-weight:200;font-size:min(22vw,40vh);line-height:.95;letter-spacing:-.02em;font-variant-numeric:tabular-nums;white-space:nowrap}
  #ss .time small{font-size:.24em;font-weight:400;letter-spacing:.02em;margin-left:.18em;vertical-align:.18em;opacity:.85}
  #ss .date{margin-top:.6vh;font-family:var(--sans);font-size:min(3.6vw,6.2vh);font-weight:400;letter-spacing:.02em;color:rgba(236,231,221,.82)}
  .powerv{position:fixed;inset:0;z-index:40;background:#0d0e10;display:flex;flex-direction:column;align-items:center;justify-content:center;
     gap:16px;text-align:center;padding:24px;animation:rise .3s ease both}
  .powerv[hidden]{display:none}
  .powerv svg{width:64px;height:64px;color:var(--amber)}
  .powerv h2{margin:0;font-size:26px;font-weight:500}
  .powerv p{margin:0;color:var(--ink-2);font-size:15px;line-height:1.5;max-width:460px}
  .powerv.spin svg{animation:ripspin 1.6s linear infinite}
  @media (max-width:760px){ .sv-row{grid-template-columns:110px 1fr} }
  /* Bluetooth add-on */
  #sv-bt:not(:empty){margin-bottom:26px} .bt-head{margin-top:0} .bt-head .sv-seg{flex:0 0 auto;min-width:150px} .bt-head .sv-seg button{padding:6px 14px}
  .bt-sec{font-size:12px;color:var(--ink-3);padding:18px 8px 8px}
  .bt-out{display:flex;flex-wrap:wrap;gap:8px;padding:0 8px}
  .bt-out button{display:inline-flex;align-items:center;gap:8px;height:42px;padding:0 14px;border:1px solid var(--line-2);border-radius:10px;background:none;color:var(--ink-2);font:500 13.5px var(--sans);cursor:pointer}
  .bt-out button svg{width:17px;height:17px}
  .bt-out button[aria-pressed="true"]{border-color:var(--amber);color:var(--ink);background:#22241f}
  .bt-out button[disabled]{opacity:.45;cursor:default}
  .bt-dev{display:grid;grid-template-columns:30px 1fr auto;gap:12px;align-items:center;padding:10px 8px;border-bottom:1px solid var(--line)}
  .bt-dev .ic{width:30px;height:30px;border-radius:8px;background:#232528;display:flex;align-items:center;justify-content:center;color:var(--ink-2)}
  .bt-dev .ic svg{width:17px;height:17px} .bt-dev.on .ic{color:var(--amber)}
  .bt-dev .nm{font-size:14px;color:var(--ink);overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
  .bt-dev .st{font-size:12px;color:var(--ink-3);margin-top:2px} .bt-dev.on .st{color:var(--ink-2)}
  .bt-dev .acts{display:flex;gap:6px}
  .bt-dev .btn{height:34px;padding:0 12px;font-size:13px}
  .bt-dev .btn[disabled]{opacity:.45;cursor:default}
  .bt-scan{display:flex;align-items:center;gap:12px;padding:12px 8px 4px}
  .bt-scan .btn{height:38px;padding:0 14px;font-size:13.5px}
  .bt-scan .h,.bt-msg{font-size:12.5px;color:var(--ink-3)} .bt-msg{padding:10px 8px 0} .bt-msg.warn{color:var(--warn)}
  .bt-none{font-size:13px;color:var(--ink-3);padding:10px 8px}
  /* ---------- Full-screen now playing (#nf) ---------- */
  #nf{--nf-top:58px;--nf-deck:132px;position:fixed;inset:0;z-index:25;background:var(--bg);display:flex;flex-direction:column;overflow:hidden;overflow:clip;
      user-select:none;-webkit-user-select:none;animation:rise .28s ease both}
  #nf[hidden]{display:none}
  #nf button{font-family:inherit}
  #nf button:focus-visible{outline:2px solid var(--amber);outline-offset:2px}
  .nf-amb{position:absolute;inset:-10%;z-index:0;background-size:cover;background-position:center;opacity:.34;
          transform:scale(1.1);transition:opacity .6s ease,background-image .6s ease;pointer-events:none}
  .nf-amb.raw{filter:blur(70px) saturate(1.15)}      /* only if the cover couldn't be blurred ahead of time */
  .nf-amb::after{content:'';position:absolute;inset:0;background:radial-gradient(ellipse at 30% 40%,transparent 0,rgba(23,24,26,.55) 55%,var(--bg) 100%)}
  #nf.m-meters .nf-amb{opacity:.12}
  .nf-top{position:relative;z-index:1;height:var(--nf-top);flex:0 0 auto;display:grid;grid-template-columns:1fr auto 1fr;align-items:center;padding:0 28px;
          overflow:hidden;transition:opacity .45s ease,height .6s cubic-bezier(.2,.7,.2,1)}
  .nf-top .back{justify-self:start;margin:0}
  .nf-modes{display:inline-flex;gap:2px;padding:3px;border:1px solid var(--line);border-radius:10px;background:rgba(23,24,26,.6)}
  .nf-modes button{border:0;background:none;color:var(--ink-2);font-size:13.5px;font-weight:500;padding:6px 14px;border-radius:7px;cursor:pointer}
  .nf-modes button[aria-selected="true"],.nf-modes button[aria-pressed="true"]{background:#2a2c30;color:var(--ink)}
  .nf-right{justify-self:end;display:grid;justify-items:end;align-items:center;min-width:0;max-width:100%}
  .nf-right>*{grid-area:1/1;transition:opacity .3s ease,visibility .3s}
  .nf-mstyle{opacity:0;visibility:hidden}
  #nf.m-mini .nf-mstyle,#nf.m-meters .nf-mstyle{opacity:1;visibility:visible}
  #nf.m-mini .nf-where,#nf.m-meters .nf-where{opacity:0;visibility:hidden}
  .nf-toast{position:absolute;top:calc(var(--nf-top) + 4px);right:28px;z-index:5;padding:6px 12px;border-radius:8px;font-size:13px;
            color:var(--ink);background:rgba(23,24,26,.88);border:1px solid var(--line-2);opacity:0;pointer-events:none;transition:opacity .35s ease}
  .nf-toast.show{opacity:1}
  .nf-where{justify-self:end;font-size:12.5px;color:var(--ink-3);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;max-width:100%}
  .nf-stage{position:relative;z-index:1;flex:1;min-height:0;overflow:hidden;overflow:clip}   /* clip: a focused button can't scroll it */
  .nf-track{display:flex;height:100%;transition:transform .45s cubic-bezier(.2,.7,.2,1)}
  .nf-page{flex:0 0 100%;height:100%;min-width:0;position:relative}
  .nf-cov{display:flex;align-items:center;gap:44px;padding:8px 44px 18px;transition:padding .6s ease}
  .nf-big{position:relative;height:100%;aspect-ratio:1;max-width:48%;border-radius:12px;overflow:hidden;flex:0 0 auto;background:#1c1d20;
          box-shadow:0 30px 60px -20px rgba(0,0,0,.6);border:1px solid rgba(255,255,255,.06)}
  .nf-big img{position:absolute;inset:0;width:100%;height:100%;object-fit:cover;display:block}
  .nf-big .ph{position:absolute;inset:0;display:flex;align-items:center;justify-content:center;color:var(--ink-3)}
  .nf-big .ph svg{width:34%;height:34%}
  .nf-meta{min-width:0;flex:1;display:flex;flex-direction:column;height:100%}
  .nf-meta::before,.nf-meta .gap{content:'';flex:1}
  .nf-meta .pos{font-family:var(--mono);font-size:15px;color:var(--ink-3);margin-bottom:16px}
  .nf-meta h1{font-size:clamp(34px,6.4vh,62px);line-height:1.08;font-weight:600;margin:0;letter-spacing:-.01em;
              display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden}
  .nf-meta .artist{font-size:clamp(21px,3.6vh,32px);margin-top:14px}
  .nf-meta .album{font-size:clamp(17px,2.8vh,24px);color:var(--ink-2);margin-top:7px}
  .nf-next{border:0;background:none;padding:0;text-align:left;cursor:pointer;align-self:flex-start;display:inline-flex;align-items:center;gap:8px;
           font-size:16px;color:var(--ink-3)}
  .nf-next svg{width:18px;height:18px} .nf-next b{font-weight:500;color:var(--ink-2)} .nf-next:hover b{color:var(--ink)}
  /* Next: always one line, ending in "…" when long (the queue shows it in full) */
  .nf-next{max-width:100%;min-width:0} .nf-next svg{flex:0 0 auto}
  .nf-next>span:last-child{min-width:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .nf-mtr canvas{position:absolute;inset:0;width:100%;height:100%;display:block}
  /* Mini Meters: the cover view with the text moved up and the meters beneath it */
  .nf-mview .nf-meta::before{display:none}
  .nf-mview .nf-meta{padding-top:4px}
  .nf-mview .nf-meta h1{font-size:clamp(28px,5.2vh,52px)}
  .nf-mm{position:relative;flex:1 1 auto;min-height:70px;margin:16px 0 12px}
  /* the meters keep one size: room for a two-line title is always kept, and any spare space sits above the meters */
  .nf-mview .nf-mm.fixed{flex:0 0 auto;margin-top:auto}
  .nf-mview .nf-meta .artist,.nf-mview .nf-meta .album{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .nf-mm canvas{position:absolute;inset:0;width:100%;height:100%;display:block}
  .nf-mmsg2{position:absolute;inset:0;display:flex;align-items:center;justify-content:center;text-align:center;padding:10px 14px;
            font-size:14px;line-height:1.5;color:var(--ink-2);border:1px dashed var(--line-2);border-radius:10px}
  .nf-mmsg2[hidden]{display:none} .nf-mmsg2 code{font-family:var(--mono);color:var(--amber)}
  .nf-mmsg{position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:10px;text-align:center;padding:24px}
  .nf-mmsg[hidden]{display:none}
  .nf-mmsg h2{margin:0;font-size:20px;font-weight:500} .nf-mmsg p{margin:0;color:var(--ink-2);font-size:14.5px;line-height:1.55;max-width:520px}
  .nf-mmsg code{font-family:var(--mono);font-size:13px;color:var(--amber)}
  .nf-info{display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1.1fr);gap:48px;padding:10px 44px 18px;overflow-y:auto}
  .nf-info h2{font-size:17px;font-weight:500;color:var(--ink-2);margin:6px 0 12px}
  .nf-ialb{display:flex;gap:18px;align-items:center}
  /* Info: Track / Artist / Album / Lyrics (artist, album and lyrics from LMS's Music & Artist Information plugin) */
  .nf-itab{display:none} #nf.m-info .nf-itab{display:flex} #nf.m-info .nf-where{opacity:0;visibility:hidden}
  .nf-info.more{display:block;padding:0;overflow:hidden}
  .ix{display:grid;grid-template-columns:auto minmax(0,1fr);gap:40px;padding:14px 44px 14px;height:100%;box-sizing:border-box}
  .ix .pic{width:min(300px,48vh);aspect-ratio:1;border-radius:14px;overflow:hidden;position:relative;background:#1c1d20;box-shadow:0 24px 50px -20px rgba(0,0,0,.7)}
  .ix .pic img{position:absolute;inset:0;width:100%;height:100%;object-fit:cover}
  .ix .cap{margin-top:12px;font:12px var(--mono);color:var(--ink-3);letter-spacing:.04em;max-width:min(300px,48vh);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;text-transform:uppercase}
  .ix .body{min-width:0;display:flex;flex-direction:column;min-height:0}
  .ix h2.n{margin:0;font-size:30px;font-weight:600;letter-spacing:-.01em;color:var(--ink);line-height:1.15}
  .ix .sub{margin:6px 0 14px;font-size:15px;color:var(--ink-2)}
  .ix .txt{flex:1;min-height:0;overflow-y:auto;overscroll-behavior:contain;font-size:16.5px;line-height:1.62;color:#d9d4ca;max-width:640px;padding-bottom:28px;
           -webkit-mask-image:linear-gradient(#000 calc(100% - 46px),transparent);mask-image:linear-gradient(#000 calc(100% - 46px),transparent)}
  .ix .txt p{margin:0 0 12px} .ix .txt b,.ix .txt strong{font-weight:600;color:var(--ink)}
  .ix .txt.ly{white-space:pre-line;font-size:19px;line-height:1.7}
  .ix .src{margin-top:6px;font:11.5px var(--mono);color:var(--ink-3)}
  .ix .none{color:var(--ink-2);font-size:16px;line-height:1.6;margin-top:6px}
  @media (max-width:820px){ .ix{grid-template-columns:1fr;gap:16px;padding:8px 20px;overflow-y:auto} .ix .pic{width:140px} .ix .txt{overflow:visible;-webkit-mask-image:none;mask-image:none} }
  .nf-ialb .c{position:relative;width:120px;height:120px;border-radius:9px;overflow:hidden;flex:0 0 auto;background:#1c1d20}
  .nf-ialb .c img{width:100%;height:100%;object-fit:cover;display:block}
  .nf-ialb>div:last-child{min-width:0} .nf-ialb .t{font-size:26px;font-weight:600;line-height:1.15;overflow-wrap:anywhere;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden} .nf-ialb .a{font-size:19px;margin-top:6px} .nf-ialb .y{font-size:16px;color:var(--ink-2);margin-top:4px}
  .nf-kv{display:grid;grid-template-columns:150px 1fr;gap:0 16px;font-size:16px;margin:0}
  .nf-kv dt{color:var(--ink-2);padding:8px 0;border-bottom:1px solid var(--line)}
  .nf-kv dd{margin:0;padding:9px 0;border-bottom:1px solid var(--line);font-family:var(--mono);font-size:15px;color:var(--ink);overflow-wrap:anywhere}
  .nf-deck{position:relative;z-index:1;height:var(--nf-deck);flex:0 0 auto;padding:6px 28px 16px;display:flex;flex-direction:column;justify-content:center;gap:12px;
           overflow:hidden;transition:opacity .45s ease,height .6s cubic-bezier(.2,.7,.2,1),padding .6s ease}
  .nf-prog{display:grid;grid-template-columns:52px 1fr 52px;align-items:center;gap:14px;font-family:var(--mono);font-size:12.5px;color:var(--ink-2)}
  .nf-prog .t2{text-align:right}
  .nf-bar{position:relative;height:22px;cursor:pointer;touch-action:none}
  .nf-bar::before{content:'';position:absolute;left:0;right:0;top:9px;height:4px;border-radius:2px;background:rgba(255,255,255,.12)}
  .nf-bar i{position:absolute;left:0;top:9px;height:4px;border-radius:2px;background:var(--amber);width:0}
  .nf-bar b{position:absolute;top:4px;width:14px;height:14px;margin-left:-7px;border-radius:50%;background:var(--ink);box-shadow:0 1px 4px rgba(0,0,0,.5)}
  .nf-row{display:grid;grid-template-columns:1fr auto 1fr;align-items:center;gap:20px}
  .nf-now{min-width:0;display:flex;align-items:center;gap:12px}
  .nf-mini{position:relative;width:44px;height:44px;border-radius:6px;overflow:hidden;flex:0 0 auto;display:none;background:#1c1d20}
  .nf-mini img{width:100%;height:100%;object-fit:cover;display:block}
  .nf-tt{font-size:17px;font-weight:500;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;display:none}
  #nf.m-meters .nf-mini,#nf.m-info .nf-mini,#nf.m-meters .nf-tt,#nf.m-info .nf-tt{display:block}
  .nf-path{font-family:var(--mono);font-size:12px;color:var(--ink-2);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;margin-top:2px}
  .nf-path .d{display:inline-block;width:7px;height:7px;border-radius:50%;background:var(--ink-3);margin-right:8px;vertical-align:1px}
  .nf-path.bp .d{background:var(--amber)}
  .nf-tport{display:flex;gap:8px}
  .nf-tile{width:58px;height:46px;border-radius:10px;border:1px solid var(--line-2);background:rgba(23,24,26,.55);color:var(--ink);
           display:inline-flex;align-items:center;justify-content:center;cursor:pointer;transition:background .12s,border-color .12s,transform .06s}
  .nf-tile:hover{border-color:var(--ink-2)} .nf-tile:active{transform:scale(.95)}
  .nf-tile svg{width:20px;height:20px}
  .nf-tile.primary{background:var(--amber);border-color:var(--amber);color:var(--on-accent)}
  .nf-tile.on{color:var(--amber);border-color:var(--amber-dim)}
  .nf-vol{justify-self:end;display:flex;align-items:center;gap:8px}
  .nf-vol .nf-tile{width:46px}
  .nf-vol .lvl{width:120px;height:4px;border-radius:2px;background:rgba(255,255,255,.12);position:relative}
  .nf-vol .lvl i{position:absolute;left:0;top:0;bottom:0;border-radius:2px;background:var(--ink-2)}
  .nf-vsep{width:1px;height:26px;background:var(--line);margin:0 6px}
  /* idle: controls fold away and the stage grows; first touch only wakes */
  #nf.idle .nf-top,#nf.idle .nf-deck{opacity:0;pointer-events:none}
  #nf.idle .nf-top{height:0} #nf.idle .nf-deck{height:0;padding-top:0;padding-bottom:0}
  #nf.idle .nf-cov{padding-top:34px;padding-bottom:40px}
  .nf-iline{position:absolute;left:0;right:0;bottom:0;height:3px;z-index:2;opacity:0;transition:opacity .6s ease}
  .nf-iline i{display:block;height:100%;background:var(--amber);width:0}
  #nf.idle .nf-iline{opacity:.9}
  .nf-cap{position:absolute;left:44px;bottom:26px;z-index:2;opacity:0;transition:opacity .6s ease;pointer-events:none}
  .nf-cap .ct{font-size:22px;font-weight:600} .nf-cap .ca{font-size:15px;color:var(--ink-2);margin-top:3px}
  #nf.idle.m-meters .nf-cap,#nf.idle.m-info .nf-cap{opacity:1}
  /* queue: a soft floating panel from the right; the deck stays usable */
  .nf-qscrim{position:absolute;left:0;right:0;top:0;bottom:var(--nf-deck);z-index:3;background:rgba(10,10,12,.5);opacity:0;pointer-events:none;transition:opacity .35s ease}
  #nf.q-open .nf-qscrim{opacity:1;pointer-events:auto}
  .nf-queue{position:absolute;top:12px;right:12px;bottom:calc(var(--nf-deck) + 6px);width:min(460px,42vw);z-index:4;display:flex;flex-direction:column;
            background:rgb(22,23,25);border:1px solid var(--line-2);border-radius:16px;
            overflow:hidden;box-shadow:0 24px 60px -18px rgba(0,0,0,.7);transform:translateX(calc(100% + 24px));transition:transform .38s cubic-bezier(.2,.7,.2,1);touch-action:pan-y}
  #nf.q-open .nf-queue{transform:none}
  .nf-qh{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:14px 12px 12px 20px;border-bottom:1px solid var(--line)}
  .nf-qh h3{margin:0;font-size:17px;font-weight:500}
  .nf-qsum{font-family:var(--mono);font-size:12px;color:var(--ink-3);margin-top:3px}
  .nf-qclr{display:inline-flex;align-items:center;gap:6px;height:36px;box-sizing:border-box;padding:0 14px 0 11px;flex:0 0 auto;background:rgba(23,24,26,.6);border:1px solid var(--line);border-radius:10px;color:var(--ink);font-family:var(--sans);font-size:13.5px;font-weight:500;cursor:pointer;transition:background .12s,color .12s,border-color .12s,transform .06s}
  .nf-qclr:hover{background:#232528} .nf-qclr:active{transform:scale(.97)} .nf-qclr svg{width:15px;height:15px;color:var(--amber)}
  .nf-qclr.arm{background:var(--amber);border-color:var(--amber);color:var(--on-accent)} .nf-qclr.arm svg{color:var(--on-accent)}
  .nf-qclr:disabled{opacity:.35;cursor:default}
  .nf-ql{flex:1;min-height:0;overflow-y:auto;padding:0 10px 22px;overscroll-behavior:contain}
  .nf-qa{position:sticky;top:0;z-index:1;display:flex;align-items:center;gap:12px;padding:14px 10px 9px;background:rgb(22,23,25)}
  .nf-qa .c{position:relative;width:38px;height:38px;border-radius:6px;overflow:hidden;flex:0 0 auto;background:#1c1d20}
  .nf-qa .c img{width:100%;height:100%;object-fit:cover;display:block}
  .nf-qa .t{font-size:14px;font-weight:500} .nf-qa .a{font-size:12.5px;color:var(--ink-2);margin-top:1px}
  .nf-qr{display:grid;grid-template-columns:26px minmax(0,1fr) auto;gap:12px;align-items:baseline;width:100%;padding:11px 10px;border:0;
         border-bottom:1px solid var(--line);background:none;color:var(--ink);text-align:left;cursor:pointer;border-radius:0}
  .nf-qr:hover{background:#1e2023}
  .nf-qr .n{font-family:var(--mono);font-size:12px;color:var(--ink-3);display:flex;justify-content:flex-end;align-items:flex-end;height:16px}
  .nf-qr .ti{font-size:14.5px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .nf-qr .ar{font-size:12px;color:var(--ink-2);margin-top:2px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
  .nf-qr .d{font-family:var(--mono);font-size:12px;color:var(--ink-2)}
  .nf-qr.past .ti,.nf-qr.past .d,.nf-qr.past .ar{color:var(--ink-3)}
  .nf-qr.cur .ti,.nf-qr.cur .d{color:var(--amber)}
  .nf-qeq{display:none;align-items:flex-end;gap:2px;height:14px}
  .nf-qeq i{width:2.5px;height:14px;background:var(--amber);border-radius:1px;transform-origin:bottom;transform:scaleY(.3);animation:eqb .9s ease-in-out infinite}
  .nf-qeq i:nth-child(2){animation-delay:-.55s} .nf-qeq i:nth-child(3){animation-delay:-.25s}
  #nf.paused .nf-qeq i{animation-play-state:paused}
  .nf-qr.cur .num{display:none} .nf-qr.cur .nf-qeq{display:inline-flex}
  .nf-qmore{padding:14px 10px 0;font-size:13px;color:var(--ink-3)}
  @media (max-height:560px){
    #nf{--nf-top:50px;--nf-deck:112px}
    .nf-cov{gap:28px;padding:4px 28px 10px} .nf-meta .pos{margin-bottom:8px}
    .nf-mview .pos{display:none} .nf-mm{margin:10px 0 8px}
    .nf-tile{width:50px;height:42px} .nf-vol .lvl{width:80px} .nf-deck{gap:8px;padding-bottom:10px}
  }
  @media (max-width:820px){
    .nf-top{padding:0 16px} .nf-deck{padding-left:16px;padding-right:16px} .nf-cov{padding-left:20px;padding-right:20px;gap:24px}
    .nf-where{display:none} .nf-vol .lvl{width:64px} .nf-info{grid-template-columns:1fr;gap:18px;padding:8px 20px}
    .nf-row{gap:10px} .nf-tport{gap:5px} .nf-tile{width:46px}
    .nf-queue{left:8px;right:8px;top:8px;width:auto}
  }
  @media (prefers-reduced-motion:reduce){ .nf-track,.nf-queue,.nf-qscrim{transition:none} }
</style></head><body>
<div class="screen">
  <div class="bar"><div class="brandrow"><div class="brand">CADENCE<span class="dot">.</span></div>
      <div class="navseg" id="nav" role="group" aria-label="Section"><button data-v="music" aria-pressed="true">Music</button><button data-v="streams" aria-pressed="false">Streams</button></div></div>
    <div class="barR"><button class="sbtn" id="sbtn" aria-label="Search"></button><button class="roombtn" id="roombtn" aria-label="Rooms" hidden></button><div class="status" id="status">connecting…</div></div></div>
  <div id="app"><div class="msg">Loading your library…</div></div>
  <div id="az-big" aria-hidden="true"></div>
  <div id="rooms" aria-hidden="true"><div class="rbox"><div class="rtop"><h2>Rooms</h2><button class="px" id="rooms-x" aria-label="Close">&#x2715;</button></div>
    <div class="rhint">Tap a room to control it from this screen. <b>Join</b> plays what that room is playing; <b>Add</b> sends what’s playing here to that room.</div>
    <div class="rlist" id="rlist"></div><div class="rdev" id="rdev" hidden></div></div></div>
  <div id="az-pick" aria-hidden="true"><div class="pbox"><div class="ptop"><h2>Jump to</h2><button class="px" id="az-x">&#x2715;</button></div>
    <div class="letters" id="az-letters"></div></div></div>
</div>
<div class="npbar" id="npbar" hidden>
  <div class="np-cover" id="np-cover"><img id="np-img" alt=""></div>
  <div class="eq" id="np-eq"><i></i><i></i><i></i><i></i></div>
  <div class="np-meta" id="np-meta"><div class="np-title" id="np-title"></div><div class="np-sub" id="np-artist"></div></div>
  <div class="np-ctrl">
    <button id="np-prev" title="Previous"></button>
    <button id="np-play" class="big" title="Play/pause"></button>
    <button id="np-next" title="Next"></button>
  </div>
  <div class="np-vol"><button id="np-voldn" title="Volume down"></button><input id="np-volume" type="range" min="0" max="100" value="50"><button id="np-volup" title="Volume up"></button></div>
</div>
<script>
const HOME=('__PLAYER_MAC__' || '-').toLowerCase();              // the player built into this Pi
let PLAYER=(()=>{ try{ return (localStorage.getItem('cadence.room')||'').toLowerCase()||HOME; }catch(e){ return HOME; } })();   // the room this screen controls
const IC={
 prev:'<svg viewBox="0 0 24 24" fill="currentColor"><rect x="5" y="5" width="3" height="14" rx="1.5"/><path d="M20 6.4v11.2c0 1.1-1.24 1.77-2.17 1.16l-8.5-5.6a1.4 1.4 0 0 1 0-2.32l8.5-5.6C18.76 4.63 20 5.3 20 6.4z"/></svg>',
 next:'<svg viewBox="0 0 24 24" fill="currentColor"><path d="M4 6.4v11.2c0 1.1 1.24 1.77 2.17 1.16l8.5-5.6a1.4 1.4 0 0 0 0-2.32l-8.5-5.6C5.24 4.63 4 5.3 4 6.4z"/><rect x="16" y="5" width="3" height="14" rx="1.5"/></svg>',
 play:'<svg viewBox="0 0 24 24" fill="currentColor"><path d="M7 5.9c0-1.16 1.27-1.87 2.26-1.25l9.8 6.1a1.47 1.47 0 0 1 0 2.5l-9.8 6.1C8.27 20.07 7 19.36 7 18.2z"/></svg>',
 pause:'<svg viewBox="0 0 24 24" fill="currentColor"><rect x="6" y="5" width="4" height="14" rx="2"/><rect x="14" y="5" width="4" height="14" rx="2"/></svg>',
 shuffle:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="16 3 21 3 21 8"/><path d="M4 20 21 3"/><polyline points="21 16 21 21 16 21"/><path d="M15 15l6 6"/><path d="M4 4l5 5"/></svg>',
 repeat:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="17 2 21 6 17 10"/><path d="M3 12V9a4 4 0 0 1 4-4h14"/><polyline points="7 22 3 18 7 14"/><path d="M21 12v3a4 4 0 0 1-4 4H3"/></svg>',
 repeatOne:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><polyline points="17 2 21 6 17 10"/><path d="M3 12V9a4 4 0 0 1 4-4h14"/><polyline points="7 22 3 18 7 14"/><path d="M21 12v3a4 4 0 0 1-4 4H3"/><text x="12" y="15.5" font-size="9" font-weight="700" fill="currentColor" stroke="none" text-anchor="middle" font-family="sans-serif">1</text></svg>',
 vol:'<svg viewBox="0 0 24 24"><path fill="currentColor" d="M11 5.2 6.5 9H3.2a1 1 0 0 0-1 1v4a1 1 0 0 0 1 1h3.3l4.5 3.8a1 1 0 0 0 1.65-.77V5.97A1 1 0 0 0 11 5.2z"/><path fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" d="M15.5 9.2a4 4 0 0 1 0 5.6"/></svg>',
 voldn:'<svg viewBox="0 0 24 24"><path fill="currentColor" d="M11 5.2 6.5 9H3.2a1 1 0 0 0-1 1v4a1 1 0 0 0 1 1h3.3l4.5 3.8a1 1 0 0 0 1.65-.77V5.97A1 1 0 0 0 11 5.2z"/><path fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" d="M15.5 9.2a4 4 0 0 1 0 5.6"/></svg>',
 volup:'<svg viewBox="0 0 24 24"><path fill="currentColor" d="M11 5.2 6.5 9H3.2a1 1 0 0 0-1 1v4a1 1 0 0 0 1 1h3.3l4.5 3.8a1 1 0 0 0 1.65-.77V5.97A1 1 0 0 0 11 5.2z"/><path fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" d="M15.5 9.2a4 4 0 0 1 0 5.6"/><path fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" d="M18.7 6.3a8 8 0 0 1 0 11.4"/></svg>',
 back:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"><path d="M15 5l-7 7 7 7"/></svg>',
 queue:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M4 6h12M4 12h12M4 18h7"/><path d="M18 14v6M15 17h6"/></svg>'
};
const PALETTE=[{bg:'#2f4b4a',fg:'#7fb3a6'},{bg:'#4a3326',fg:'#c98a5a'},{bg:'#432026',fg:'#b5687a'},
{bg:'#2b3a52',fg:'#7fa0cf'},{bg:'#33402a',fg:'#93b06a'},{bg:'#40304f',fg:'#a487c0'},
{bg:'#4d4326',fg:'#cbb562'},{bg:'#2d2d33',fg:'#9a9aa8'},{bg:'#3a2b3a',fg:'#b083a8'},
{bg:'#26403a',fg:'#6fb39a'}];
function hash(s){let h=0;for(let i=0;i<s.length;i++)h=(h*31+s.charCodeAt(i))>>>0;return h;}
function motif(i,fg){const m=i%7;
 if(m===0)return `<circle cx="50" cy="50" r="30" fill="none" stroke="${fg}" stroke-width="4"/><circle cx="50" cy="50" r="18" fill="none" stroke="${fg}" stroke-width="4"/><circle cx="50" cy="50" r="5" fill="${fg}"/>`;
 if(m===1){let b='';for(let k=0;k<5;k++){const h=18+((i*7+k*13)%40);b+=`<rect x="${22+k*12}" y="${72-h}" width="7" height="${h}" fill="${fg}"/>`;}return b;}
 if(m===2)return `<path d="M20 80 L80 20" stroke="${fg}" stroke-width="6"/><path d="M20 55 L55 20" stroke="${fg}" stroke-width="6" opacity=".55"/>`;
 if(m===3){let d='';for(let r=0;r<4;r++)for(let c=0;c<4;c++)d+=`<circle cx="${26+c*16}" cy="${26+r*16}" r="3.4" fill="${fg}"/>`;return d;}
 if(m===4)return `<circle cx="50" cy="50" r="26" fill="none" stroke="${fg}" stroke-width="3"/><circle cx="76" cy="50" r="6" fill="${fg}"/>`;
 if(m===5)return `<path d="M18 50 Q31 26 44 50 T70 50 T96 50" fill="none" stroke="${fg}" stroke-width="4"/>`;
 return `<rect x="20" y="34" width="60" height="4" fill="${fg}"/><rect x="20" y="48" width="60" height="4" fill="${fg}" opacity=".7"/><rect x="20" y="62" width="40" height="4" fill="${fg}" opacity=".45"/>`;}
function cover(seed){const h=hash(seed);const p=PALETTE[h%PALETTE.length];
 return `<svg viewBox="0 0 100 100" xmlns="http://www.w3.org/2000/svg"><rect width="100" height="100" fill="${p.bg}"/>${motif(h,p.fg)}</svg>`;}
function esc(s){return (s||'').replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));}

const TYPES={flc:'FLAC',mp3:'MP3',alc:'ALAC',aac:'AAC',mp4:'AAC',m4a:'AAC',ogg:'OGG',ogf:'OGG',
  ops:'Opus',opus:'Opus',wav:'WAV',aif:'AIFF',aiff:'AIFF',dsf:'DSD',dff:'DSD',wma:'WMA',ape:'APE',wvp:'WavPack',wv:'WavPack'};
function ftype(t){ if(!t) return ''; return TYPES[String(t).toLowerCase()]||String(t).toUpperCase(); }
function fkhz(sr){ sr=parseInt(sr,10); if(!sr) return ''; const k=sr/1000; return (k%1===0?k:k.toFixed(1))+' kHz'; }
function fdur(s){ s=Math.round(parseFloat(s)||0); return Math.floor(s/60)+':'+String(s%60).padStart(2,'0'); }
function ftotal(sec){ sec=Math.round(sec); const m=Math.floor(sec/60); if(m<60) return m+' min'; return Math.floor(m/60)+'h '+(m%60)+'m'; }

const app=document.getElementById('app'), status=document.getElementById('status');
let arts=[], wallEl=null, curId=null, curMode='stop';
let SECTION='music', streamsEl=null, curUrl='', curTitle='', radio={items:[],cmd:'',at:0}, sStack=[], sRootScroll=0, streamApps={items:[],at:0}, streamSel=null;
let curAlbum=null, hasTrack=false, curShuffle=0, curRepeat=0, curVol=0, npElapsed=0, npDuration=0, curCoverid='', lastTrackId=null, lastManualScroll=0, progScroll=false;
const stack=[];

async function lms(cmd,pid){
  const res=await fetch('/lms',{method:'POST',headers:{'Content-Type':'application/json'},
    body:JSON.stringify({id:1,method:'slim.request',params:[pid||'-',cmd]})});
  if(!res.ok) throw new Error('proxy '+res.status);
  const j=await res.json();
  if(!j || !j.result) throw new Error('no result from LMS');
  return j.result;
}
function pcmd(cmd){ return lms(cmd,PLAYER); }
function refresh(){ setTimeout(poll,150); }

/* ---- playback ---- */
function playAlbum(al,idx){ pcmd(['playlistcontrol','cmd:load','album_id:'+al.id])
  .then(()=> (idx>0? pcmd(['playlist','index',String(idx)]) : null)).then(refresh).catch(()=>{}); }
function queueAlbum(al){ pcmd(['playlistcontrol','cmd:add','album_id:'+al.id]).then(refresh).catch(()=>{}); }
function shuffleAlbum(al){ pcmd(['playlistcontrol','cmd:load','album_id:'+al.id])
  .then(()=>pcmd(['playlist','shuffle','1'])).then(refresh).catch(()=>{}); }
function playArtist(id,shuffle){ pcmd(['playlistcontrol','cmd:load','artist_id:'+id])
  .then(()=> shuffle? pcmd(['playlist','shuffle','1']) : null).then(refresh).catch(()=>{}); }
function tPlay(){ pcmd(['pause']).then(refresh).catch(()=>{}); }
function tNext(){ pcmd(['playlist','index','+1']).then(refresh).catch(()=>{}); }
function tPrev(){ pcmd(['playlist','index','-1']).then(refresh).catch(()=>{}); }
function tVol(v){ pcmd(['mixer','volume',String(v)]).catch(()=>{}); }

/* ---- now-playing bar ---- */
/* A track's picture: a stream (TVHeadend radio, Bandcamp...) carries its own picture address (artwork_url);
   library music uses its cover ID. Streams' cover IDs are negative and only hold what LMS stored itself. */
const artOf=(c,sz)=>{ if(!c) return null; const cid=c.coverid==null?'':String(c.coverid), u=c.artwork_url||'', q=sz?'&s='+sz:'';
  if(u&&(!cid||cid.charAt(0)==='-')) return '/art?u='+encodeURIComponent(u)+q;
  return cid?'/cover?id='+encodeURIComponent(cid)+q:null; };       // sz: 120 thumbnail, 360 tile, 720 album page, 1000 full screen
const npbar=document.getElementById('npbar');
async function poll(){
  if(PLAYER==='-') return;
  try{
    const s=await lms(['status','-',1,'tags:acdleKuN'],PLAYER);
    const cur=(s.playlist_loop&&s.playlist_loop[0])||null;
    const tracks=parseInt(s.playlist_tracks||0);
    if(!cur || tracks===0){ npbar.hidden=true; hasTrack=false; curId=null; curMode='stop'; curAlbum=null; markNowPlaying(); return; }
    hasTrack=true;
    document.getElementById('np-title').textContent=cur.title||'';
    document.getElementById('np-artist').textContent=[cur.artist,cur.album||(/^[a-z]+:\/\//i.test(cur.remote_title||'')?'':cur.remote_title)].filter(Boolean).join(' — ');   // radio: the station's name in the album's place, as Material Skin
    const img=document.getElementById('np-img');
    const art=artOf(cur,120); img.onerror=()=>{ img.style.visibility='hidden'; img._fail={art,at:Date.now(),n:((img._fail&&img._fail.art===art)?img._fail.n:0)+1}; };
    img.onload=()=>{ img._ok=art; img._fail=null; img.style.visibility='visible'; };
    const f=img._fail&&img._fail.art===art?img._fail:null;
    if(art&&f&&f.n<5&&Date.now()-f.at>2000*f.n){ img.src=art+'&r='+f.n; img.style.visibility='visible'; }   // didn't load: try again a little later
    else if(art&&!f){ if(img.getAttribute('src')!==art&&img._ok!==art) img.src=art; img.style.visibility='visible'; }
    else if(art){}
    else { img.removeAttribute('src'); img.style.visibility='hidden'; }
    document.getElementById('np-play').innerHTML=(s.mode==='play')?IC.pause:IC.play;
    document.getElementById('np-eq').classList.toggle('paused', s.mode!=='play');
    curId=(cur.id!=null?cur.id:null); curMode=s.mode||'stop'; curCoverid=cur.coverid||''; curUrl=cur.url||''; curTitle=cur.title||''; markNowPlaying(); markStations();
    if(curId!==lastTrackId){ lastTrackId=curId; centrePlaying(); }
    const vol=Math.round(parseFloat(s['mixer volume']||0));
    const vs=document.getElementById('np-volume');
    if(document.activeElement!==vs) vs.value=vol;
    curAlbum = cur.album_id!=null ? {id:cur.album_id, album:cur.album, artist:cur.artist, artwork_track_id:cur.coverid} : null;
    curShuffle=parseInt(s['playlist shuffle']||0); curRepeat=parseInt(s['playlist repeat']||0);
    curVol=Math.round(parseFloat(s['mixer volume']||0));
    npDuration=parseFloat(cur.duration||s.duration||0)||0; npElapsed=parseFloat(s.time||0)||0;
    const topv = stack.length? stack[stack.length-1] : null;
    if(topv && topv.dataset.follow==='1' && curAlbum && curAlbum.id!=null && topv.dataset.albumId!==String(curAlbum.id)){
      followSwap();
    }
    updateBarVisibility(); updateTransport();
  }catch(e){}
}
/* ---- rooms: every LMS player is a room; this screen controls one, and rooms can be linked (LMS sync) ---- */
const RIC={spk:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="6" y="2.5" width="12" height="19" rx="2.5"/><circle cx="12" cy="14.5" r="3.6"/><circle cx="12" cy="7" r="1.2"/></svg>',
  chev:'<svg class="chev" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"><path d="M6 9l6 6 6-6"/></svg>'};
let ROOMS=[], roomsAt=0, roomsBusy=false, roomsTimer=null;
const roomsEl=document.getElementById('rooms'), rlist=document.getElementById('rlist'), roomBtn=document.getElementById('roombtn');
const roomOf=id=>ROOMS.find(r=>r.id===id);
const linkedTo=r=>r&&r.group?ROOMS.filter(x=>x!==r&&x.group===r.group):[];       // the other rooms in its group
async function loadRooms(){
  if(roomsBusy) return; roomsBusy=true;
  try{
    const ps=((await lms(['players',0,100])).players_loop)||[];
    const st=await Promise.all(ps.map(p=>lms(['status','-',1,'tags:a'],p.playerid).catch(()=>null)));
    ROOMS=ps.map((p,i)=>{ const s=st[i]||{}, c=(s.playlist_loop&&s.playlist_loop[0])||null, id=String(p.playerid).toLowerCase();
      return {id, name:p.name||id, on:String(p.connected)==='1', mode:s.mode||'stop', title:c?c.title||'':'', artist:c?c.artist||'':'',
              group:s.sync_master?String(s.sync_master).toLowerCase():null}; });
    ROOMS.sort((a,b)=>(b.id===HOME)-(a.id===HOME)||a.name.localeCompare(b.name));   // this Pi's own player first
    roomsAt=Date.now();
    if(PLAYER!==HOME&&PLAYER!=='-'&&ROOMS.length&&!roomOf(PLAYER)){ PLAYER=HOME; try{ localStorage.removeItem('cadence.room'); }catch(e){} }   // that player has gone from LMS
    if(HOME==='-'&&!roomOf(PLAYER)&&ROOMS.length){                 // no player of its own (server install): control one that's there
      const on=ROOMS.filter(r=>r.on), pick=on.find(r=>r.mode==='play')||on[0]||ROOMS[0];
      roomsBusy=false; setRoom(pick.id); return;
    }
    drawRoomBtn(); if(roomsEl.classList.contains('open')) drawRooms();
    syncMeterRoom();
  }catch(e){} finally{ roomsBusy=false; }
}
function drawRoomBtn(){
  const r=roomOf(PLAYER); if(!ROOMS.length||(!r&&PLAYER==='-')){ roomBtn.hidden=true; return; }
  const n=linkedTo(r).length;
  roomBtn.innerHTML=`<span class="ic">${RIC.spk}</span><span class="nm">${esc(r?r.name:'Choose a room')}</span>${n?`<span class="plus">+${n}</span>`:''}${RIC.chev}`;
  roomBtn.hidden=false;
  const w=document.querySelector('#nf .nf-where'); if(w) w.textContent=roomWhere();
}
function roomWhere(){ const r=roomOf(PLAYER); if(!r) return 'Playing on this player'; const l=linkedTo(r);
  return 'Playing on '+r.name+(l.length?' + '+l.map(x=>x.name).join(', '):''); }
function drawRooms(){
  const cur=roomOf(PLAYER);
  rlist.innerHTML=ROOMS.map(r=>{
    const isCur=r.id===PLAYER, linked=!isCur&&cur&&r.group&&r.group===cur.group, grouped=linkedTo(r).length>0;
    const what=!r.on?'Not connected':r.title?`${r.mode==='play'?'<span class="rq"><i></i><i></i><i></i></span> ':r.mode==='pause'?'Paused · ':''}${esc(r.title)}${r.artist?' · '+esc(r.artist):''}`:'Nothing playing';
    let acts='';
    if(isCur){ if(grouped) acts=`<button data-act="leave" data-id="${r.id}">Leave</button>`; }
    else if(linked) acts=`<button data-act="unlink" data-id="${r.id}">Unlink</button>`;
    else if(cur){ const dis=r.on&&cur.on?'':' disabled';
      acts=`<button data-act="join" data-id="${r.id}"${dis||(r.title?'':' disabled')}>Join</button><button class="pri" data-act="add" data-id="${r.id}"${dis||(cur.title?'':' disabled')}>Add</button>`; }
    return `<div class="room${isCur?' cur':''}${r.on?'':' off'}"><button class="pick" data-pick="${r.id}"${r.on||isCur?'':' disabled'}><span class="ri">${RIC.spk}</span>
      <span style="min-width:0"><span class="rn"><span>${esc(r.name)}</span>${isCur?'<span class="tag here">This screen</span>':''}${linked?'<span class="tag link">Linked</span>':''}${r.id===HOME&&!isCur?'<span class="tag">Main</span>':''}${BPL.on&&r.id===bpMac()?'<span class="tag dev">This device</span>':''}${/^02:b7:/i.test(r.id)?'<span class="tag dev">Bluetooth</span>':''}</span>
      <span class="rs">${what}${grouped&&isCur?' · with '+esc(linkedTo(r).map(x=>x.name).join(', ')):''}</span></span></button>
      <span class="acts">${acts}</span></div>`; }).join('')||'<div class="room"><span class="rs">No players found in LMS</span></div>';
  drawBpRow();
}
function openRooms(){ roomsEl.classList.add('open'); roomsEl.setAttribute('aria-hidden','false'); drawRooms(); loadRooms();
  clearInterval(roomsTimer); roomsTimer=setInterval(loadRooms,3000); }
function closeRooms(){ roomsEl.classList.remove('open'); roomsEl.setAttribute('aria-hidden','true'); clearInterval(roomsTimer); roomsTimer=null; }
function chooseRoom(id){
  if(id===PLAYER){ closeRooms(); return; }
  setRoom(id); closeRooms();
}
function setRoom(id){                                        // switch in place (a reload would cut this device's own audio)
  try{ if(id===HOME) localStorage.removeItem('cadence.room'); else localStorage.setItem('cadence.room',id); }catch(e){}
  PLAYER=id; curId=null; lastTrackId=null; hasTrack=false; curAlbum=null;
  if(window.nfClose) window.nfClose();
  drawRoomBtn(); poll(); loadRooms();
}
async function roomAct(act,id){
  const nap=ms=>new Promise(r=>setTimeout(r,ms));
  try{
    if(act==='join'){ await lms(['power','1'],PLAYER); await lms(['sync',id],PLAYER); }          // this room takes that room's music
    else if(act==='add'){ await lms(['power','1'],id); await lms(['sync',PLAYER],id); }          // that room takes this room's music
    else if(act==='unlink') await lms(['sync','-'],id);
    else if(act==='leave') await lms(['sync','-'],PLAYER);
  }catch(e){}
  await nap(350); await loadRooms(); refresh();
}
roomBtn.addEventListener('click',openRooms);
document.getElementById('rooms-x').addEventListener('click',closeRooms);
roomsEl.addEventListener('click',e=>{ if(e.target===roomsEl){ closeRooms(); return; }
  const a=e.target.closest('[data-act]'); if(a&&!a.disabled){ a.disabled=true; roomAct(a.dataset.act,a.dataset.id); return; }
  const p=e.target.closest('[data-pick]'); if(p&&!p.disabled) chooseRoom(p.dataset.pick);
  const d=e.target.closest('[data-bpgo]'); if(d){ d.dataset.bpgo==='1'?bpHere():bpStop(); } });
document.addEventListener('keydown',e=>{ if(e.key==='Escape'&&roomsEl.classList.contains('open')) closeRooms(); });
/* the meters read this Pi's own player, so they only belong to a room that is (or is linked with) it */
function meterSource(){                                     // 'dev': this device's own audio, 'pi': the main player's, null: neither
  const r=roomOf(PLAYER), with_=id=>id===PLAYER||!!(r&&r.group&&(roomOf(id)||{}).group===r.group);
  if(typeof BPL!=='undefined'&&BPL.on&&BPL.anL&&with_(bpMac())) return 'dev';   // playing here (or linked with here): measure it here
  if(PLAYER===HOME||with_(HOME)) return 'pi';
  return null; }
function meterRoomOK(){ return !!meterSource(); }
function syncMeterRoom(){ if(window.__meterRoom) try{ window.__meterRoom(); }catch(e){} }   // set by full-screen now playing
loadRooms(); setInterval(()=>{ if(!document.hidden) loadRooms(); },10000);
/* ---- This device as a room: the browser becomes a real LMS player, and LMS keeps it in sync ----
   The main Pi is the clock. Every chunk of audio arrives stamped with when it should be heard (Pi time); this
   device learns how its clock differs from the Pi's and plays each chunk at that moment through its own output.
   Its speakers' own delay (a TV, a soundbar) is set in LMS: Player settings > Audio > Player Audio Delay. */
const IS_LOCAL='__IS_LOCAL__'==='1';                 // the player's own screen already plays through the hi-fi
if(IS_LOCAL){                                         // the touch screen: hide the pointer; a real mouse brings it back until it rests for 3 s
  const R=document.documentElement; let curT=0; R.classList.add('nocur','own');
  addEventListener('pointermove',e=>{ if(e.pointerType!=='mouse') return;
    R.classList.remove('nocur'); clearTimeout(curT); curT=setTimeout(()=>R.classList.add('nocur'),3000); },{passive:true,capture:true});
}
const BPL={on:false,ctx:null,gain:null,keep:null,ctrl:null,next:0,q:[],fresh:true,retry:null,syncT:null,repT:null,off:null,rtt:1e9,
           errs:[],err:0,drops:0,gaps:0,status:'',wake:null,seen:false};
const bpOK=()=>!IS_LOCAL&&!!(window.AudioContext||window.webkitAudioContext)&&!!window.ReadableStream;
function bpMac(){ let m=null; try{ m=localStorage.getItem('cadence.bpmac'); }catch(e){}       // the same player in LMS every time
  if(!m||!/^02:ca:de(:[0-9a-f]{2}){3}$/.test(m)){ m='02:ca:de:'+[0,0,0].map(()=>(Math.random()*256|0).toString(16).padStart(2,'0')).join(':');
    try{ localStorage.setItem('cadence.bpmac',m); }catch(e){} }
  return m; }
function bpName(){ let n=''; try{ n=localStorage.getItem('cadence.bpname')||''; }catch(e){} return n||('Browser '+bpMac().slice(-5).replace(':','')); }
async function bpClock(){ let best=null;                   // this clock vs the Pi's: the quickest of 8 round trips
  for(let i=0;i<8;i++){ const t0=performance.timeOrigin+performance.now();
    try{ const j=await (await fetch('/time',{cache:'no-store'})).json(), t1=performance.timeOrigin+performance.now(), rtt=t1-t0;
      if(!best||rtt<best.rtt) best={rtt,off:j.t-(t0+t1)/2}; }catch(e){} }
  if(best){ BPL.off=best.off; BPL.rtt=best.rtt; } }        // off = Pi clock minus this clock (ms)
function bpCtxAt(ctx,epoch){ const ts=ctx.getOutputTimestamp?ctx.getOutputTimestamp():null;   // wall time -> audio clock, as heard
  if(ts&&ts.contextTime>0&&ts.performanceTime>0) return ts.contextTime+(epoch-(performance.timeOrigin+ts.performanceTime))/1000;
  return ctx.currentTime-(ctx.outputLatency||ctx.baseLatency||0)+(epoch-(performance.timeOrigin+performance.now()))/1000; }
function bpFlush(){ BPL.q.forEach(x=>{ try{ x.onended=null; x.stop(); }catch(e){} }); BPL.q=[]; BPL.next=0; BPL.fresh=true; }
function bpPlay(rate,pcm,t,bits){
  const b24=bits===24, frames=Math.floor(pcm.byteLength/(b24?6:4)), ctx=BPL.ctx; if(!ctx||!frames||BPL.off==null) return;
  const ab=ctx.createBuffer(2,frames,rate), L=ab.getChannelData(0), R=ab.getChannelData(1);
  if(b24){ const u=pcm, s24=o=>{ const v=u[o]|(u[o+1]<<8)|(u[o+2]<<16); return (v&0x800000?v-0x1000000:v)/8388608; };   // 24-bit, full resolution
    for(let i=0,o=0;i<frames;i++,o+=6){ L[i]=s24(o); R[i]=s24(o+3); } }
  else { const dv=new DataView(pcm.buffer,pcm.byteOffset,pcm.byteLength);
    for(let i=0;i<frames;i++){ L[i]=dv.getInt16(i*4,true)/32768; R[i]=dv.getInt16(i*4+2,true)/32768; } }
  const now=ctx.currentTime, dur=ab.duration, target=bpCtxAt(ctx,t-BPL.off);   // the stamped moment, on this device's clock
  let r2=1, skip=0;
  if(BPL.next<now+0.01){                                  // starting, after a flush, or ran dry
    if(target+dur<now+0.03){ BPL.drops++; return; }       // already past: drop it
    if(!BPL.fresh) BPL.gaps++; BPL.fresh=false;
    BPL.next=Math.max(target,now+0.02); skip=BPL.next-target;   // start partway in, so the sound lands exactly on its stamp
  }
  else { const e=BPL.next-target;
    if(e>0.03){ BPL.drops++; return; }                    // behind the timeline: drop until caught up (audio arrives seconds ahead)
    if(e<-0.03) BPL.next=target;                          // ahead: a short gap
    else r2=1+Math.max(-0.003,Math.min(0.003,e*0.2)); }   // on time: steer gently (at most 0.3%, inaudible)
  BPL.errs.push(BPL.next-skip-target);                    // how late this chunk really starts against its stamp
  const src=ctx.createBufferSource(); src.buffer=ab; src.playbackRate.value=r2; src.connect(BPL.mix);
  src.start(BPL.next,skip); BPL.next+=(dur-skip)/r2; BPL.q.push(src); src.onended=()=>{ const i=BPL.q.indexOf(src); if(i>=0) BPL.q.splice(i,1); };
}
function bpReport(){                                      // tell the Pi what is really being heard, so LMS lines up with the truth
  if(!BPL.on) return;
  if(BPL.errs.length){ const a=BPL.errs.slice().sort((x,y)=>x-y); BPL.err=a[a.length>>1]*1000; BPL.errs=[]; }   // median, ms (+ = late)
  fetch('/bp/report',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({mac:bpMac(),err:+BPL.err.toFixed(1),
    lat:Math.round(((BPL.ctx&&(BPL.ctx.outputLatency||BPL.ctx.baseLatency))||0)*1000),rtt:Math.round(BPL.rtt),drops:BPL.drops,gaps:BPL.gaps})}).catch(()=>{});
  document.dispatchEvent(new Event('bp-change')); }
async function bpConnect(){
  const ctrl=new AbortController(); BPL.ctrl=ctrl;
  try{
    const r=await fetch('/bp/stream?mac='+encodeURIComponent(bpMac())+'&name='+encodeURIComponent(bpName()),{signal:ctrl.signal,cache:'no-store'});
    const rd=r.body.getReader(); let buf=new Uint8Array(0);
    for(;;){ const {value,done}=await rd.read(); if(done) break;
      const nb=new Uint8Array(buf.length+value.length); nb.set(buf); nb.set(value,buf.length); buf=nb; let off=0;
      while(buf.length-off>=20){ const dv=new DataView(buf.buffer,buf.byteOffset+off,20), kind=dv.getUint32(0,true), rate=dv.getUint32(4,true), n=dv.getUint32(8,true), t=dv.getFloat64(12,true);
        if(buf.length-off<20+n) break;
        if(kind===1||kind===5) bpPlay(rate,buf.subarray(off+20,off+20+n),t,kind===5?24:16); else if(kind===2) bpFlush(); else if(kind===3&&BPL.gain) BPL.gain.gain.value=t;
        else if(kind===4){ BPL.status=new TextDecoder().decode(buf.subarray(off+20,off+20+n)); document.dispatchEvent(new Event('bp-change')); }
        off+=20+n; }
      if(off) buf=buf.slice(off); }
  }catch(e){}
  if(BPL.on&&BPL.ctrl===ctrl) BPL.retry=setTimeout(bpConnect,2000);   // dropped: reconnect
}
async function bpWake(){ try{ if('wakeLock' in navigator&&!BPL.wake){ BPL.wake=await navigator.wakeLock.request('screen');
  BPL.wake.addEventListener('release',()=>{ BPL.wake=null; }); } }catch(e){} }
document.addEventListener('visibilitychange',()=>{ if(BPL.on&&document.visibilityState==='visible'){ bpWake(); if(BPL.ctx&&BPL.ctx.state!=='running') BPL.ctx.resume().catch(()=>{}); } });
async function bpStart(){
  if(BPL.on||!bpOK()) return;
  const AC=window.AudioContext||window.webkitAudioContext;
  BPL.ctx=new AC({latencyHint:'playback'}); BPL.gain=BPL.ctx.createGain(); BPL.gain.connect(BPL.ctx.destination);
  BPL.mix=BPL.ctx.createGain(); BPL.mix.connect(BPL.gain);                // the music before the volume control...
  try{ const sp=BPL.ctx.createChannelSplitter(2); BPL.mix.connect(sp);     // ...is what this device's meters read
    BPL.anL=BPL.ctx.createAnalyser(); BPL.anR=BPL.ctx.createAnalyser(); BPL.anL.fftSize=BPL.anR.fftSize=2048;
    sp.connect(BPL.anL,0); sp.connect(BPL.anR,1); }catch(e){ BPL.anL=BPL.anR=null; }
  try{ BPL.ctx.resume(); }catch(e){}
  // keep the output running all the time, even between tracks: a device's delay then stays the same,
  // so the Player Audio Delay set in LMS stays right (a near-silent signal, far below hearing)
  try{ const k=BPL.ctx.createConstantSource(); k.offset.value=1e-6; k.connect(BPL.ctx.destination); k.start(); BPL.keep=k; }catch(e){}
  BPL.on=true; BPL.next=0; BPL.q=[]; BPL.fresh=true; BPL.status=''; BPL.drops=0; BPL.gaps=0; BPL.err=0; BPL.errs=[]; bpWake();
  try{ localStorage.setItem('cadence.bp','1'); }catch(e){}
  document.dispatchEvent(new Event('bp-change'));
  await bpClock(); clearInterval(BPL.syncT); BPL.syncT=setInterval(bpClock,30000);
  clearInterval(BPL.repT); BPL.repT=setInterval(bpReport,2000);
  bpConnect(); }
function bpStop(){ const was=BPL.on; BPL.on=false; clearTimeout(BPL.retry); clearInterval(BPL.syncT); clearInterval(BPL.repT); try{ BPL.ctrl&&BPL.ctrl.abort(); }catch(e){}
  bpFlush(); try{ BPL.ctx&&BPL.ctx.close(); }catch(e){} BPL.ctx=null; BPL.gain=null; BPL.mix=null; BPL.anL=BPL.anR=null; BPL.keep=null;
  try{ BPL.wake&&BPL.wake.release(); }catch(e){} BPL.wake=null;
  try{ localStorage.setItem('cadence.bp','0'); }catch(e){}
  if(was&&PLAYER===bpMac()) setRoom(HOME);                // stopped playing here: control the main player again
  document.dispatchEvent(new Event('bp-change')); }
async function bpHere(){                                  // Rooms > Play here: become a room, then control it
  await bpStart(); const el=document.getElementById('rdev'); if(el) el.querySelector('.t').innerHTML='<b>Joining LMS…</b>';
  for(let i=0;i<20;i++){ await new Promise(r=>setTimeout(r,500)); await loadRooms(); if(roomOf(bpMac())){ setRoom(bpMac()); drawRooms(); return; } }
  drawBpRow(); }
function drawBpRow(){ const el=document.getElementById('rdev'); if(!el) return;
  if(!bpOK()){ el.hidden=true; return; } el.hidden=false; el.classList.toggle('on',BPL.on);
  el.innerHTML=BPL.on?`<span class="t"><b>This device plays as “${esc(bpName())}”</b><br>${esc(BPL.status||'Connecting…')}</span><button data-bpgo="0">Stop</button>`
    :`<span class="t"><b>Play music on this device too</b><br>It joins the list as a room of its own, kept in sync by LMS.</span><button data-bpgo="1">Play here</button>`; }
document.addEventListener('bp-change',()=>{ if(roomsEl.classList.contains('open')) drawBpRow(); syncMeterRoom(); });
(function(){ let want=false; try{ want=localStorage.getItem('cadence.bp')==='1'; }catch(e){}     // left on: carry on at the first tap
  if(want&&bpOK()) document.addEventListener('pointerdown',function once(){ document.removeEventListener('pointerdown',once,true); bpStart(); },true); })();
function markNowPlaying(){
  document.querySelectorAll('.track').forEach(row=>{
    const on = curId!=null && String(row.dataset.tid)===String(curId);
    row.classList.toggle('playing', on);
    row.classList.toggle('paused', on && curMode!=='play');
  });
}
function centrePlaying(){
  const top=stack.length?stack[stack.length-1]:null;
  if(!top||!top.classList.contains('avd')||!top.classList.contains('playing')) return;
  if(Date.now()-lastManualScroll<4000) return;
  const p=top.querySelector('.track.playing');
  if(p){ progScroll=true; p.scrollIntoView({block:'center',behavior:'smooth'}); setTimeout(()=>{progScroll=false;},700); }
}
function updateNowCover(){
  const top=stack.length?stack[stack.length-1]:null;
  if(!top||!top.classList.contains('avd')||!top.classList.contains('playing')) return;
  const img=top.querySelector('.d-cover .photo'); if(!img) return;
  if(curCoverid){ const src='/cover?id='+encodeURIComponent(curCoverid)+'&s=720';
    if(img.getAttribute('src')!==src){ img.src=src; img.style.display=''; } }
  else { img.style.display='none'; }
}
function updateChrome(){
  const top=(SECTION==='music'&&stack.length)?stack[stack.length-1]:null;
  const sp=SECTION==='streams'&&typeof curPage==='function'?curPage():null;     // a stream album gets the library album's whole screen too
  document.body.classList.toggle("album-open", !!(top && top.classList && top.classList.contains("avd")) || !!(sp&&sp.album&&sp.layoutSet));   // only once the tracks show it really is one album
}
function updateProgress(){
  const top=stack.length?stack[stack.length-1]:null;
  if(!top||!top.classList.contains('avd')) return;
  const fill=top.querySelector('.cover-progress .fill'); if(!fill) return;
  fill.style.width=(npDuration>0?Math.max(0,Math.min(100,npElapsed/npDuration*100)):0)+'%';
}
function updateTransport(){
  const top=stack.length?stack[stack.length-1]:null;
  if(!top||!top.classList.contains('avd')) return;
  const startRow=top.querySelector('#d-actions'), trans=top.querySelector('#d-transport'), volrow=top.querySelector('#d-volrow'), prog=top.querySelector('.cover-progress');
  if(!startRow||!trans) return;
  const isPlaying=!!(hasTrack && curAlbum && curAlbum.id!=null && top.dataset.albumId===String(curAlbum.id));
  top.classList.toggle('playing', isPlaying);
  startRow.hidden=isPlaying; trans.hidden=!isPlaying; if(volrow) volrow.hidden=!isPlaying;
  const sub=top.querySelector('#dsub'); if(sub) sub.hidden=isPlaying;
  if(prog) prog.style.display=isPlaying?'block':'none';
  if(isPlaying){
    top.querySelector('#t-play').innerHTML=(curMode==='play')?IC.pause:IC.play;
    const rp=top.querySelector('#t-repeat'); rp.innerHTML=(curRepeat===1)?IC.repeatOne:IC.repeat; rp.classList.toggle('on',curRepeat>0);
    top.querySelector('#t-shuffle').classList.toggle('on',curShuffle>0);
    const vf=top.querySelector('#t-vfill'); if(vf) vf.style.width=curVol+'%';
    updateNowCover(); updateProgress();
  }
}


/* ---- browse ---- */
function albumTile(al){
  const cid=al.artwork_track_id;
  const photo=cid?`<img class="photo" loading="lazy" alt="" src="/cover?id=${encodeURIComponent(cid)}&s=360" onerror="this.remove()">`:'';
  const yr=al.year?`<div class="al-meta">${al.year}</div>`:'';
  return `<div class="album"><div class="cover"><div class="art">${cover(al.album||'')}</div>${photo}
      <button class="tile-play" title="Play">${IC.play}</button><button class="tile-play tile-add" title="Add to queue" aria-label="Add to queue">${PLUS}</button></div>
    <div class="al-title">${esc(al.album||'')}</div>${yr}</div>`;
}
function addTrackRow(t,btn){
  if(!t||t.id==null) return;
  pcmd(['playlistcontrol','cmd:add','track_id:'+t.id]).then(()=>{
    ctoast('Added to queue \u00b7 <b>'+esc(t.title||'')+'</b>'); refresh();
    if(btn){ btn.classList.add('done'); btn.innerHTML=TICK; clearTimeout(btn._t); btn._t=setTimeout(()=>{ btn.classList.remove('done'); btn.innerHTML=PLUS; },1500); }
  }).catch(()=>ctoast('Couldn\u2019t add that one')); }
function addAlbumTile(al){   // the + on an album cover: to the end of the queue, without opening the album or stopping the music
  pcmd(['playlistcontrol','cmd:add','album_id:'+al.id])
    .then(()=>{ ctoast('Added to queue \u00b7 <b>'+esc(al.album||'')+'</b>'); refresh(); })
    .catch(()=>ctoast('Couldn\u2019t add that one'));
}
function updateBarVisibility(){
  if(!hasTrack){ npbar.hidden=true; return; }
  const top = (SECTION==='music' && stack.length)? stack[stack.length-1] : null;
  const onNow = !!(top && curAlbum && curAlbum.id!=null && top.dataset.albumId===String(curAlbum.id));
  npbar.hidden = onNow;
}
function pushView(el){
  if(SECTION!=='music') setSection('music');          // e.g. tapping the mini bar while on Streams
  const prev=stack.length?stack[stack.length-1]:wallEl;
  prev._scroll=window.scrollY; prev.style.display='none';
  stack.push(el); app.appendChild(el); window.scrollTo(0,0); updateBarVisibility(); updateChrome();
}
function popView(){
  const el=stack.pop(); if(el) el.remove();
  const prev=stack.length?stack[stack.length-1]:wallEl;
  prev.style.display=''; window.scrollTo(0,prev._scroll||0); updateBarVisibility(); updateChrome();
}

/* ---- Streams: the streaming apps installed in LMS (TVHeadend, Bandcamp, SoundCloud...) ----
   The front page is a tile per app, asked of LMS each time. TVHeadend opens the radio grid (its Radio channels folder,
   skipping the TV folders); every other app is browsed generically, from the menus LMS itself describes:
   rows for text lists, cover tiles for icon lists, albums that open into their tracks, search boxes, paging. */
const HIDDEN_APPS=['sounds'];                                   // apps left out of Streams, matched on the app's command
const topView=()=>stack.length?stack[stack.length-1]:wallEl;
function syncNav(){ document.querySelectorAll('#nav button').forEach(b=>b.setAttribute('aria-pressed',b.dataset.v===SECTION)); }
const loopOf=r=>{ const k=Object.keys(r||{}).find(x=>x.endsWith('_loop')); return k?r[k]:[]; };
const curPage=()=>sStack.length?sStack[sStack.length-1]:null;
const sValid=p=>SECTION==='streams'&&curPage()===p;
function setSection(v){
  if(!wallEl) return;
  if(v===SECTION){ if(v==='streams'&&sStack.length){ sStack.length=0; renderStreams(); window.scrollTo(0,0); } return; }   // tapping Streams again: back to the tiles
  if(v==='streams'){
    const t=topView(); t._scroll=window.scrollY; t.style.display='none';
    if(!streamsEl){ streamsEl=document.createElement('div'); streamsEl.className='streams'; streamsEl.addEventListener('click',streamsClick); app.appendChild(streamsEl); }
    streamsEl.style.display=''; SECTION='streams'; syncNav(); renderStreams(); window.scrollTo(0,streamsEl._scroll||0);
  } else {
    hideKb();
    if(streamsEl){ streamsEl._scroll=window.scrollY; streamsEl.style.display='none'; }
    const t=topView(); t.style.display=''; SECTION='music'; syncNav(); window.scrollTo(0,t._scroll||0);
    status.textContent=arts.length+' album artists';
  }
  updateBarVisibility(); updateChrome();
}
document.querySelectorAll('#nav button').forEach(b=>b.addEventListener('click',()=>setSection(b.dataset.v)));

/* ---- Search: your library, as you type. Artists, albums and songs come from LMS's own searches; a short pause
   after the last key before asking, so fast typing sends one request, not one per letter. ---- */
const SICON='<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><circle cx="11" cy="11" r="6.5"/><path d="M16 16l4.5 4.5"/></svg>';
const SR={open:false,q:'',full:false,t:null,seq:0,cache:new Map(),res:null};
const srEl=document.createElement('div'); srEl.id='srch'; srEl.hidden=true;
srEl.innerHTML=`<div class="sq">${SICON}<input id="srq" placeholder="Search artists, albums and songs" autocomplete="off" spellcheck="false" enterkeyhint="search"><button class="srkb" aria-label="Show the keyboard"></button><button class="srx" aria-label="Close search">✕</button></div><div id="srr"></div>`;
document.body.appendChild(srEl);
const srq=srEl.querySelector('#srq'), srr=srEl.querySelector('#srr'), sbtn=document.getElementById('sbtn');
sbtn.innerHTML=SICON;
const srT=v=>{ v=Math.round(v); return Math.floor(v/60)+':'+String(v%60).padStart(2,'0'); };
const reEsc=t=>t.replace(/[.*+?^${}()|[\]\\]/g,'\\$&');
const hil=(txt,q)=>{ const e=esc(txt||''); if(!q) return e; const i=e.toLowerCase().indexOf(esc(q).toLowerCase()); return i<0?e:e.slice(0,i)+'<span class="mark">'+e.slice(i,i+esc(q).length)+'</span>'+e.slice(i+esc(q).length); };
const sart=(img,name)=>`<span class="sart"><span class="art">${cover(name||'')}</span>${img?`<img loading="lazy" alt="" src="${img}" onerror="this.remove()">`:''}</span>`;
async function srOpen(){
  if(SR.open){ srq.focus(); return; }
  SR.open=true; const bar=document.querySelector('.bar'); document.documentElement.style.setProperty('--st',Math.round(bar.getBoundingClientRect().bottom)+'px');
  if(!srkb.innerHTML) srkb.innerHTML=KBICON;
  srq.value=''; SR.full=false; srEl.scrollTop=0;                      // a fresh search each time
  srEl.hidden=false; sbtn.classList.add('on'); document.body.classList.add('sr-open');
  const own=await isLocal();
  if(own){                                                 // the player's screen: Cadence's own keyboard
    srq.readOnly=true; srq.setAttribute('inputmode','none');
    showKb('See all',k=>{ if(k==='back') srq.value=srq.value.slice(0,-1); else if(k==='go'){ srAll(); return; } else srq.value+=k; srType(); });
  } else srq.focus();
  srShow();
}
function srClose(){ if(!SR.open) return; SR.open=false; srEl.hidden=true; sbtn.classList.remove('on'); document.body.classList.remove('sr-open'); hideKb(); srq.blur(); }
function srType(){ SR.full=false; clearTimeout(SR.t); SR.t=setTimeout(srShow,280); }
function srAll(){ if(srq.value.trim().length<2) return; SR.full=true; srShow(); srEl.scrollTop=0; }
async function srFetch(q,full){
  const key=(full?'F:':'P:')+q.toLowerCase(); if(SR.cache.has(key)) return SR.cache.get(key);
  const [a,b,c]=await Promise.all([lms(['artists',0,full?100:3,'search:'+q]), lms(['albums',0,full?100:3,'search:'+q,'tags:aajlqswyKRSSW24']),
                                  lms(['titles',0,full?100:5,'search:'+q,'tags:acdel'])]);
  const r={artists:a.artists_loop||[],nA:+a.count||0,albums:b.albums_loop||[],nB:+b.count||0,songs:c.titles_loop||[],nT:+c.count||0};
  SR.cache.set(key,r); if(SR.cache.size>40) SR.cache.delete(SR.cache.keys().next().value); return r;
}
async function srShow(){
  const q=srq.value.trim(), seq=++SR.seq;
  if(q.length<2){ srr.innerHTML=`<div class="srmsg">${q?'Keep typing…':'Type an artist, album or song.'}</div>`; return; }
  let r; try{ r=await srFetch(q,SR.full); }catch(e){ if(seq===SR.seq) srr.innerHTML=`<div class="srmsg">Couldn’t search LMS (${esc(e.message)}).</div>`; return; }
  if(seq!==SR.seq) return;                                  // a newer search has started: drop this one
  SR.res=r;
  if(!r.nA&&!r.nB&&!r.nT){ srr.innerHTML=`<div class="srmsg">Nothing found for “${esc(q)}”.</div>`; return; }
  const kb=document.body.classList.contains('skb')&&!document.body.classList.contains('kbdown');
  const A=(x,i,cls)=>`<button class="${cls}" data-ar="${i}">${sart('/img?artist='+encodeURIComponent(x.id),x.artist)}<div style="min-width:0"><div class="n">${hil(x.artist,q)}</div></div></button>`;
  const B=(x,i,cls)=>`<button class="${cls}" data-al="${i}">${sart(x.artwork_track_id?'/cover?id='+encodeURIComponent(x.artwork_track_id)+'&s='+(cls==='fb'?360:120):'',x.album)}<div style="min-width:0"><div class="n">${hil(x.album,q)}</div><div class="s">${esc([x.artist,x.year&&x.year!=='0'?x.year:''].filter(Boolean).join(' · '))}</div></div></button>`;
  const T=(x,i)=>`<div class="ps" data-tr="${i}">${sart(artOf(x,120),x.album)}<div class="n">${hil(x.title,q)}<small>${esc([x.artist,x.album].filter(Boolean).join(' · '))}</small></div><div class="d">${x.duration?srT(+x.duration):''}</div><button class="add" data-add="${i}" aria-label="Add to the queue">+</button></div>`;
  if(SR.full){
    srr.innerHTML=`<div class="fr">${r.nA?`<h3>Artists <span>${r.nA}</span></h3><div class="fgrid">${r.artists.map((x,i)=>A(x,i,'fa')).join('')}</div>`:''}
      ${r.nB?`<h3>Albums <span>${r.nB}</span></h3><div class="fgrid">${r.albums.map((x,i)=>B(x,i,'fb')).join('')}</div>`:''}
      ${r.nT?`<h3>Songs <span>${r.nT}</span></h3><div class="fsongs">${r.songs.map(T).join('')}</div>`:''}</div>`;
    return;
  }
  const nA=kb?2:3, nB=kb?2:3, nT=kb?2:5;
  srr.innerHTML=`<div class="pv">${r.nA?`<h4>Artists <b>${r.nA}</b></h4><div class="prow">${r.artists.slice(0,nA).map((x,i)=>A(x,i,'pa')).join('')}</div>`:''}
    ${r.nB?`<h4>Albums <b>${r.nB}</b></h4><div class="prow">${r.albums.slice(0,nB).map((x,i)=>B(x,i,'pb')).join('')}</div>`:''}
    ${r.nT?`<h4>Songs <b>${r.nT}</b></h4>${r.songs.slice(0,nT).map(T).join('')}`:''}
    <button class="sall">See all results <span>${r.nA+r.nB+r.nT}</span></button></div>`;
}
function srGoMusic(){ srClose(); if(SECTION!=='music') setSection('music'); }
srr.addEventListener('click',e=>{
  const r=SR.res; if(!r) return;
  const add=e.target.closest('[data-add]');
  if(add){ e.stopPropagation(); const x=r.songs[+add.dataset.add]; if(!x) return;
    pcmd(['playlistcontrol','cmd:add','track_id:'+x.id]).then(refresh).catch(()=>{});
    add.classList.add('done'); add.textContent='✓'; setTimeout(()=>{ add.classList.remove('done'); add.textContent='+'; },1500); return; }
  const ar=e.target.closest('[data-ar]'); if(ar){ const x=r.artists[+ar.dataset.ar]; srGoMusic(); openArtist(x.id,x.artist); return; }
  const al=e.target.closest('[data-al]'); if(al){ const x=r.albums[+al.dataset.al]; srGoMusic(); openAlbum(x,'Back'); return; }
  const tr=e.target.closest('[data-tr]'); if(tr){ const x=r.songs[+tr.dataset.tr];
    pcmd(['playlistcontrol','cmd:load','track_id:'+x.id]).then(refresh).catch(()=>{}); srClose(); return; }
  if(e.target.closest('.sall')) srAll();
});
srr.addEventListener('mousedown',e=>{ if(e.target.closest('button,.ps')) e.preventDefault(); });   // tapping a result keeps the typing in the box
srq.addEventListener('input',srType);
srq.addEventListener('click',()=>kbDown(false));                        // tap the box: keys back up
['wheel','touchmove'].forEach(ev=>srEl.addEventListener(ev,()=>kbDown(true),{passive:true}));   // reading the results: keys out of the way
window.srKbChanged=()=>{ if(SR.open) srShow(); };
srq.addEventListener('keydown',e=>{ if(e.key==='Enter'){ e.preventDefault(); srAll(); } else if(e.key==='Escape') srClose(); });
srEl.querySelector('.srx').addEventListener('click',srClose);
const srkb=srEl.querySelector('.srkb'); srkb.addEventListener('click',()=>kbDown(false));
sbtn.addEventListener('click',()=>SR.open?srClose():srOpen());
const iconSrc=(u,sz)=>{ if(!u) return ''; u=String(u); const q=(/^https?:\/\//i.test(u)||u.charAt(0)==='/')?u:'/'+u; return '/art?u='+encodeURIComponent(q)+'&s='+(sz||360); };
const sHead=(title,count,back)=>`<div class="head az-on">${back?`<button class="back sback">${IC.back}<span class="lbl">${esc(back)}</span></button>`:''}<h1>${esc(title)}</h1>${count!=null?`<span class="count">${count}</span>`:''}</div>`;
const sMsg=(h,t,retry)=>`<div class="msg"><h2>${h}</h2>${t}${retry?`<div><button class="sretry">Try again</button></div>`:''}</div>`;
function toneLogo(img){                                       // a dark logo on a dark tile vanishes: give it a light tile
  try{ const c=document.createElement('canvas'); c.width=c.height=32; const g=c.getContext('2d'); g.drawImage(img,0,0,32,32);
    const d=g.getImageData(0,0,32,32).data; let n=0,sum=0;
    for(let i=0;i<d.length;i+=4){ if(d[i+3]>60){ n++; sum+=0.2126*d[i]+0.7152*d[i+1]+0.0722*d[i+2]; } }
    if(n>20&&sum/n<90) img.style.background='#e9e6df'; }catch(e){} }
let localCache=null;
async function isLocal(){ if(localCache!==null) return localCache;
  try{ localCache=!!(await (await fetch('/sys/info',{cache:'no-store'})).json()).local; }catch(e){ localCache=false; } return localCache; }

/* ---- navigation inside Streams ---- */
function navPush(p){ const cur=curPage(); if(cur) cur._scroll=window.scrollY; else sRootScroll=window.scrollY; sStack.push(p); renderStreams(); window.scrollTo(0,0); }
function navBack(){ sStack.pop(); const cur=curPage(); renderStreams(); window.scrollTo(0,cur?(cur._scroll||0):sRootScroll); }
function renderStreams(){
  if(!streamsEl) return; hideKb();
  const p=curPage(); updateChrome();
  if(!p) return renderServices();
  if(p.t==='radio') return renderRadioPage();
  if(p.t==='radios') return renderRadios(p);
  if(p.t==='saved') return renderSaved(p);
  if(p.t==='search') return renderSearch(p);
  return renderMenu(p);
}
function streamsClick(e){
  if(e.target.closest('.sback')) return navBack();
  if(e.target.closest('.sretry')) return renderStreams();
  const hb=e.target.closest('.svheart'); if(hb){ e.stopPropagation(); return heartTap(hb); }
  const sv=e.target.closest('[data-saved]'); if(sv) return navPush({t:'saved',kind:sv.dataset.saved,title:sv.dataset.saved==='stations'?'Saved Stations':'Saved Podcasts',back:(curPage()||{}).title||'Radio'});
  const svc=e.target.closest('[data-svc]'); if(svc) return openApp(streamApps.items[+svc.dataset.svc]);
  const rad=e.target.closest('[data-rad]'); if(rad){ const r=(streamApps.radios||[])[+rad.dataset.rad], pg=curPage();
    if(!r) return;
    if(r.cmd==='search'||/search/i.test(r.type))                // TuneIn's search: a box first, then the results
      return navPush({t:'search',title:r.name,back:pg?pg.title:'Radio',item:{actions:{go:{cmd:[r.cmd,'items'],params:{menu:r.cmd}}}},base:null,q:''});
    navPush(mkPage(r.name,pg?pg.title:'Radio',[r.cmd,'items'],['menu:'+r.cmd])); return; }
  const p=curPage(); if(!p) return;
  if(e.target.closest('#splayall,#splay')){ if(p.album&&p.album.play) return sendPlay(p.album.play,'');  return; }
  if(e.target.closest('#squeue')) return queueAlbumStream(p);
  if(e.target.closest('#sshuffle')){ if(p.album&&p.album.play) return sendPlay(p.album.play,'').then(()=>pcmd(['playlist','shuffle','1'])).then(refresh).catch(()=>{}); return; }
  const el=e.target.closest('[data-ix]'); if(!el) return;
  const it=p.items[+el.dataset.ix]; if(!it) return;
  if(p.t==='saved') return openSaved(p,it._saved,el);
  if(e.target.closest('.tile-add,.row-add')) return queueItem(p,it,el);
  if(e.target.closest('.tile-play')) return playItem(p,it,el);      // the play button on a cover (same one the library uses)
  openItem(p,it,el);
}

/* ---- Saved TuneIn stations & shows: Cadence's own list for each room (kept on the player, not in LMS) ---- */
function ctoast(html){ let el=document.getElementById('ctoast'); if(!el){ el=document.createElement('div'); el.id='ctoast'; document.body.appendChild(el); }
  el.innerHTML=html; el.classList.add('show'); clearTimeout(el._t); el._t=setTimeout(()=>el.classList.remove('show'),1800); }
const SVHEART='<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linejoin="round"><path d="M12 20.5s-7.5-4.6-9.2-9.4C1.7 7.8 3.9 4.5 7.3 4.5c2 0 3.5 1.1 4.7 2.7 1.2-1.6 2.7-2.7 4.7-2.7 3.4 0 5.6 3.3 4.5 6.6-1.7 4.8-9.2 9.4-9.2 9.4z"/></svg>';
let SAVED={room:null,stations:[],shows:[]};
function tiKey(url){ const m=String(url||'').match(/[?&]id=([sp]\d+)/i); return m?m[1].toLowerCase():''; }   // TuneIn: s… a station, p… a show
function itKey(it){                                             // a TuneIn item's id: from its link, or else from its picture (shows carry no link)
  const pp=(it&&it.presetParams)||{}; let k=tiKey(pp.favorites_url); if(k) return k;
  let ic=String((it&&it.icon)||pp.icon||''); try{ ic=decodeURIComponent(ic); }catch(e){}
  const m=ic.match(/tunein\.com\/([sp]\d+)\//i); return m?m[1].toLowerCase():'';
}
const tiKind=k=>k[0]==='s'?'stations':'shows';
function isTuneInPage(p){ return !!(p&&p.cmd&&(streamApps.radios||[]).some(r=>String(r.cmd)===String(p.cmd[0]))); }
function savedHas(k){ return !!k&&SAVED[tiKind(k)].some(x=>x.key===k); }
async function savedLoad(force){
  if(!force&&SAVED.room===PLAYER) return SAVED;
  try{ const r=await fetch('/saved?room='+encodeURIComponent(PLAYER),{cache:'no-store'}).then(r=>r.json());
    SAVED={room:PLAYER,stations:r.stations||[],shows:r.shows||[]}; }catch(e){ SAVED={room:PLAYER,stations:[],shows:[]}; }
  return SAVED;
}
async function savedChange(op,item){
  const r=await fetch('/saved',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({room:PLAYER,op,item})});
  if(!r.ok) throw new Error('save failed'); const j=await r.json(); SAVED={room:PLAYER,stations:j.stations||[],shows:j.shows||[]};
}
function heartHtml(k){ if(!k) return ''; const on=savedHas(k);
  return `<button class="svheart${on?' on':''}" data-svk="${k}" aria-label="${on?'Remove from':'Save to'} ${tiKind(k)==='stations'?'Saved Stations':'Saved Podcasts'}" aria-pressed="${on}">${SVHEART}</button>`; }
async function heartTap(btn){
  const k=btn.dataset.svk, p=curPage(); if(!k||!p) return;
  const kindName=tiKind(k)==='stations'?'Saved Stations':'Saved Podcasts';
  try{
    if(savedHas(k)){ await savedChange('del',{key:k}); ctoast(`Removed from <b>${kindName}</b>`); }
    else{ const it=p.items[+btn.closest('[data-ix]').dataset.ix]||{}, pp=it.presetParams||{}, L=linesOf(it);
      await savedChange('add',{key:k,url:pp.favorites_url||('http://opml.radiotime.com/Tune.ashx?id='+k),title:pp.favorites_title||L[0]||'',sub:L.slice(1).join(' · '),icon:it.icon||pp.icon||'',type:pp.favorites_type||''});
      ctoast(`Saved to <b>${kindName}</b> &middot; ${esc(pp.favorites_title||L[0]||'')}`); }
  }catch(e){ ctoast('Couldn’t save that one'); return; }
  if(p.t==='saved') return renderStreams();                    // removed from a Saved page: the tile goes
  document.querySelectorAll('.svheart[data-svk="'+k+'"]').forEach(b=>{ const on=savedHas(k); b.classList.toggle('on',on); b.setAttribute('aria-pressed',String(on)); });
}
function renderSaved(p){
  const list=SAVED[p.kind]||[];
  p.items=list.map(x=>({text:[x.title,x.sub].filter(Boolean).join('\n'),icon:x.icon,presetParams:{favorites_url:x.url,favorites_title:x.title,favorites_type:x.type},_saved:x}));
  if(!list.length){ navBack(); return; }
  streamsEl.innerHTML=sHead(p.title,list.length,p.back)+`<div class="albums" id="sbody">${p.items.map((it,i)=>{ const x=it._saved, icon=iconSrc(x.icon||'');
    return `<div class="album pl" role="button" tabindex="0" data-ix="${i}" data-name="${esc(x.title)}" data-url="${esc(x.url)}" data-key="v${i}"><div class="cover"><div class="art">${cover(x.title)}</div>${icon?`<img class="photo" loading="lazy" alt="" src="${icon}" onerror="this.remove()">`:''}<span class="eqi"><i></i><i></i><i></i></span>${heartHtml(x.key)}</div>
      <div class="al-title">${esc(x.title)}</div>${x.sub?`<div class="al-meta">${esc(x.sub)}</div>`:''}</div>`; }).join('')}</div>`;
  markStations(); status.textContent=list.length+(p.kind==='stations'?' saved stations':' saved podcasts');
}
async function openSaved(p,x,el){
  if(p.kind==='stations'){ streamSel={key:el?el.dataset.key:'',until:Date.now()+6000}; markStations();
    try{ await pcmd(['playlist','play',x.url,x.title]); }catch(e){} return refresh(); }
  // a show: find it again through TuneIn's search (its list ids change each visit), then open it as usual
  const sr=(streamApps.radios||[]).find(r=>r.cmd==='search'||/search/i.test(r.type)), sc=sr?sr.cmd:'search';
  ctoast('Opening <b>'+esc(x.title)+'</b>…');
  try{ const r=await lms([sc,'items',0,50,'menu:'+sc,'search:'+x.title],PLAYER), loop=r.item_loop||[];
    const hit=loop.find(it=>itKey(it)===x.key);
    if(hit){ const req=browseReq(hit,r.base,{cmd:[sc]}); if(req) return navPush(mkPage(x.title,p.title,req.cmd,kvOf(req.params))); }
  }catch(e){}
  navPush(mkPage(x.title,p.title,[sc,'items'],['menu:'+sc,'search:'+x.title]));   // not found by name: show the search results instead
}

/* ---- the front page: one tile per streaming app ---- */
async function loadApps(){
  const [apps,rads]=await Promise.all([lms(['apps',0,100],PLAYER).then(loopOf),
                                       lms(['radios',0,100],PLAYER).then(loopOf).catch(()=>[])]);   // LMS keeps TuneIn & co. in a list of its own
  const items=apps.filter(a=>a.cmd&&!HIDDEN_APPS.includes(String(a.cmd).toLowerCase())).map(a=>({
    cmd:a.cmd, name:/^tvh$/i.test(a.cmd)?'TVHeadend':(a.name||a.cmd), icon:a.icon||'', tvh:/^tvh$/i.test(a.cmd)}));
  const radios=rads.filter(r=>r.cmd).map(r=>({cmd:r.cmd, name:r.name||r.cmd, icon:r.icon||'', type:String(r.type||'')}));
  if(radios.length){ const tunein=radios.some(r=>/tunein/i.test(r.name)||['local','podcast','location'].includes(String(r.cmd)));
    items.splice(items.findIndex(a=>a.tvh)+1,0,{name:tunein?'TuneIn Radio':'Radio', icon:tunein?TUNEIN_LOGOS[0]:'', alts:tunein?TUNEIN_LOGOS.slice(1):[], radios:true}); }   // one tile, next to TVHeadend
  streamApps={items,radios,at:Date.now()};
}
function drawServices(){
  const apps=streamApps.items;
  if(!apps.length){ streamsEl.innerHTML=sHead('Streams',null,'')+sMsg('No streaming services found','Install an app such as TVHeadend, Bandcamp or SoundCloud in LMS and it appears here.',true); return; }
  streamsEl.innerHTML=sHead('Streams',apps.length,'')+`<div class="wall svcwall">${apps.map((a,i)=>`<div class="artist" role="button" tabindex="0" data-svc="${i}">
    <div class="tile">${a.radios?`<div class="art rart">${RICON._radio}</div>`:`<div class="art">${cover(a.name)}</div>`}${a.icon?`<img class="photo" alt="" src="${iconSrc(a.icon)}" data-alts="${esc((a.alts||[]).map(x=>iconSrc(x)).join(' '))}" onload="toneLogo(this)" onerror="nextAlt(this)">`:''}
    <div class="scrim"><div class="a-name">${esc(a.name)}</div></div></div></div>`).join('')}</div>`;
  status.textContent=apps.length+' streaming services';
}
const TUNEIN_LOGOS=['plugins/TuneIn/html/images/icon.png','plugins/TuneIn/html/images/tunein.png','plugins/TuneIn/html/images/radiotime.png'];
function nextAlt(img){ const a=(img.dataset.alts||'').split(' ').filter(Boolean); if(!a.length) return img.remove(); img.dataset.alts=a.slice(1).join(' '); img.src=a[0]; }
/* ---- TuneIn (LMS's Radio list): its sections as tiles, each opening like any other app ---- */
const RICON={_fav:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M12 20s-7.5-4.6-7.5-10.2A4.3 4.3 0 0 1 12 7.4a4.3 4.3 0 0 1 7.5 2.4C19.5 15.4 12 20 12 20z"/></svg>',presets:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3.5l2.6 5.4 5.9.8-4.3 4.1 1 5.8L12 16.9l-5.2 2.7 1-5.8-4.3-4.1 5.9-.8z"/></svg>',local:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M12 21s-6.5-6-6.5-11a6.5 6.5 0 0 1 13 0c0 5-6.5 11-6.5 11z"/><circle cx="12" cy="10" r="2.4"/></svg>',music:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M9 18V6l10-2v12"/><circle cx="6.5" cy="18" r="2.5"/><circle cx="16.5" cy="16" r="2.5"/></svg>',sports:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M7 4h10v4a5 5 0 0 1-10 0z"/><path d="M7 6H4.5a2.5 2.5 0 0 0 2.5 4M17 6h2.5a2.5 2.5 0 0 1-2.5 4M12 13v4M8.5 20h7"/></svg>',news:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><rect x="3.5" y="5" width="17" height="14" rx="2"/><path d="M7 9h6M7 12h10M7 15h10"/></svg>',talk:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M4 6.5A2.5 2.5 0 0 1 6.5 4h11A2.5 2.5 0 0 1 20 6.5v7a2.5 2.5 0 0 1-2.5 2.5H10l-4.5 4v-4H6.5A2.5 2.5 0 0 1 4 13.5z"/></svg>',location:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="8.5"/><path d="M3.5 12h17M12 3.5c2.5 2.6 3.5 5.4 3.5 8.5s-1 5.9-3.5 8.5c-2.5-2.6-3.5-5.4-3.5-8.5s1-5.9 3.5-8.5z"/></svg>',language:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><path d="M4 6h9M8.5 4v2M6 6c.8 3.5 3 6 6 7.5M11 6c-.8 3.5-3 6-6.5 7.5"/><path d="M13 20l3.5-8 3.5 8M14.2 17h4.6"/></svg>',podcast:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="3" width="6" height="11" rx="3"/><path d="M5.5 11a6.5 6.5 0 0 0 13 0M12 17.5V21"/></svg>',search:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><circle cx="11" cy="11" r="6.5"/><path d="M16 16l4.5 4.5"/></svg>',_radio:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="8.5" width="18" height="11.5" rx="2.5"/><path d="M7 8.5L17 4"/><circle cx="15.5" cy="14.2" r="2.8"/><path d="M6.5 12.5h4M6.5 15.5h4"/></svg>'};
function renderRadios(p){
  const rs=streamApps.radios||[];
  if(SAVED.room!==PLAYER){ savedLoad().then(()=>{ if(curPage()===p) renderRadios(p); }); }
  if(!rs.length){ streamsEl.innerHTML=sHead(p.title,null,p.back)+sMsg('No radio sections','Turn on TuneIn Radio in LMS (Settings › Plugins) and it appears here.',true); return; }
  const svt=['stations','shows'].filter(k=>SAVED.room===PLAYER&&SAVED[k].length).map(k=>`<div class="artist" role="button" tabindex="0" data-saved="${k}">
    <div class="tile"><div class="art rart">${RICON._fav}</div><div class="scrim"><div class="a-name">${k==='stations'?'Saved Stations':'Saved Podcasts'}</div></div>
    <span class="svcount" aria-label="${SAVED[k].length} saved">${SAVED[k].length}</span></div></div>`).join('');
  streamsEl.innerHTML=sHead(p.title,rs.length,p.back)+`<div class="wall svcwall radwall">${svt}${rs.map((r,i)=>`<div class="artist" role="button" tabindex="0" data-rad="${i}">
    <div class="tile"><div class="art rart">${RICON[String(r.cmd).toLowerCase()]||RICON._radio}</div>
    <div class="scrim"><div class="a-name">${esc(r.name)}</div></div></div></div>`).join('')}</div>`;
  status.textContent=rs.length+' radio sections';
}
async function renderServices(){
  if(streamApps.items.length) drawServices(); else streamsEl.innerHTML='<div class="msg">Loading streaming services\u2026</div>';
  if(Date.now()-streamApps.at<60000&&streamApps.items.length) return;              // fresh enough
  try{ await loadApps(); if(SECTION!=='streams'||curPage()) return; drawServices(); }
  catch(e){ if(SECTION!=='streams'||curPage()) return; if(!streamApps.items.length) streamsEl.innerHTML=sHead('Streams',null,'')+sMsg('Can\u2019t reach LMS','Cadence couldn\u2019t get the list of streaming apps ('+esc(e.message)+').',true); }
}
function openApp(a){ if(!a) return;
  if(a.tvh) return navPush({t:'radio',title:'Radio',back:'Streams'});
  if(a.radios) return navPush({t:'radios',title:a.name,back:'Streams'});
  navPush(mkPage(a.name,'Streams',[a.cmd,'items'],['menu:'+a.cmd]));
}

/* ---- generic menus (Bandcamp, SoundCloud, anything LMS describes the same way) ---- */
const mkPage=(title,back,cmd,kv,extra)=>Object.assign({t:'menu',title,back,cmd,kv,items:[],total:null,base:null,style:'text_list',loading:false,done:false,loaded:false,err:null},extra||{});
const kvOf=params=>Object.keys(params).map(k=>k+':'+params[k]);
function actionReq(it,base,name){                              // an item's action, merged with its own parameters
  const a=(it.actions&&it.actions[name])||(base&&base.actions&&base.actions[name]); if(!a||!a.cmd) return null;
  const params=Object.assign({},a.params||{});
  if(a.itemsParams&&it[a.itemsParams]) Object.assign(params,it[a.itemsParams]);
  delete params.isContextMenu; delete params.xmlBrowseInterimCM;     // we want the contents / to play, not the item's context menu
  return {cmd:a.cmd.slice(),params};
}
function browseReq(it,base,p){                                  // opening a container is always the app's items command
  let r=actionReq(it,base,'go');
  if(!r||String(r.cmd[1])!=='items'){                           // this list's default "go" is "play" (SoundCloud's): browsing is items + the item's id
    const ip=it.params||{}; if(ip.item_id==null) return r;
    r={cmd:[p.cmd[0],'items'],params:{menu:p.cmd[0],item_id:ip.item_id}};
  }
  return r;
}
function kindOf(it){
  if(it.type==='search'||it.input) return 'search';
  const pp=it.presetParams||{}, ty=String(it.type||'');
  if(it.goAction==='play'||it.style==='itemplay'||ty==='audio'||/^(aac|mp3|flac|ogg|wma|alac|wav|aiff?)\b/i.test(ty)||/\)\s*$/.test(ty)   // "AAC (SoundCloud)", "MP3 (...)"
     ||(it.params&&it.params.touchToPlay!=null)                                                          // LMS: tapping this item plays it
     ||(pp.favorites_url&&ty!=='link'&&ty!=='playlist'&&ty!=='text')) return 'track';
  if(it.type==='playlist') return 'album';
  if(it.type==='text'||it.style==='itemNoAction') return 'text';
  return 'folder';
}
const linesOf=it=>String(it.text||'').split('\n').map(x=>x.trim()).filter(Boolean);
async function renderMenu(p){
  if(isTuneInPage(p)&&SAVED.room!==PLAYER) await savedLoad();
  if(!p.loaded&&!p.loading){ streamsEl.innerHTML=sHead(p.title,null,p.back)+'<div class="msg">Loading\u2026</div>'; fetchMenu(p,0); return; }
  if(!p.loaded){ streamsEl.innerHTML=sHead(p.title,null,p.back)+'<div class="msg">Loading\u2026</div>'; return; }
  drawMenu(p);
}
async function fetchMenu(p,start){
  if(p.loading||p.done) return; p.loading=true;
  try{
    const r=await lms([...p.cmd,start,50,...p.kv],PLAYER);
    if(!r||(!r.item_loop&&r.count==null)) throw new Error('empty reply');
    const loop=r.item_loop||[];
    p.base=r.base||p.base; p.style=(r.window&&r.window.windowStyle)||p.style;
    p.total=(r.count!=null)?+r.count:null; const from=p.items.length;
    loop.forEach(it=>p.items.push(it)); p.loaded=true;
    if(!loop.length||(p.total!=null&&p.items.length>=p.total)||(p.total==null&&loop.length<50)) p.done=true;
    p.loading=false;
    if(sValid(p)){ if(from===0) drawMenu(p); else { fillItems(p,from); watchMore(p); } }
  }catch(e){ p.err=e.message; p.loaded=true; p.done=true; p.loading=false; if(sValid(p)) drawMenu(p); }
}
function albumHead(p){
  const a=p.album, img=a.icon?`<img alt="" src="${iconSrc(a.icon,720)}" onerror="this.remove()">`:'';
  return `<div class="salb"><div class="scv"><div class="art">${cover(a.title)}</div>${img}</div><div class="sinfo"><h2>${esc(a.title)}</h2>${a.sub?`<div class="sby">${esc(a.sub)}</div>`:''}
    ${a.play?`<button class="btn primary sbtn2" id="splayall">${IC.play}<span>Play all</span></button>`:''}</div></div>`;
}
function independentTracks(p){                                   // a playlist whose tracks each carry their own artwork is a collection of songs
  const tr=p.items.filter(it=>kindOf(it)==='track'); if(tr.length<3) return false;
  const icons=tr.map(it=>it.icon||(it.presetParams&&it.presetParams.icon)||'').filter(Boolean), parent=p.album&&p.album.icon;
  const distinct=new Set(icons.filter(x=>x!==parent));
  return icons.length>=tr.length*0.5&&distinct.size>=tr.length*0.6;
}
function decideLayout(p){                                       // pictures decide, not the label LMS puts on the list
  if(p.layoutSet||!p.items.length) return;
  if(p.album&&independentTracks(p)) p.album=null;                // not one release: show the tracks as a grid
  const n=p.items.length, pics=p.items.filter(it=>it.icon||(it.presetParams&&it.presetParams.icon)).length, share=pics/n;
  const music=p.items.filter(it=>{ const k=kindOf(it); return k==='album'||k==='track'; }).length;
  // pictures make a grid; so does a list that is mostly tracks or albums (a generated cover stands in where there's no artwork)
  p.grid=!p.album&&(share>=0.6||music>=n*0.6||(/^(icon_list|home_menu)$/.test(p.style)&&share>0));
  p.tiles=music>=n/2?'album':'wall';                                  // albums & tracks: the library's album tile; people: the artist wall's
  p.layoutSet=true;
}
function drawMenu(p){
  decideLayout(p);
  const grid=!!p.grid;
  const head=p.album?'':sHead(p.title,p.total,p.back);
  if(p.err||!p.items.length){
    const msg=p.err?sMsg('Cadence couldn\u2019t open this one','It may need something only Material Skin offers (a sign-in, say). Try it there.'):sMsg('Nothing here yet','This list is empty. If it should hold something of yours, check the account is signed in inside the plugin.');
    streamsEl.innerHTML=(head||sHead(p.album?p.album.title:p.title,p.total,p.back))+msg; return;
  }
  if(p.album){ const a=p.album, img=a.icon?`<img alt="" src="${iconSrc(a.icon,720)}" onerror="this.remove()">`:'';
    streamsEl.innerHTML=`<div class="sav"><div class="topstrip"><button class="back sback">${IC.back}<span class="lbl">${esc(p.back||'Back')}</span></button><div class="d-sub">${esc(a.sub||'')}</div></div>
      <div class="detail sdet"><div class="d-cover"><div class="cover"><div class="art">${cover(a.title)}</div>${img}</div>
        <div class="d-title">${esc(a.title)}</div>
        <div class="d-actions"><button class="btn primary" id="splay">${IC.play}Play</button><button class="btn" id="squeue">${IC.queue}Queue</button><button class="btn" id="sshuffle">${IC.shuffle}Shuffle</button></div></div>
        <div class="d-tracks"><div class="tracks" id="sbody"></div><div class="srows sextra" id="sextra"></div><div class="more" id="smore"></div></div></div></div>`;
  } else streamsEl.innerHTML=head+`<div class="${grid?(p.tiles==='album'?'albums':'wall'):'srows'}" id="sbody"></div><div class="more" id="smore"></div>`;
  fillItems(p,0); watchMore(p); updateChrome();
  if(p.total!=null) status.textContent=p.items.length+' of '+p.total;
}
function itemHtml(p,it,ix,grid,num){
  const k=kindOf(it), L=linesOf(it); let title=L[0]||'', sub=L.slice(1).join(' \u00b7 ');
  let dur=''; const m=title.match(/\s*\((\d+:\d{2})\)\s*$/); if(m){ dur=m[1]; title=title.slice(0,title.length-m[0].length); }
  const pp=it.presetParams||{}, url=pp.favorites_url||'', icon=iconSrc(it.icon||pp.icon||'');
  const attrs=`data-ix="${ix}" data-name="${esc(title)}" data-url="${esc(url)}" data-key="s${ix}"`;
  if(p.album&&!grid&&num){                                      // the library's track row: number, title (and artist), length, +
    title=title.replace(/^\d{1,3}\.\s+/,'');
    const ar=sub&&sub!==p.album.sub?`<div class="t-artist">${esc(sub)}</div>`:'';
    return `<div class="track strk pl" role="button" ${attrs}><div class="t-num"><span class="num">${num}</span><span class="teq"><i></i><i></i><i></i></span></div>
      <div class="t-title">${esc(title)}${ar}</div><div class="t-dur">${esc(dur)}</div>${k==='track'&&canQueue(p,it,k,dur)?`<button class="row-add" title="Add to queue" aria-label="Add to queue">${PLUS}</button>`:'<span></span>'}</div>`;
  }
  const hrt=isTuneInPage(p)?heartHtml(itKey(it)):'';
  const photo=icon?`<img class="photo" loading="lazy" alt="" src="${icon}" onerror="this.remove()">`:'';
  if(grid&&p.tiles==='album'){                                  // the library's own album tile: cover, play button bottom-right, title and small text below
    const meta=[sub,dur].filter(Boolean).join(' \u00b7 ');
    return `<div class="album pl" role="button" tabindex="0" ${attrs}><div class="cover"><div class="art">${cover(title)}</div>${photo}<span class="eqi"><i></i><i></i><i></i></span>
      ${k==='album'||k==='track'?`<button class="tile-play" title="Play">${IC.play}</button>`:''}${canQueue(p,it,k,dur)?`<button class="tile-play tile-add" title="Add to queue" aria-label="Add to queue">${PLUS}</button>`:''}${hrt}</div>
      <div class="al-title">${esc(title)}</div>${meta?`<div class="al-meta">${esc(meta)}</div>`:''}</div>`;
  }
  if(grid){                                                     // people, folders: the artist wall's tile, name over the picture
    return `<div class="artist pl" role="button" tabindex="0" ${attrs}><div class="tile"><div class="art">${cover(title)}</div>${photo}<span class="eqi"><i></i><i></i><i></i></span>${hrt}
      <div class="scrim"><div class="a-name">${esc(title)}</div>${sub?`<div class="a-sub">${esc(sub)}</div>`:''}</div></div></div>`;
  }
  const chev='<svg class="sic" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M9 5l7 7-7 7"/></svg>';
  const mag='<svg class="sic" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="11" cy="11" r="6.5"/><path d="M16 16l5 5"/></svg>';
  const right=(k==='search'?mag:(k==='folder'||k==='album')?chev:k==='track'&&dur?`<span class="sdur">${esc(dur)}</span>`:'')+(k==='track'&&canQueue(p,it,k,dur)?`<button class="row-add" title="Add to queue" aria-label="Add to queue">${PLUS}</button>`:'');
  return `<div class="srow pl${k==='text'?' dim':''}" role="button" ${attrs}>${icon&&k!=='folder'?`<img class="sthumb" loading="lazy" alt="" src="${icon}" onerror="this.remove()">`:''}
    <div class="stx"><div class="s1">${esc(title)}</div>${sub?`<div class="s2">${esc(sub)}</div>`:''}</div>${right}${hrt}</div>`;
}
function fillItems(p,from){
  const body=document.getElementById('sbody'); if(!body) return;
  const grid=!!p.grid; let h='', x='';
  if(p.album&&!grid){                                           // album page: only real tracks are numbered; notes and links ("About this album", web address) go below
    if(!from) p.tn=0;
    const allTracks=!p.items.some(it=>kindOf(it)==='track');    // nothing looks like a track: number everything, as before
    for(let i=from;i<p.items.length;i++){ const it=p.items[i];
      if(allTracks||kindOf(it)==='track') h+=itemHtml(p,it,i,grid,++p.tn); else x+=itemHtml(p,it,i,grid,0); }
    const ex=document.getElementById('sextra'); if(ex&&x) ex.insertAdjacentHTML('beforeend',x);
  } else for(let i=from;i<p.items.length;i++) h+=itemHtml(p,p.items[i],i,grid);
  body.insertAdjacentHTML('beforeend',h); markStations();
}
function watchMore(p){
  const more=document.getElementById('smore'); if(!more) return;
  if(p.done){ more.hidden=true; return; }
  more.textContent='Loading more\u2026 ('+p.items.length+(p.total!=null?' of '+p.total:'')+')';
  new IntersectionObserver((e,o)=>{ if(e[0].isIntersecting){ o.disconnect(); fetchMenu(p,p.items.length); } },{rootMargin:'300px'}).observe(more);
}
function openItem(p,it,el){
  const k=kindOf(it); if(k==='text') return;
  if(k==='track') return playItem(p,it,el);
  const L=linesOf(it), title=(L[0]||'').replace(/\s*\(\d+:\d{2}\)\s*$/,''), sub=L.slice(1).join(' \u00b7 ');
  if(k==='search') return navPush({t:'search',title,back:p.album?p.album.title:p.title,item:it,base:p.base,q:''});
  const req=browseReq(it,p.base,p); if(!req) return;
  const pp=it.presetParams||{}, shown=el&&el.querySelector('img.photo,img.sthumb'), hasPic=!!(shown&&shown.complete&&shown.naturalWidth>0);
  // an album page (cover, Play all, track rows) only makes sense for something with a cover to show
  navPush(mkPage(title,p.album?p.album.title:p.title,req.cmd,kvOf(req.params),k==='album'?{album:{title,sub,icon:hasPic?(it.icon||pp.icon||''):'',play:actionReq(it,p.base,'play'),add:actionReq(it,p.base,'add')}}:{}));
}
/* ---- add to the queue: albums, tracks and episodes - not live radio, which never ends ---- */
const TICK='<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"><path d="M5 12.5l4.5 4.5L19 7.5"/></svg>';
const PLUS='<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round"><path d="M12 5v14M5 12h14"/></svg>';
function canQueue(p,it,k,dur){
  if(k==='album') return !!(actionReq(it,p.base,'add')||actionReq(it,p.base,'play'));
  if(k!=='track') return false;
  if(isTuneInPage(p)&&!dur) return false;                         // a TuneIn station, not an episode
  return !!(actionReq(it,p.base,'add')||(it.presetParams||{}).favorites_url);
}
async function queueAlbumStream(p){                            // the whole album to the end of the queue
  const a=p.album||{};
  try{
    if(a.add) await pcmd([...a.add.cmd,...kvOf(a.add.params)]);
    else{ let n=0; for(const it of p.items){ const r=actionReq(it,p.base,'add'); if(r&&kindOf(it)==='track'){ await pcmd([...r.cmd,...kvOf(r.params)]); n++; } } if(!n) throw new Error('none'); }
    ctoast('Added to queue \u00b7 <b>'+esc(a.title||'')+'</b>');
  }catch(e){ ctoast('Couldn\u2019t add that one'); }
  refresh();
}
async function queueItem(p,it,el){
  const L=linesOf(it), title=(L[0]||'').replace(/\s*\(\d+:\d{2}\)\s*$/,''), req=actionReq(it,p.base,'add'), pp=it.presetParams||{};
  try{
    if(req) await pcmd([...req.cmd,...kvOf(req.params)]);
    else if(pp.favorites_url) await pcmd(['playlist','add',pp.favorites_url,title]);
    else throw new Error('no add');
    ctoast('Added to queue \u00b7 <b>'+esc(title)+'</b>');
  }catch(e){ ctoast('Couldn\u2019t add that one'); }
  refresh();
}
async function sendPlay(req,key){
  if(!req) return;
  streamSel={key:key||'',until:Date.now()+6000}; markStations();
  try{ await pcmd([...req.cmd,...kvOf(req.params)]); }catch(e){}
  refresh();
}
function playItem(p,it,el){
  return sendPlay(actionReq(it,p.base,'play')||actionReq(it,p.base,'go'),el?el.dataset.key:''); }

/* ---- search: a box, with an on-screen keyboard on the player's own screen only ---- */
const SKEYS=['1234567890','qwertyuiop','asdfghjkl','zxcvbnm'];
function hideKb(){ document.body.classList.remove('skb','kbdown'); }
const KBICON='<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><rect x="2.5" y="6" width="19" height="12" rx="2.5"/><path d="M6 10h.01M9.3 10h.01M12.6 10h.01M15.9 10h.01M18 10h.01M6 13.6h.01M18 13.6h.01M9 14h6"/></svg>';
/* the on-screen keyboard (player's screen only): the keys, a Hide key and the go key. onKey gets each key pressed */
function showKb(goLabel,onKey){
  let kb=document.getElementById('skb'); if(!kb){ kb=document.createElement('div'); kb.id='skb'; document.body.appendChild(kb);
    let y0=null;                                                         // swipe down on the keys: tuck them away
    kb.addEventListener('pointerdown',e=>{ y0=e.clientY; });
    addEventListener('pointerup',e=>{ if(y0!==null&&e.clientY-y0>40) kbDown(true); y0=null; },true); }
  if(!document.getElementById('kbshow')){ const sh=document.createElement('button'); sh.id='kbshow'; sh.setAttribute('aria-label','Show the keyboard'); sh.innerHTML=KBICON;
    sh.addEventListener('click',()=>kbDown(false)); document.body.appendChild(sh); }
  kb.innerHTML=SKEYS.map((r,i)=>`<div class="kr">${[...r].map(c=>`<button data-k="${c}">${c}</button>`).join('')}${i===3?'<button class="w" data-k="back">⌫</button>':''}</div>`).join('')
    +`<div class="kr"><button class="w hide" data-k="hide">⌄ Hide</button><button class="sp2" data-k=" ">space</button><button class="w go" data-k="go">${goLabel}</button></div>`;
  kb.onclick=e=>{ const b=e.target.closest('button'); if(!b) return; if(b.dataset.k==='hide'){ kbDown(true); return; } onKey(b.dataset.k); };
  document.body.classList.remove('kbdown'); document.body.classList.add('skb');
}
function kbDown(on){ if(!document.body.classList.contains('skb')) return; if(document.body.classList.contains('kbdown')===on) return;
  document.body.classList.toggle('kbdown',on); if(window.srKbChanged) window.srKbChanged(); }
async function renderSearch(p){
  const own=await isLocal(); if(!sValid(p)) return;
  streamsEl.innerHTML=sHead(p.title,null,p.back)+`<div class="sbox"><input id="sq" class="sin${own?' on':''}" placeholder="Search" value="${esc(p.q)}" autocomplete="off" ${own?'readonly inputmode="none"':''}><button class="btn primary" id="sgo">Search</button></div>`;
  const q=document.getElementById('sq'), go=()=>{ const v=q.value.trim(); if(!v) return; p.q=q.value;
    const req=actionReq(p.item,p.base,'go'); if(!req) return; req.params.search=v; hideKb();
    navPush(mkPage('\u201c'+v+'\u201d',p.title,req.cmd,kvOf(req.params))); };
  document.getElementById('sgo').onclick=go; q.onkeydown=e=>{ if(e.key==='Enter') go(); };
  if(!own){ q.focus(); return; }
  showKb('Search',k=>{ if(k==='back') q.value=q.value.slice(0,-1); else if(k==='go') go(); else q.value+=k; });
  q.addEventListener('click',()=>kbDown(false));                       // tap the box: keys back up
}

/* ---- TVHeadend: your radio channels (the TVH plugin's Radio channels folder), with their picons ---- */
const onRadio=()=>SECTION==='streams'&&curPage()&&curPage().t==='radio';
function renderRadioPage(){
  if(radio.items.length&&Date.now()-radio.at<300000){ buildStreams(); return; }
  loadRadio(true);
}
function streamsMsg(h,t){ if(streamsEl&&onRadio()) streamsEl.innerHTML=sHead('Radio',null,'Streams')+sMsg(h,t,true); }
async function loadRadio(force){
  if(!streamsEl||!onRadio()) return;
  if(radio.items.length&&!force&&Date.now()-radio.at<300000){ buildStreams(); return; }
  if(!radio.items.length) streamsEl.innerHTML=sHead('Radio',null,'Streams')+'<div class="msg">Loading radio channels\u2026</div>';
  try{
    const cmd=((streamApps.items.find(a=>a.tvh)||{}).cmd)||'TVH';
    const folders=(await lms([cmd,'items',0,50,'menu:'+cmd],PLAYER)).item_loop||[];
    const rf=folders.find(f=>/radio/i.test(f.text||''));
    const fid=rf&&rf.actions&&rf.actions.go&&rf.actions.go.params&&rf.actions.go.params.item_id;
    if(fid==null) return streamsMsg('No radio channels yet','The TVH plugin has no \u201cRadio channels\u201d folder. Check TVHeadend has radio channels enabled.');
    const list=(await lms([cmd,'items',0,1000,'menu:'+cmd,'item_id:'+fid],PLAYER)).item_loop||[];
    const items=list.filter(it=>it.type==='audio'||(it.presetParams&&it.presetParams.favorites_url)).map(it=>{
      const lines=linesOf(it), last=lines[lines.length-1], pp=it.presetParams||{};
      const nowL=lines.slice(1).find(l=>/^now\s*:/i.test(l));          // what's on: the TVH plugin's 'Now: programme' line (EPG mod)
      return {name:lines[0]||'Station',num:lines.length>1&&/^\d+$/.test(last)?last:'',now:nowL?nowL.replace(/^now\s*:\s*/i,'').trim():'',
              icon:it.icon||pp.icon||'',url:pp.favorites_url||'',item_id:it.params&&it.params.item_id};
    });
    if(radio.items.length&&radio.items.length===items.length&&items.every((x,i)=>x.name===radio.items[i].name&&x.icon===radio.items[i].icon)
       &&streamsEl.querySelector('.station')){                          // same channels: just update what's on, in place
      radio.items=items; radio.at=Date.now(); nowUpdate(); return; }
    radio.items=items; radio.cmd=cmd; radio.at=Date.now();
    if(!items.length) return streamsMsg('No radio channels yet','The TVH plugin\u2019s Radio channels folder is empty.');
    if(onRadio()) buildStreams();
  }catch(e){ streamsMsg('Can\u2019t load radio channels','Cadence couldn\u2019t reach LMS or the TVH plugin ('+esc(e.message)+').'); }
}
function buildStreams(){
  if(!streamsEl||!onRadio()) return;
  const items=radio.items;
  const tiles=items.map((st,i)=>`<div class="artist station pl" role="button" tabindex="0" data-i="${i}" data-name="${esc(st.name)}" data-url="${esc(st.url||'')}" data-key="r${i}">
      <div class="tile"><div class="art">${cover(st.name)}</div>${st.icon?`<img class="photo" loading="lazy" alt="" src="${iconSrc(st.icon)}" onerror="this.remove()">`:''}
      ${st.num?`<span class="chnum">${esc(st.num)}</span>`:''}<span class="eqi"><i></i><i></i><i></i></span>
      <div class="scrim"><div class="a-name">${esc(st.name)}</div><div class="a-now">${esc(st.now||'')}</div></div></div></div>`).join('');
  streamsEl.innerHTML=sHead('Radio',items.length,'Streams')+`<div class="wall${items.some(x=>x.now)?' has-now':''}">${tiles}</div>`;
  nowTimer();
  streamsEl.querySelectorAll('.station').forEach(b=>b.addEventListener('click',()=>playStation(+b.dataset.i)));
  status.textContent=items.length+' radio channels'; markStations();
}
function nowUpdate(){                                          // refresh the 'what's on' lines without redrawing the page
  if(!streamsEl) return; const w=streamsEl.querySelector('.wall'); if(w) w.classList.toggle('has-now',radio.items.some(x=>x.now));
  streamsEl.querySelectorAll('.station').forEach(b=>{ const st=radio.items[+b.dataset.i], n=b.querySelector('.a-now');
    if(st&&n&&n.textContent!==(st.now||'')) n.textContent=st.now||''; });
}
let nowT=null;
function nowTimer(){                                           // about once a minute while the Radio page is on screen
  clearInterval(nowT); if(!radio.items.some(x=>x.now)) return;
  nowT=setInterval(()=>{ if(!onRadio()){ clearInterval(nowT); nowT=null; return; } if(!document.hidden) loadRadio(true); },60000);
}
const normT=s=>String(s||'').toLowerCase().replace(/\s*\(\d+:\d{2}\)\s*$/,'').trim();
function markStations(){                                       // the playing station, track or album gets the amber outline
  if(!streamsEl) return;
  const els=streamsEl.querySelectorAll('.pl'); if(!els.length) return;
  const t=normT(curTitle), remote=String(curId==null?'':curId).charAt(0)==='-';
  let hit=null;
  const lanNow=/^https?:\/\/(localhost|127\.|10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|[^\/:]+\.local\b|[^\/:.]+(:\d+)?\/)/i.test(curUrl||'');   // TVHeadend plays from home, TuneIn from the internet
  if(hasTrack&&remote) els.forEach(b=>{ const u=b.dataset.url, n=normT(b.dataset.name), same=b.classList.contains('station')===lanNow;   // a name only matches on its own side
    if(!hit&&((curUrl&&u&&curUrl===u)||(same&&t&&n&&t===n))) hit=b.dataset.key; });
  const key=hit||(streamSel&&Date.now()<streamSel.until?streamSel.key:'');   // just tapped: show it straight away
  els.forEach(b=>{ const on=!!key&&b.dataset.key===key; b.classList.toggle('playing',on); b.classList.toggle('paused',on&&curMode!=='play'); });
}
async function playStation(i){
  const st=radio.items[i]; if(!st) return;
  streamSel={key:'r'+i,until:Date.now()+6000}; markStations();
  try{ await pcmd([radio.cmd,'playlist','play','menu:'+radio.cmd,'item_id:'+st.item_id]); }catch(e){}
  refresh();
  setTimeout(async()=>{ try{                                                   // the plugin's own play didn't start? play the stream directly
    const s=await pcmd(['status','-',1,'tags:u']);
    if((s.mode!=='play'||!s.remote)&&st.url){ await pcmd(['playlist','play',st.url,st.name]); refresh(); } }catch(e){} },2800);
}

function buildWall(){
  wallEl=document.createElement('div');
  const tiles=arts.map(a=>`<button class="artist" data-id="${esc(String(a.id))}" data-name="${esc(a.name)}">
      <div class="tile"><div class="art">${cover(a.name)}</div>
      <img class="photo" loading="lazy" alt="" src="/img?artist=${encodeURIComponent(a.id)}" onerror="this.remove()">
      <div class="scrim"><div class="a-name">${esc(a.name)}</div></div></div></button>`).join('');
  wallEl.innerHTML=`<div class="head az-on"><h1>Album Artists</h1><span class="count">${arts.length}</span>
      <div class="az" role="navigation" aria-label="Jump to a letter"></div>
      <button class="az-btn" aria-label="Jump to a letter"><span class="az-l">#</span><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"><path d="M6 9l6 6 6-6"/></svg></button></div>
    <div class="wall">${tiles}</div>`;
  wallEl.querySelectorAll('.artist').forEach(b=>b.addEventListener('click',()=>openArtist(b.dataset.id,b.dataset.name)));
  app.innerHTML=''; stack.length=0; app.appendChild(wallEl); streamsEl=null; sStack.length=0; SECTION='music'; syncNav(); updateChrome();
  azSetup();
}

/* ---- A-Z: strip beside the title, centre letter while scrolling, picker on narrow screens ----
   Letters come from LMS's own sort key (textkey), so jumps follow the library's order ("The" etc.). */
const AZ_LETTERS=["#",..."ABCDEFGHIJKLMNOPQRSTUVWXYZ"];
const azKey=a=>{ let k=String(a.tk||'').trim();
  if(!k){ k=String(a.name).replace(/^(the|a|an)\s+/i,''); }                     // older servers: work it out from the name
  k=k.normalize('NFD').replace(/[\u0300-\u036f]/g,'').charAt(0).toUpperCase();
  return /[A-Z]/.test(k)?k:'#'; };
let AZ={first:{},btn:{},shown:null,quiet:false,bigT:null,pin:null,pinY:0};
function azActive(){ return wallEl&&!stack.length&&wallEl.style.display!=='none'&&!document.getElementById('nf')?.classList.contains('open'); }
function azSetup(){
  AZ={first:{},btn:{},shown:null,quiet:false,bigT:null,pin:null,pinY:0};
  const els=wallEl.querySelectorAll('.artist');
  arts.forEach((a,i)=>{ const k=azKey(a); if(!AZ.first[k]) AZ.first[k]=els[i]; });
  const strip=wallEl.querySelector('.az'), pickL=document.getElementById('az-letters');
  strip.innerHTML=''; pickL.innerHTML='';
  AZ_LETTERS.forEach(L=>{ const b=document.createElement('button'); b.textContent=L; b.disabled=!AZ.first[L]; AZ.btn[L]=b; strip.appendChild(b);
    const p=document.createElement('button'); p.textContent=L; p.disabled=!AZ.first[L]; p.onclick=()=>{ azJump(L); azPick(false); }; pickL.appendChild(p); });
  // tap, or slide a finger along the strip
  let drag=false, lastK=null;
  const at=x=>{ for(const L of AZ_LETTERS){ const r=AZ.btn[L].getBoundingClientRect(); if(x>=r.left-1&&x<=r.right+1) return L; } return null; };
  strip.addEventListener('pointerdown',e=>{ drag=true; strip.setPointerCapture(e.pointerId); const k=at(e.clientX); if(k&&AZ.first[k]){ lastK=k; azJump(k); } });
  strip.addEventListener('pointermove',e=>{ if(!drag) return; const k=at(e.clientX); if(k&&k!==lastK&&AZ.first[k]){ lastK=k; azJump(k); } });
  ['pointerup','pointercancel'].forEach(ev=>strip.addEventListener(ev,()=>{ drag=false; lastK=null; }));
  wallEl.querySelector('.az-btn').onclick=()=>azPick(true);
  azFit(); azMark(azCurrent());
}
function azOffsets(){ const bar=document.querySelector('.bar'), head=wallEl&&wallEl.querySelector('.head');
  const bh=bar?bar.getBoundingClientRect().height:60, hh=head?head.getBoundingClientRect().height:70;
  document.documentElement.style.setProperty('--azbar',bh+'px'); document.documentElement.style.setProperty('--azoff',(bh+hh+6)+'px'); return bh+hh; }
function azCurrent(){ const y=azOffsets()+10; let k=null, kTop=-1e9;
  for(const L of AZ_LETTERS){ const t=AZ.first[L]; if(!t) continue; const top=t.getBoundingClientRect().top;
    if(top<=y&&top>kTop+2){ k=L; kTop=top; } }                                  // letters starting in the same row: the earlier one
  if(innerHeight+scrollY>=document.documentElement.scrollHeight-2)              // at the very bottom: the last section in view
    for(const L of AZ_LETTERS){ const t=AZ.first[L]; if(t&&t.getBoundingClientRect().top<innerHeight*0.55) k=L; }
  return k||AZ_LETTERS.find(L=>AZ.first[L])||'#'; }
function azMark(k){ if(k===AZ.shown) return; AZ.shown=k; AZ_LETTERS.forEach(L=>AZ.btn[L]&&AZ.btn[L].classList.toggle('cur',L===k));
  const l=wallEl&&wallEl.querySelector('.az-l'); if(l) l.textContent=k; }
function azFlash(k){ const b=document.getElementById('az-big'); b.textContent=k; b.classList.add('on'); clearTimeout(AZ.bigT); AZ.bigT=setTimeout(()=>b.classList.remove('on'),650); }
function azJump(k){ const t=AZ.first[k]; if(!t) return; AZ.quiet=true; azOffsets();
  t.scrollIntoView({block:'start',behavior:'instant'}); AZ.pin=k; AZ.pinY=scrollY; azMark(k); azFlash(k);   // the tapped letter stays shown
  wallEl.querySelectorAll('.artist.az-land').forEach(x=>x.classList.remove('az-land','az-fade'));
  t.classList.add('az-land'); setTimeout(()=>t.classList.add('az-fade'),900); setTimeout(()=>t.classList.remove('az-land','az-fade'),2000);   // where you landed
  setTimeout(()=>AZ.quiet=false,100); }
function azPick(open){ const p=document.getElementById('az-pick');
  if(open){ const k=azCurrent(); [...document.getElementById('az-letters').children].forEach(b=>b.classList.toggle('cur',b.textContent===k)); }
  p.classList.toggle('open',!!open); }
function azFit(){ if(!wallEl) return; const head=wallEl.querySelector('.head'), strip=wallEl.querySelector('.az'); if(!head||!strip) return;
  head.classList.remove('az-narrow');
  const room=head.clientWidth-head.querySelector('h1').offsetWidth-head.querySelector('.count').offsetWidth-90;
  head.classList.toggle('az-narrow', strip.scrollWidth>room); }
let azRaf=0;
addEventListener('scroll',()=>{ if(!azActive()||azRaf) return; azRaf=requestAnimationFrame(()=>{ azRaf=0;
  if(AZ.pin&&Math.abs(scrollY-AZ.pinY)<4){ azMark(AZ.pin); return; } AZ.pin=null;   // until you scroll by hand
  const k=azCurrent(); azMark(k); if(!AZ.quiet) azFlash(k); }); },{passive:true});
addEventListener('resize',()=>{ if(wallEl){ azFit(); azOffsets(); } });
document.getElementById('az-x').onclick=()=>azPick(false);
document.getElementById('az-pick').addEventListener('click',e=>{ if(e.target.id==='az-pick') azPick(false); });

async function openArtist(id,name){
  const view=document.createElement('div'); view.className='view';
  view.innerHTML=`<button class="back">${IC.back}<span class="lbl">Album Artists</span></button>
    <div class="v-head"><div><h2>${esc(name)}</h2><div class="v-sub" id="vsub">loading…</div></div>
      <div class="v-actions">
        <div class="navseg asort" id="a-sort" role="group" aria-label="Sort albums"><button data-s="new">Newest</button><button data-s="old">Oldest</button><button data-s="az">A–Z</button><button data-s="added">Added</button></div>
        <button class="btn primary" id="a-play">Play all</button>
        <button class="btn" id="a-shuffle">Shuffle</button>
      </div></div>
    <div id="sections"></div>`;
  view.querySelector('.back').addEventListener('click',popView);
  view.querySelector('#a-play').addEventListener('click',()=>playArtist(id,false));
  view.querySelector('#a-shuffle').addEventListener('click',()=>playArtist(id,true));
  view.querySelector('#a-play').insertAdjacentHTML('afterbegin',IC.play);
  view.querySelector('#a-shuffle').insertAdjacentHTML('afterbegin',IC.shuffle);
  pushView(view);
  try{
    const r=await lms(['albums',0,25000,'tags:aajlqswyKRSSW24','artist_id:'+id]);
    const albums=(r.albums_loop||[]).slice();
    let added=null;                                               // LMS's "recently added" order, fetched the first time it's asked for
    const nm=a=>String(a.album||'').replace(/^(the|a|an)\s+/i,'').toLowerCase(), yr=a=>parseInt(a.year)||0;
    const SORTS={
      new:(a,b)=>yr(b)-yr(a)||nm(a).localeCompare(nm(b)),
      old:(a,b)=>(yr(a)||9999)-(yr(b)||9999)||nm(a).localeCompare(nm(b)),
      az:(a,b)=>nm(a).localeCompare(nm(b))||yr(a)-yr(b),
      added:(a,b)=>(added.get(String(a.id))??1e9)-(added.get(String(b.id))??1e9)||yr(b)-yr(a)};
    let mode='new'; try{ mode=localStorage.getItem('cadence.asort')||'new'; }catch(e){} if(!SORTS[mode]) mode='new';
    async function draw(){
      if(mode==='added'&&!added){ try{ const n=await lms(['albums',0,25000,'sort:new','tags:l','artist_id:'+id]);
        added=new Map((n.albums_loop||[]).map((a,i)=>[String(a.id),i])); }catch(e){ added=new Map(); } }
      albums.sort(SORTS[mode]);
      view.querySelectorAll('#a-sort button').forEach(b=>b.setAttribute('aria-pressed',String(b.dataset.s===mode)));
    const PRIMARY=new Set(['1','5']);
    function groupOf(a){
      const rt=a.release_type?String(a.release_type).toUpperCase():'';
      const isComp=parseInt(a.compilation||0)===1 && (rt===''||rt==='ALBUM');
      if(isComp) return 'COMPILATION';
      const roles=String(a.role_ids||'').split(',').filter(Boolean);
      if(roles.length>0 && !roles.some(x=>PRIMARY.has(x))) return 'APPEARANCE';
      return rt||'ALBUM';
    }
    const ORDER=['ALBUM','EP','BOXSET','BESTOF','LIVE','SOUNDTRACK','COMPILATION','SINGLE','DEMO','APPEARANCE'];
    const LABELS={ALBUM:'Albums',EP:'EPs',BOXSET:'Box Sets',BESTOF:'Best Of',LIVE:'Live',
      SOUNDTRACK:'Soundtracks',COMPILATION:'Compilations',SINGLE:'Singles',DEMO:'Demos',APPEARANCE:'Appears On'};
    const groups={};
    for(const a of albums){ const g=groupOf(a); (groups[g]||(groups[g]=[])).push(a); }
    const keys=Object.keys(groups).sort((x,y)=>{ let ix=ORDER.indexOf(x),iy=ORDER.indexOf(y);
      if(ix<0)ix=ORDER.length; if(iy<0)iy=ORDER.length; return ix-iy||x.localeCompare(y); });
    let html='', shown=[];
    for(const k of keys){ const label=LABELS[k]||(k.charAt(0)+k.slice(1).toLowerCase());
      html+=`<div class="section-label">${esc(label)}</div><div class="albums">${groups[k].map(albumTile).join('')}</div>`;
      shown=shown.concat(groups[k]); }
    if(!html) html='<div class="msg" style="padding:20px 0">No albums found for this artist.</div>';
    const sec=view.querySelector('#sections'); sec.innerHTML=html;
    sec.querySelectorAll('.album').forEach((n,i)=>{
      n.addEventListener('click',()=>openAlbum(shown[i],name));
      const pb=n.querySelector('.tile-play:not(.tile-add)'), ab=n.querySelector('.tile-add');
      if(pb) pb.addEventListener('click',e=>{ e.stopPropagation(); playAlbum(shown[i],0); });
      if(ab) ab.addEventListener('click',e=>{ e.stopPropagation(); addAlbumTile(shown[i]); });
    });
    }
    view.querySelector('#a-sort').addEventListener('click',e=>{ const b=e.target.closest('button[data-s]'); if(!b||b.dataset.s===mode) return;
      mode=b.dataset.s; try{ localStorage.setItem('cadence.asort',mode); }catch(e){} draw(); });
    await draw();
    view.querySelector('#vsub').textContent=albums.length+(albums.length===1?' release':' releases');
  }catch(e){
    view.querySelector('#vsub').textContent='';
    view.querySelector('#sections').innerHTML=`<div class="msg" style="padding:20px 0">Couldn't load albums (${esc(e.message)}).</div>`;
  }
}

async function openAlbum(al,fromName,follow){
  const view=document.createElement('div'); view.className='view avd'; view.dataset.albumId=String(al.id||''); view.dataset.follow=follow?'1':'';
  const cid=al.artwork_track_id;
  const photo=`<img class="photo" alt=""${cid?` src="/cover?id=${encodeURIComponent(cid)}&s=720"`:' style="display:none"'} onerror="this.style.display='none'">`;
  view.innerHTML=`<div class="topstrip"><button class="back">${IC.back}<span class="lbl">${esc(fromName||'Back')}</span></button><div class="d-sub" id="dsub">${[esc(al.artist||''),al.year].filter(Boolean).join(' · ')}</div></div>
    <div class="detail">
      <div class="d-cover">
        <div class="cover"><div class="art">${cover(al.album||'')}</div>${photo}<div class="cover-progress"><div class="rail"></div><div class="fill"></div></div></div>
        <div class="d-title">${esc(al.album||'')}</div>
        <div class="d-actions" id="d-actions">
          <button class="btn primary" id="d-play">Play</button>
          <button class="btn" id="d-queue">Queue</button>
          <button class="btn" id="d-shuffle">Shuffle</button>
        </div>
        <div class="d-transport" id="d-transport" hidden>
          <button class="tog" id="t-shuffle"></button>
          <button class="ctl" id="t-prev"></button>
          <button class="play" id="t-play"></button>
          <button class="ctl" id="t-next"></button>
          <button class="tog" id="t-repeat"></button>
        </div>
        <div class="d-volrow" id="d-volrow" hidden>
          <button id="t-voldn"></button>
          <div class="volbar"><div class="vfill" id="t-vfill"></div></div>
          <button id="t-volup"></button>
        </div>
      </div>
      <div class="d-tracks"><div class="tracks" id="tracks">loading…</div></div>
    </div>`;
  view.querySelector('.back').addEventListener('click',popView);
  view.querySelector('#d-play').addEventListener('click',()=>playAlbum(al,0));
  view.querySelector('#d-queue').addEventListener('click',()=>queueAlbum(al));
  view.querySelector('#d-shuffle').addEventListener('click',()=>shuffleAlbum(al));
  view.querySelector('#d-play').insertAdjacentHTML('afterbegin',IC.play);
  view.querySelector('#d-queue').insertAdjacentHTML('afterbegin',IC.queue);
  view.querySelector('#d-shuffle').insertAdjacentHTML('afterbegin',IC.shuffle);
  const ic=(sel,n)=>{ const b=view.querySelector(sel); if(b) b.innerHTML=IC[n]; };
  ic('#t-prev','prev'); ic('#t-next','next'); ic('#t-shuffle','shuffle'); ic('#t-voldn','voldn'); ic('#t-volup','volup');
  view.querySelector('#t-prev').addEventListener('click',tPrev);
  view.querySelector('#t-play').addEventListener('click',tPlay);
  view.querySelector('#t-next').addEventListener('click',tNext);
  view.querySelector('#t-shuffle').addEventListener('click',()=>pcmd(['playlist','shuffle',curShuffle>0?'0':'1']).then(refresh).catch(()=>{}));
  view.querySelector('#t-repeat').addEventListener('click',()=>{ const nx=curRepeat===0?2:(curRepeat===2?1:0); pcmd(['playlist','repeat',String(nx)]).then(refresh).catch(()=>{}); });
  view.querySelector('#t-voldn').addEventListener('click',()=>pcmd(['mixer','volume','-5']).then(refresh).catch(()=>{}));
  view.querySelector('#t-volup').addEventListener('click',()=>pcmd(['mixer','volume','+5']).then(refresh).catch(()=>{}));
  pushView(view); updateTransport();
  { const tb=view.querySelector('.d-tracks'); if(tb) tb.addEventListener('scroll',()=>{ if(!progScroll) lastManualScroll=Date.now(); }); }
  try{
    const r=await lms(['tracks',0,2000,'album_id:'+al.id,'sort:tracknum','tags:aodrTA']);
    const ts=r.titles_loop||[];
    // Per-track artist, role-aware. Prefer LMS's pre-formatted *_display fields (new
    // scanner), then raw roles, then the resolved 'a' artist. Any can be multi-valued.
    const VA='various artists';
    const aaLC=(al.artist||'').trim().toLowerCase();
    const join=v=>v==null?'':(Array.isArray(v)?v.filter(Boolean).join(', '):String(v));
    const tArt=t=>join(t.trackartist_display!=null?t.trackartist_display
                     :(t.trackartist!=null?t.trackartist
                     :(t.artist_display!=null?t.artist_display:t.artist)));
    // Compilation if LMS flags it, or any track carries an artist distinct from the
    // album artist. Derived from the tracklist so the now-playing/follower path
    // (which builds al without a compilation field) still gets it right.
    const isComp = parseInt(al.compilation||0)===1
                || ts.some(t=>{ const a=join(t.trackartist_display||t.trackartist||t.artist_display).trim().toLowerCase(); return a && a!==aaLC && a!==VA; });
    let total=0;
    view.querySelector('#tracks').innerHTML = ts.map((t,i)=>{
      total+=parseFloat(t.duration)||0;
      const fmt=ftype(t.type);
      const rate=[fkhz(t.samplerate),(t.bitrate?String(t.bitrate).trim():'')].filter(Boolean).join(' · ');
      const ta=tArt(t), taLC=ta.trim().toLowerCase();
      const showTa = ta && taLC!==VA && (isComp || taLC!==aaLC);
      return `<div class="track" data-idx="${i}" data-tid="${esc(String(t.id||''))}"><div class="t-num"><span class="num">${t.tracknum||''}</span><span class="teq"><i></i><i></i><i></i></span></div>
        <div class="t-title">${esc(t.title||'')}${showTa?`<div class="t-artist">${esc(ta)}</div>`:''}</div>
        <div class="t-fmt">${esc(fmt)}</div>
        <div class="t-rate">${esc(rate)}</div>
        <div class="t-dur">${t.duration?fdur(t.duration):''}</div>
        <button class="t-add" title="Add to queue" aria-label="Add to queue">${PLUS}</button></div>`;
    }).join('') || '<div class="msg" style="padding:8px 0">No tracks found.</div>';
    view.querySelectorAll('.track').forEach(n=>n.addEventListener('click',e=>{
      const ab=e.target.closest('.t-add');
      if(ab){ e.stopPropagation(); addTrackRow(ts[parseInt(n.dataset.idx)],ab); return; }   // + : just this song, on the end of the queue
      playAlbum(al,parseInt(n.dataset.idx)); }));
    const bits=[esc(al.artist||''),al.year,ts.length+' tracks',total?ftotal(total):''].filter(Boolean);
    view.querySelector('#dsub').textContent=bits.join(' · ');
    markNowPlaying();
    if(follow){ const p=view.querySelector('.track.playing'); if(p){ progScroll=true; p.scrollIntoView({block:'center'}); setTimeout(()=>{progScroll=false;},700); } }
  }catch(e){
    view.querySelector('#tracks').innerHTML=`<div class="msg" style="padding:8px 0">Couldn't load tracks (${esc(e.message)}).</div>`;
  }
}

async function load(){
  status.textContent='connecting…';
  app.innerHTML='<div class="msg">Loading your library…</div>';
  try{
    const r=await lms(['artists',0,20000,'role_id:ALBUMARTIST','tags:s']);      // tags:s -> LMS's sort letter (textkey)
    arts=(r.artists_loop||[]).map(a=>({id:a.id,name:a.artist||a.name,tk:a.textkey})).filter(a=>a.name);
    if(!arts.length){ app.innerHTML='<div class="msg"><h2>Connected, but no album artists came back</h2>Has the library finished scanning, and do your files carry album-artist tags?</div>'; status.textContent='0 album artists'; return; }
    buildWall();
    status.textContent=arts.length+' album artists';
  }catch(e){
    status.textContent='not connected';
    app.innerHTML=`<div class="msg"><h2>Can't reach your LMS server</h2>
      Check the address in <code>/etc/cadence-kiosk.conf</code> and that the server is running.
      <div style="margin-top:8px;font-size:13px">(${esc(e.message)})</div>
      <button onclick="load()">Try again</button></div>`;
  }
}

document.getElementById('np-play').addEventListener('click',tPlay);
document.getElementById('np-next').addEventListener('click',tNext);
document.getElementById('np-prev').addEventListener('click',tPrev);
document.getElementById('np-volume').addEventListener('change',e=>tVol(e.target.value));
document.getElementById('np-voldn').addEventListener('click',()=>pcmd(['mixer','volume','-5']).then(refresh).catch(()=>{}));
document.getElementById('np-volup').addEventListener('click',()=>pcmd(['mixer','volume','+5']).then(refresh).catch(()=>{}));

/* ---- tap the mini bar -> open the playing album's page ---- */
function openNowAlbum(){
  if(!curAlbum || curAlbum.id==null) return;
  const top = stack.length? stack[stack.length-1] : null;
  if(top && top.dataset && top.dataset.albumId===String(curAlbum.id)) return;
  openAlbum(curAlbum, 'Back', true);
}
function followSwap(){
  const el=stack.pop(); if(el) el.remove();   // drop the stale follower
  openAlbum(curAlbum, 'Back', true);           // reopen for the new album, in its place
}
document.getElementById('np-cover').addEventListener('click',e=>{ e.stopPropagation(); if(window.nfOpen) window.nfOpen(); else openNowAlbum(); });   // cover -> full screen
document.getElementById('np-eq').addEventListener('click',openNowAlbum);
document.getElementById('np-meta').addEventListener('click',openNowAlbum);

setInterval(()=>{ if(status.textContent==='not connected') load(); }, 15000);
function setHdr(){ const b=document.querySelector('.bar'); if(b) document.documentElement.style.setProperty('--hdr', b.offsetHeight+'px'); }
addEventListener('resize', setHdr); addEventListener('load', setHdr); setHdr();
document.getElementById('np-prev').innerHTML=IC.prev;
document.getElementById('np-play').innerHTML=IC.play;
document.getElementById('np-next').innerHTML=IC.next;
document.getElementById('np-voldn').innerHTML=IC.voldn;
document.getElementById('np-volup').innerHTML=IC.volup;
setInterval(()=>{ if(curMode==='play' && npDuration>0){ npElapsed=Math.min(npElapsed+0.5,npDuration); updateProgress(); } },500);
setInterval(poll, 1500);

/* ---- Screensaver: after a while with no music (and no touches) on the player's own screen, a 12-hour clock and the
   date over a slow lava lamp whose colours drift round the spectrum. A touch closes it without pressing anything
   underneath; music starting (from any device) closes it too. */
const SS={on:false,el:null,raf:0,lastAct:Date.now(),lastMusic:Date.now(),swallowUntil:0,hueT:Math.random(),last:0,lastDraw:0,shown:''};
function ssMinutes(){ let v=null; try{ v=localStorage.getItem('cadence.ss'); }catch(e){} const n=v===null?10:+v; return [0,5,10,30].includes(n)?n:10; }
['pointerdown','keydown','wheel','touchstart'].forEach(ev=>addEventListener(ev,()=>{ if(!SS.on) SS.lastAct=Date.now(); },{capture:true,passive:true}));
['click','pointerup','mouseup','touchend'].forEach(ev=>addEventListener(ev,e=>{                       // the touch that woke it presses nothing
  if(Date.now()<SS.swallowUntil){ e.stopPropagation(); if(e.cancelable) e.preventDefault(); } },{capture:true}));
function ssBuild(){
  const el=document.createElement('div'); el.id='ss'; el.setAttribute('aria-hidden','true');
  el.innerHTML='<canvas width="160" height="96"></canvas><div class="shade"></div><div class="face"><div class="time"></div><div class="date"></div></div>';
  const wake=e=>{ if(!SS.on) return; e.preventDefault(); e.stopPropagation(); SS.swallowUntil=Date.now()+400;   /* just long enough for this tap's own release and click */ SS.lastAct=Date.now(); ssHide(); };
  el.addEventListener('pointerdown',wake); el.addEventListener('touchstart',wake,{passive:false});
  addEventListener('keydown',e=>{ if(SS.on){ e.preventDefault(); SS.lastAct=Date.now(); ssHide(); } },true);
  document.body.appendChild(el); SS.el=el;
  const cv=el.querySelector('canvas'); SS.g=cv.getContext('2d'); SS.img=SS.g.createImageData(cv.width,cv.height);
  SS.blobs=[...Array(7)].map((_,i)=>({x:.12+.76*((i*0.379)%1), r:.075+.04*((i*0.618)%1), ph:i*1.7, sp:.000035+.00002*((i*0.43)%1), sw:.000021+.00001*i, hue:i*0.022}));
}
const SS_DAYS=['Sunday','Monday','Tuesday','Wednesday','Thursday','Friday','Saturday'], SS_MONTHS=['January','February','March','April','May','June','July','August','September','October','November','December'];
function ssClock(){ const d=new Date(), h=d.getHours(), h12=h%12||12, m=String(d.getMinutes()).padStart(2,'0'), ap=h<12?'am':'pm', key=h12+':'+m+ap+d.getDate();
  if(key===SS.shown) return; SS.shown=key;
  SS.el.querySelector('.time').innerHTML=`${h12}:${m}<small>${ap}</small>`; SS.el.querySelector('.date').textContent=`${SS_DAYS[d.getDay()]} ${d.getDate()} ${SS_MONTHS[d.getMonth()]}`; }
const ssRGB=(h,s,l)=>{ const k=n=>(n+h*12)%12, a=s*Math.min(l,1-l), f=n=>l-a*Math.max(-1,Math.min(k(n)-3,9-k(n),1)); return [f(0)*255,f(8)*255,f(4)*255]; };
function ssFrame(now){
  if(!SS.on) return; SS.raf=requestAnimationFrame(ssFrame);
  if(now-SS.lastDraw<1000/30) return;                                    // 30 frames a second is plenty for slow wax
  const dt=Math.min(100,now-(SS.last||now)); SS.last=now; SS.lastDraw=now;
  SS.hueT+=dt/(6*60*1000);                                               // once round the spectrum every 6 minutes
  const g=SS.g, img=SS.img, px=img.data, W=img.width, H=img.height;
  const bs=SS.blobs.map(b=>{ const y=.5-.42*Math.sin(now*b.sp+b.ph), x=b.x+.06*Math.sin(now*b.sw+b.ph*2); return {x:x*W, y:y*H, r2:(b.r*H*1.25)**2, hue:(SS.hueT+b.hue)%1}; });
  const bg=ssRGB(SS.hueT%1,.45,.035);
  for(let j=0;j<H;j++) for(let i=0;i<W;i++){
    let f=0, hx=0, hy=0;
    for(const b of bs){ const dx=i-b.x, dy=(j-b.y)*1.15, v=b.r2/(dx*dx+dy*dy+1); f+=v; const a=b.hue*6.2832; hx+=Math.cos(a)*v; hy+=Math.sin(a)*v; }
    const o=(j*W+i)*4, hue=((Math.atan2(hy,hx)/6.2832)+1)%1;
    if(f<0.85){ const gl=Math.min(1,f*0.35)*0.10, gc=ssRGB(hue,.7,.5); px[o]=bg[0]+gc[0]*gl; px[o+1]=bg[1]+gc[1]*gl; px[o+2]=bg[2]+gc[2]*gl; px[o+3]=255; continue; }
    const e=Math.min(1,(f-0.85)/1.2), core=Math.min(1,Math.max(0,(f-2.2)/2.5)), c=ssRGB(hue,.9-.2*core,.24+.16*e+.12*core), k=Math.min(1,(f-0.85)/0.18);
    px[o]=bg[0]+(c[0]-bg[0])*k; px[o+1]=bg[1]+(c[1]-bg[1])*k; px[o+2]=bg[2]+(c[2]-bg[2])*k; px[o+3]=255;
  }
  g.putImageData(img,0,0);
  const face=SS.el.querySelector('.face'), fw=face.offsetWidth, fh=face.offsetHeight, VW=innerWidth, VH=innerHeight;   // the clock drifts slowly round the middle
  const ax=Math.max(0,(VW-fw)/2*0.55), ay=Math.max(0,(VH-fh)/2*0.45);
  face.style.transform=`translate(${((VW-fw)/2+ax*Math.sin(now/97000)*Math.cos(now/151000)).toFixed(1)}px,${((VH-fh)/2+ay*Math.sin(now/73000+1.3)).toFixed(1)}px)`;
}
function ssShow(){ if(SS.on) return; if(!SS.el) ssBuild(); SS.on=true; SS.shown=''; ssClock(); SS.last=0; SS.raf=requestAnimationFrame(ssFrame); SS.el.classList.add('on'); }
function ssHide(){ if(!SS.on) return; SS.on=false; cancelAnimationFrame(SS.raf); SS.el.classList.remove('on'); }
setInterval(async()=>{
  const now=Date.now();
  if(curMode==='play'){ SS.lastMusic=now; if(SS.on) ssHide(); return; }   // music (from any device) closes it
  if(SS.on){ ssClock(); return; }
  const m=ssMinutes(); if(!m) return;
  const wait=(window.__ssTestMs||m*60000);
  if(now-SS.lastMusic<wait||now-SS.lastAct<wait) return;
  if(!(await isLocal())) return;                                          // the player's own screen only
  if(curMode!=='play') ssShow();
},1000);
poll();
load();
</script>
<script>
/* ======================================================================
   Cadence CD ripper — talks to cadence-ripper through /rip on this server.
   Hidden entirely unless the ripper answers; re-checks every 20 s.
   ====================================================================== */
(()=>{
const AUTO_OPEN=true;          // a new disc opens the ripper when nothing is playing
const RIC={
 check:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"><path d="M5 12.5l4.5 4.5L19 7.5"/></svg>',
 eject:'<svg viewBox="0 0 24 24" fill="currentColor"><path d="M10.8 5.1a1.5 1.5 0 0 1 2.4 0l5.6 7.5c.74 1-.03 2.4-1.2 2.4H6.4c-1.23 0-1.94-1.4-1.2-2.4z"/><rect x="5" y="17" width="14" height="3" rx="1.5"/></svg>',
 rip:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="12" cy="12" r="9"/><circle cx="12" cy="12" r="2.5"/><path d="M12 3a9 9 0 0 1 9 9"/></svg>',
 warn:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 4 2.8 19.5h18.4z"/><path d="M12 10v4.5"/><circle cx="12" cy="17.2" r=".6" fill="currentColor"/></svg>',
 dash:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M7 12h10"/></svg>',
 retry:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M20 12a8 8 0 1 1-2.35-5.65"/><polyline points="20 4 20 9 15 9"/></svg>',
 back:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"><path d="M15 5l-7 7 7 7"/></svg>'
};
const $=id=>document.getElementById(id);
const E=s=>String(s??'').replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));
const mmss=s=>{s=Math.round(s);return `${Math.floor(s/60)}:${String(s%60).padStart(2,'0')}`};
const hm=s=>{s=Math.round(s);const m=Math.floor(s/60);return m?`${m}m ${String(s%60).padStart(2,'0')}s`:`${s}s`};
const CIRC=2*Math.PI*9;
function glyph(pct,spin){
  const off=pct==null?CIRC*.72:CIRC*(1-Math.max(0,Math.min(100,pct))/100);
  return `<svg class="dglyph${spin?' spin':''}" viewBox="0 0 24 24" aria-hidden="true"><circle class="ring" cx="12" cy="12" r="9"/>
    <circle class="arc" cx="12" cy="12" r="9" stroke-dasharray="${CIRC}" stroke-dashoffset="${off}"/><circle class="hub" cx="12" cy="12" r="2.6"/></svg>`;
}
const RPAL=[['#2f4b4a','#7fb3a6'],['#4a3326','#c98a5a'],['#2b3a52','#7fa0cf'],['#40304f','#a487c0'],['#4d4326','#cbb562'],['#26403a','#6fb39a']];
function art(seed,grey){
  let h=0;for(const c of String(seed))h=(h*31+c.charCodeAt(0))>>>0;
  const [bg,fg]=grey?['#232427','#4a4d52']:RPAL[h%RPAL.length];
  return `<svg viewBox="0 0 100 100" preserveAspectRatio="xMidYMid slice"><rect width="100" height="100" fill="${bg}"/>
    <circle cx="50" cy="50" r="30" fill="none" stroke="${fg}" stroke-width="3"/><circle cx="50" cy="50" r="19" fill="none" stroke="${fg}" stroke-width="3"/><circle cx="50" cy="50" r="5" fill="${fg}"/></svg>`;
}
const img=(url)=>url?`<img class="rcov" src="${E(url)}" alt="" onerror="this.remove()">`:'';
const lensList=l=>(l||[]).map((x,i)=>({title:'Track '+(i+1),sectors:x}));
const shortPath=d=>E(String(d).replace(/^.*?(cadence-rips\/)/,'$1')).split('/').join(' / ');

async function call(path,body){
  const ctl=new AbortController(), t=setTimeout(()=>ctl.abort(),6000);
  try{
    const opt=body===undefined?{cache:'no-store',signal:ctl.signal}
      :{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(body),signal:ctl.signal};
    const r=await fetch('/rip/'+path,opt);
    return {ok:r.ok,code:r.status,j:await r.json().catch(()=>({}))};
  }catch(e){return {ok:false,code:0,j:{}};}
  finally{clearTimeout(t);}
}

const UI={present:false,open:false,sel:0,armCancel:false,armTimer:null,last:null,prev:null,sig:'',dismissed:null,hist:null,lastActive:null};
const playing=()=>typeof curMode!=='undefined'&&curMode==='play';
const liveResult=s=>s&&s.result&&s.result.dir!==UI.dismissed?s.result:null;

/* ---- header chip + panel ---- */
(function mount(){
  const st=$('status'); if(!st||$('ripchip')) return;
  const wrap=document.createElement('div'); wrap.className='bar-right';
  st.parentNode.insertBefore(wrap,st);
  wrap.innerHTML='<button class="ripchip" id="ripchip" hidden></button>'; wrap.appendChild(st);
  const v=document.createElement('div'); v.className='avd rip'; v.id='ripview'; v.hidden=true;
  document.body.appendChild(v);
  $('ripchip').onclick=openRip;
  if(typeof setHdr==='function') setHdr();
})();

function openRip(){UI.open=true;UI.sig='';$('ripview').hidden=false;loadHistory();render(UI.last,true);}
function closeRip(){
  UI.open=false;$('ripview').hidden=true;
  const s=UI.last; if(s&&s.result&&s.state!=='ripping') UI.dismissed=s.result.dir;
  chip(s||{state:'idle'});
}
async function loadHistory(){
  const r=await call('history'); if(!r.ok) return;
  UI.hist=r.j.items||[];
  if(UI.open&&UI.last&&page_kind(UI.last)==='home'){UI.sig='';render(UI.last,true);}
}

function chip(s){
  const el=$('ripchip'); if(!el) return;
  const st=s.state, p=s.progress||{}, res=liveResult(s);
  let html,cls='',label;
  if(st==='lookup'){html=glyph(null,true)+'<span class="lbl">Reading disc</span>';label='Disc inserted, looking it up';}
  else if(st==='matches'){cls='ready';html=glyph(0)+`<span class="lbl">Ready to rip \u00b7 ${E((s.matches[0]||{}).artist)}</span>`;label='Disc ready to rip';}
  else if(st==='notfound'){cls='ready';html=glyph(0)+'<span class="lbl">Unknown disc</span>';label='Disc not found on MusicBrainz';}
  else if(st==='ripping'){html=glyph(p.overall||0)+`<span class="lbl">Ripping</span><span class="num">${Math.floor(p.overall||0)}%${p.eta?' \u00b7 '+E(p.eta):''}</span>`;label=`Ripping, ${Math.floor(p.overall||0)} percent`;}
  else if(st==='stopped'){cls='warn';html=glyph(0)+'<span class="lbl">Rip stopped</span>';label='Rip stopped';}
  else if(st==='error'){cls='warn';html=glyph(0)+'<span class="lbl">Ripper needs attention</span>';label='Ripper error';}
  else if(res){cls=res.accurate===false?'warn':'';html=glyph(100)+`<span class="lbl">${res.accurate===false?'Rip finished with warnings':'Rip complete'}</span>`;label='Rip complete';}
  else {cls='idle';html=glyph(0);label='CD ripper';}
  el.hidden=!UI.present||UI.open; el.className='ripchip '+cls; el.setAttribute('aria-label',label); el.title=label;
  if(el.dataset.h!==html){el.innerHTML=html;el.dataset.h=html;}
}

function page_kind(s){
  if(['lookup','error','stopped','matches','notfound','ripping'].includes(s.state)) return s.state;
  return liveResult(s)?'result':'home';
}
function sigOf(s){return [page_kind(s),(s.matches||[]).map(m=>m.id).join(),s.error,UI.sel,UI.armCancel,(UI.hist||[]).length,
  (UI.hist||[]).filter(x=>!x.has_cover).length,JSON.stringify(s.covers||null)].join('|');}

function render(s,force){
  if(!s) return;
  UI.last=s;
  if(s.state==='lookup'||s.state==='ripping') UI.dismissed=null;
  if(s.state==='done'&&UI.prev&&UI.prev!=='done') loadHistory();
  const cr=!!(s.covers&&s.covers.running); if(UI.coverRun&&!cr) loadHistory(); UI.coverRun=cr;
  // a disc has just appeared: judged by any disc state following no disc, because a
  // quick lookup can finish between two polls and 'lookup' is never seen
  const fresh=['lookup','matches','notfound','error'].includes(s.state)&&(UI.prev==='idle'||UI.prev==='done');
  UI.prev=s.state;
  if(fresh&&AUTO_OPEN&&!playing()&&!UI.open) return openRip();
  chip(s);
  if(!UI.open) return;
  const v=$('ripview'), sig=sigOf(s);
  if(force||sig!==UI.sig){UI.sig=sig;v.dataset.kind=page_kind(s);v.innerHTML=page(s);wire(s);}
  else patch(s);
}

function coverTool(s,h){
  const c=s.covers||{}, missing=(h||[]).filter(x=>!x.has_cover).length;
  if(c.running) return `<div class="rip-note">Finding covers\u2026 ${c.done} of ${c.total}</div>`;
  const done=c.total?`<div class="rip-note">${c.found?`Added ${c.found} cover${c.found>1?'s':''}.`:'No covers found.'}${c.total-c.found?` ${c.total-c.found} album${c.total-c.found>1?'s':''} still without one.`:''}</div>`:'';
  if(!missing) return done;
  return done+`<div class="d-actions"><button class="btn" id="rv-covers">Find missing covers (${missing})</button></div>`;
}
const topBar=(right)=>`<div class="topstrip"><button class="back" id="rv-back">${RIC.back}<span class="lbl">Back</span></button>${right||''}</div>`;

/* mode: 'plan' | 'ripping' | 'stopped' | 'result' */
function trackRows(list,mode,o={}){
  const p=o.progress||{};
  return list.map((t,i)=>{
    const n=i+1, sec=(t.sectors||0)/75;
    let cls='plan', state='';
    if(mode==='ripping'){cls=n<p.track?'done':n===p.track?'active':'pending';if(cls==='active')state=Math.floor(p.pct||0)+'%';}
    else if(mode==='stopped'){cls=n<o.stoppedAt?'done':'pending';}
    else if(mode==='result'){cls=o.bad===n?'done bad':'done';if(o.bad===n)state='not verified';}
    const ta=t.artist&&o.albumArtist&&t.artist!==o.albumArtist?`<div class="t-artist">${E(t.artist)}</div>`:'';
    const mark=cls==='done bad'?RIC.warn:cls==='done'?RIC.check:`<span class="num">${n}</span>`;
    return `<div class="track ${cls}" data-n="${n}"><div class="t-num">${mark}<span class="teq"><i></i><i></i><i></i></span></div>
      <div class="t-title">${E(t.title)}${ta}</div><div class="t-state">${state}</div><div class="t-dur">${sec?mmss(sec):''}</div>
      <div class="tbar"><i style="width:${cls==='active'?(p.pct||0):0}%"></i></div></div>`;
  }).join('');
}

function page(s){
  const kind=page_kind(s);
  if(kind==='lookup') return topBar()+`<div class="lookup">${glyph(null,true)}<h2>Looking up this disc</h2>
      <p>Reading the track layout and checking MusicBrainz.</p></div>`;

  if(kind==='error') return topBar()+`<div class="detail"><div class="d-cover"><div class="cover">${art('x',true)}</div>
      <div class="d-title">Can\u2019t rip this disc</div><div class="rip-note warn">${E(s.error)}</div>
      <div class="d-actions"><button class="btn primary" id="rv-retry">${RIC.retry}Try again</button><button class="btn" id="rv-eject">${RIC.eject}Eject</button></div></div>
      <div class="d-tracks"><div class="rip-head"><h3>What to try</h3></div>
      <div class="rip-note" style="padding:6px 8px">Wipe the disc from the centre outwards and try again. If another disc gives the same error, check the drive\u2019s USB cable and power.</div></div></div>`;

  if(kind==='stopped'){
    const rel=s.release;
    return topBar()+`<div class="detail"><div class="d-cover"><div class="cover">${art(rel?rel.id:'u',!rel)}${img(rel&&rel.cover)}</div>
      <div class="d-title">${E(rel?rel.title:'Unknown album')}</div><div class="d-sub">${E(rel?rel.artist:'Unknown Artist')}</div>
      <div class="rip-note">Stopped during track ${s.stopped_at||1}. Tracks finished before that are in the rip folder; ripping again replaces them.</div>
      <div class="d-actions"><button class="btn primary" id="rv-restart">${RIC.retry}Rip again</button><button class="btn" id="rv-eject">${RIC.eject}Eject</button></div></div>
      <div class="d-tracks"><div class="rip-head"><h3>Stopped</h3></div>
      ${trackRows(rel&&rel.tracklist&&rel.tracklist.length?rel.tracklist:lensList(s.disc&&s.disc.lens),'stopped',{stoppedAt:s.stopped_at,albumArtist:rel&&rel.artist})}</div></div>`;
  }

  if(kind==='matches'){
    const m=s.matches[UI.sel]||s.matches[0], many=s.matches.length>1;
    const facts=x=>`<dl class="facts"><div><dt>Released</dt><dd>${E(x.date||'\u2013')}</dd></div><div><dt>Country</dt><dd>${E(x.country||'\u2013')}</dd></div>
      <div><dt>Label</dt><dd>${E(x.label||'\u2013')}</dd></div><div><dt>Cat. no.</dt><dd>${E(x.catno||'\u2013')}</dd></div>
      <div><dt>Disc</dt><dd>${x.discs>1?`${x.disc||'?'} of ${x.discs}`:'1 of 1'}</dd></div></dl>`;
    const tl=m.tracklist&&m.tracklist.length?m.tracklist:lensList(s.disc&&s.disc.lens);
    return topBar()+`<div class="detail"><div class="d-cover"><div class="cover">${art(m.id)}${img(m.cover)}</div>
      <div class="d-title">${E(m.title)}</div><div class="d-sub">${E(m.artist)}<br>${m.tracks||tl.length} tracks \u00b7 ${E(m.format||'CD')}</div>
      ${m.cover_source==='album'?'<div class="rip-note">Cover from another pressing of this album.</div>':!m.cover?'<div class="rip-note">No cover art found for this album.</div>':''}
      <div class="d-actions"><button class="btn primary" id="rv-start">${RIC.rip}Rip</button><button class="btn" id="rv-eject">${RIC.eject}Eject</button></div></div>
      <div class="d-tracks"><div class="rip-head"><h3>${many?'Choose your pressing':'Match found'}</h3>
        <span class="hint${s.exact?'':' warn'}">${s.exact?(many?'All of these match this disc exactly':'Exact match for this disc'):'Matched by track lengths only \u2014 check the details'}</span></div>
      ${s.matches.map((x,i)=>`<button class="press" role="radio" aria-checked="${i===UI.sel}" data-i="${i}"><span class="radio"></span>
        <span><span class="pt">${E(x.title)}</span><div class="pd">${E(x.artist)}${x.disambiguation?' \u00b7 '+E(x.disambiguation):''}</div>${facts(x)}</span></button>`).join('')}
      <div class="rip-head" style="margin-top:22px"><h3>Tracks</h3>${many?`<span class="hint">${E(m.country||'')} ${E(m.catno||'')}</span>`:''}</div>
      ${trackRows(tl,'plan',{albumArtist:m.artist})}</div></div>`;
  }

  if(kind==='notfound'){
    const d=s.disc||{}, secs=(d.lens||[]).reduce((a,b)=>a+b,0)/75, stub=s.stub;
    return topBar()+`<div class="detail"><div class="d-cover"><div class="cover">${art('unknown',true)}</div>
      <div class="d-title">Not on MusicBrainz</div><div class="d-sub">${d.tracks||0} tracks \u00b7 ${mmss(secs)}${stub&&stub.title?`<br>Possibly ${E(stub.artist)} \u2013 ${E(stub.title)}`:''}</div>
      <div class="rip-note">It can still be ripped. Tracks are saved as Unknown Artist with numbered titles, ready to retag later.</div>
      <div class="d-actions"><button class="btn primary" id="rv-unknown">${RIC.rip}Rip anyway</button><button class="btn" id="rv-eject">${RIC.eject}Eject</button></div></div>
      <div class="d-tracks"><div class="rip-head"><h3>Tracks on this disc</h3></div>${trackRows(lensList(d.lens),'plan')}</div></div>`;
  }

  if(kind==='home'){
    const h=UI.hist;
    const when=t=>{const d=new Date(t*1000);return d.toLocaleDateString('en-GB',{day:'numeric',month:'short'});};
    const rows=h==null?'<div class="empty">Loading\u2026</div>':!h.length?'<div class="empty">Nothing ripped yet. Albums you rip on this player will be listed here.</div>'
      :h.map(x=>{const v=x.accurate===true?['ok',RIC.check,'Verified bit-perfect']:x.accurate===false?['bad',RIC.warn,'Not every track verified']:['na',RIC.dash,'Not in the AccurateRip database'];
        return `<div class="rr"><div class="rr-cov">${art(x.dir)}<img src="/rip/cover?dir=${encodeURIComponent(x.dir)}" alt="" loading="lazy" onerror="this.remove()"></div>
          <div style="min-width:0"><div class="rr-t">${E(x.title)}</div><div class="rr-a">${E(x.artist)} \u00b7 ${x.files} tracks</div></div>
          <div class="rr-w">${when(x.when)}</div><div class="rr-v ${v[0]}" title="${E(v[2])}${x.accuraterip?': '+E(x.accuraterip):''}">${v[1]}</div></div>`;}).join('');
    return topBar()+`<div class="detail"><div class="d-cover"><div class="cover cd-slot">${glyph(0)}</div>
      <div class="d-title">Insert a CD to rip it</div>
      <div class="rip-note">Discs are matched on MusicBrainz, ripped to FLAC and checked against AccurateRip. Rips are saved on this player.</div>
      <div class="d-actions"><button class="btn" id="rv-eject">${RIC.eject}Eject</button></div>${coverTool(s,h)}</div>
      <div class="d-tracks"><div class="rip-head"><h3>Recent rips</h3>${h&&h.length?`<span class="hint">${h.length} album${h.length>1?'s':''}</span>`:''}</div>${rows}</div></div>`;
  }

  // ripping or result: the arriving album
  const rel=s.release||null, res=liveResult(s), p=s.progress||{};
  const list=rel&&rel.tracklist&&rel.tracklist.length?rel.tracklist:lensList(s.disc&&s.disc.lens);
  const title=rel?rel.title:'Unknown album', who=rel?rel.artist:'Unknown Artist';
  let left;
  if(kind==='ripping'){
    left=`<div class="d-sub" id="rv-eta">${E(who)}<br>Track ${p.track||1} of ${p.of||list.length}${p.eta?' \u00b7 '+E(p.eta)+' left':''}</div>
      <div class="d-actions"><button class="btn${UI.armCancel?' confirm':''}" id="rv-cancel">${UI.armCancel?'Tap again to stop':'Stop rip'}</button></div>`;
  } else {
    const ok=res.accurate===true, bad=res.accurate===false;
    left=`<div class="d-sub">${E(who)}</div>
      <div class="verdict ${ok?'ok':bad?'bad':''}">${ok?RIC.check:bad?RIC.warn:RIC.rip}<div>
        <div>${ok?'Verified bit-perfect':bad?'Not every track could be verified':'Ripped, not verified'}</div>
        <div class="v2">${E(res.accuraterip||'No AccurateRip result in the log')}</div>
        ${bad?'<div class="v2">To replace a track, clean the disc and insert it again.</div>':''}</div></div>
      <div class="path">${res.files} FLAC files in ${hm(res.seconds||0)}<br>Saved to ${shortPath(res.dir)}</div>
      <div class="d-actions"><button class="btn primary" id="rv-done">Done</button></div>`;
  }
  const lst=list.length?list:[{title:'\u2026',sectors:0}];
  return topBar(`<span class="d-sub" style="margin:0">${kind==='ripping'?'Ripping to this player':s.state==='idle'?'Disc ejected':''}</span>`)+
    `<div class="detail"><div class="d-cover"><div class="cover">${art(rel?rel.id:'u',!rel)}${img(rel&&rel.cover)}
      <div class="cover-progress"><div class="rail"></div><div class="fill" id="rv-fill" style="width:${res?100:(p.overall||0)}%"></div></div></div>
      <div class="d-title">${E(title)}</div>${left}</div>
      <div class="d-tracks"><div class="rip-head"><h3>${kind==='ripping'?'Ripping':'Ripped'}</h3><span class="hint" id="rv-pct">${res?'':Math.floor(p.overall||0)+'% of disc'}</span></div>
      <div id="rv-list">${kind==='ripping'?trackRows(lst,'ripping',{progress:p,albumArtist:who}):trackRows(lst,'result',{albumArtist:who})}</div></div></div>`;
}

/* per-poll update while ripping: patch in place, no flicker */
function patch(s){
  if(s.state!=='ripping'||!s.progress) return;
  const p=s.progress;
  const f=$('rv-fill'); if(f) f.style.width=(p.overall||0)+'%';
  const pc=$('rv-pct'); if(pc) pc.textContent=Math.floor(p.overall||0)+'% of disc';
  const e=$('rv-eta'); if(e) e.innerHTML=`${E((s.release||{}).artist||'Unknown Artist')}<br>Track ${p.track} of ${p.of}${p.eta?' \u00b7 '+E(p.eta)+' left':''}`;
  document.querySelectorAll('#rv-list .track').forEach(row=>{
    const n=+row.dataset.n, want=n<p.track?'done':n===p.track?'active':'pending';
    if(!row.classList.contains(want)){
      row.classList.remove('done','active','pending','plan');row.classList.add(want);
      row.querySelector('.t-num').innerHTML=(want==='done'?RIC.check:`<span class="num">${n}</span>`)+'<span class="teq"><i></i><i></i><i></i></span>';
    }
    row.querySelector('.t-state').textContent=want==='active'?Math.floor(p.pct||0)+'%':'';
    row.querySelector('.tbar i').style.width=(want==='active'?(p.pct||0):0)+'%';
  });
  const act=document.querySelector('#rv-list .track.active');
  if(act&&act.dataset.n!==UI.lastActive){UI.lastActive=act.dataset.n;act.scrollIntoView({block:'center',behavior:'smooth'});}
}

function wire(s){
  const on=(id,fn)=>{const b=$(id);if(b)b.onclick=fn;};
  const act=async(path,body)=>{await call(path,body);await tick();};
  on('rv-back',closeRip);
  on('rv-eject',()=>act('eject',{}));
  on('rv-retry',()=>act('lookup',{}));
  on('rv-start',()=>{const m=s.matches[UI.sel]||s.matches[0];UI.sel=0;act('start',{release_id:m.id});});
  on('rv-unknown',()=>act('start',{unknown:true}));
  on('rv-restart',()=>act('start',s.release?{release_id:s.release.id}:{unknown:true}));
  on('rv-done',closeRip);
  on('rv-covers',()=>act('covers',{}));
  on('rv-cancel',async()=>{
    if(!UI.armCancel){UI.armCancel=true;render(UI.last,true);clearTimeout(UI.armTimer);
      UI.armTimer=setTimeout(()=>{UI.armCancel=false;render(UI.last,true);},3000);return;}
    clearTimeout(UI.armTimer);UI.armCancel=false;act('cancel',{});
  });
  document.querySelectorAll('#ripview .press').forEach(b=>b.onclick=()=>{UI.sel=+b.dataset.i;render(UI.last,true);});
}

async function tick(){
  const r=await call('status');
  if(!r.ok){ if(UI.present){UI.present=false;if(UI.open)closeRip();chip({state:'idle'});} return; }
  UI.present=true; render(r.j);
}
(async function loop(){ await tick(); setTimeout(loop,UI.present?1500:20000); })();
})();
</script>
<script>
/* ======================================================================
   Cadence Settings — Power (shut down, restart, restart Cadence) + System
   ====================================================================== */
(()=>{
const $=id=>document.getElementById(id);
const E=s=>String(s??'').replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));
const SIC={
 gear:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="3.2"/><path d="M19.4 15a1.7 1.7 0 0 0 .34 1.87l.06.06a2 2 0 1 1-2.83 2.83l-.06-.06a1.7 1.7 0 0 0-1.87-.34 1.7 1.7 0 0 0-1.03 1.56V21a2 2 0 1 1-4 0v-.09a1.7 1.7 0 0 0-1.11-1.56 1.7 1.7 0 0 0-1.87.34l-.06.06a2 2 0 1 1-2.83-2.83l.06-.06a1.7 1.7 0 0 0 .34-1.87 1.7 1.7 0 0 0-1.56-1.03H3a2 2 0 1 1 0-4h.09a1.7 1.7 0 0 0 1.56-1.11 1.7 1.7 0 0 0-.34-1.87l-.06-.06a2 2 0 1 1 2.83-2.83l.06.06a1.7 1.7 0 0 0 1.87.34H9a1.7 1.7 0 0 0 1.03-1.56V3a2 2 0 1 1 4 0v.09a1.7 1.7 0 0 0 1.03 1.56 1.7 1.7 0 0 0 1.87-.34l.06-.06a2 2 0 1 1 2.83 2.83l-.06.06a1.7 1.7 0 0 0-.34 1.87V9a1.7 1.7 0 0 0 1.56 1.03H21a2 2 0 1 1 0 4h-.09a1.7 1.7 0 0 0-1.56 1.03z"/></svg>',
 back:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"><path d="M15 5l-7 7 7 7"/></svg>',
 app:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M20 12a8 8 0 1 1-2.35-5.65"/><polyline points="20 4 20 9 15 9"/></svg>',
 reboot:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 12a9 9 0 0 1 15.3-6.4L21 8"/><polyline points="21 3 21 8 16 8"/><path d="M21 12a9 9 0 0 1-15.3 6.4L3 16"/><polyline points="3 21 3 16 8 16"/></svg>',
 power:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M12 3v9"/><path d="M6.3 6.3a8 8 0 1 0 11.4 0"/></svg>'
};
const ACTIONS=[
  {id:'restart-app',icon:'app',label:'Restart Cadence',sub:'App only',armed:'Tap again to restart Cadence'},
  {id:'reboot',icon:'reboot',label:'Restart',sub:'Whole player',armed:'Tap again to restart'},
  {id:'shutdown',icon:'power',label:'Shut down',sub:'',armed:'Tap again to shut down'},
];
const S={open:false,info:null,arm:null,armT:null,note:null,ripBlock:false,busy:false,timer:null};

/* ---- mount: gear at the right of the header, view + power screen on the body ---- */
(function mount(){
  let wrap=document.querySelector('.bar .bar-right');
  const st=$('status');
  if(!wrap&&st){wrap=document.createElement('div');wrap.className='bar-right';st.parentNode.insertBefore(wrap,st);wrap.appendChild(st);}
  if(!wrap||$('gearbtn')) return;
  const g=document.createElement('button'); g.className='gearbtn'; g.id='gearbtn'; g.type='button';
  g.setAttribute('aria-label','Settings'); g.title='Settings'; g.innerHTML=SIC.gear; g.onclick=openSet;
  wrap.appendChild(g);
  const v=document.createElement('div'); v.className='avd rip setv'; v.id='setview'; v.hidden=true; document.body.appendChild(v);
  const pv=document.createElement('div'); pv.className='powerv'; pv.id='powerv'; pv.hidden=true; document.body.appendChild(pv);
})();

function openSet(){S.open=true;S.arm=null;S.note=null;S.ripBlock=false;const v=$('setview');v.hidden=false;v.innerHTML='';render();load();
  clearInterval(S.timer);S.timer=setInterval(load,5000);}
function closeSet(){S.open=false;$('setview').hidden=true;clearInterval(S.timer);clearTimeout(S.armT);S.arm=null;}
async function load(){
  try{const r=await fetch('/sys/info',{cache:'no-store'}); if(r.ok) S.info=await r.json();}catch(e){}
  await btLoad();
  if(S.open) refresh();
}
/* ---- Bluetooth add-on: send this player's sound to a Bluetooth speaker or radio ---- */
const BIC={
 speaker:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><rect x="5" y="2.5" width="14" height="19" rx="3"/><circle cx="12" cy="14.5" r="3.5"/><circle cx="12" cy="7" r="1"/></svg>',
 phones:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><path d="M4 15v-3a8 8 0 0 1 16 0v3"/><rect x="3" y="14" width="4.5" height="7" rx="1.6"/><rect x="16.5" y="14" width="4.5" height="7" rx="1.6"/></svg>',
 radio:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><rect x="2.5" y="8" width="19" height="13" rx="2.5"/><path d="M7 8l9-5"/><circle cx="8" cy="14.5" r="3"/><path d="M14 12.5h4M14 16.5h4"/></svg>',
 dac:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><rect x="2.5" y="7" width="19" height="10" rx="2"/><circle cx="7" cy="12" r="1.6"/><path d="M12 10.5h6M12 13.5h4"/></svg>',
 other:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><path d="M7 7l10 10-5 5V2l5 5L7 17"/></svg>'};
const btIcon=d=>{ const i=String(d.icon||''), n=String(d.name||'').toLowerCase();
  if(/radio|pure|roberts|evoke|elan|siesta|dab/.test(n)) return BIC.radio; if(/headphone|headset/.test(i)||/headphone|buds|wh-|wf-/.test(n)) return BIC.phones;
  if(/audio|speaker/.test(i)||d.audio!==false) return BIC.speaker; return BIC.other; };   // odd types (a speaker calling itself a keyboard): speaker
async function btLoad(){
  try{ const r=await fetch('/bt',{cache:'no-store'}); if(r.ok) S.bt=await r.json(); }catch(e){}
  clearTimeout(S.btT); const b=S.bt||{};                         // follow a pairing or a search more closely
  if(S.open&&b.installed!==false&&((b.job&&b.job.op)||b.discovering)) S.btT=setTimeout(()=>btLoad().then(()=>{ if(S.open) refresh(); }),1500);
}
function btPanel(b){
  if(!b||b.installed===false) return '';
  const pw=!!b.powered, job=b.job||null, busy=!!(job&&job.op);
  let h=`<div class="rip-head bt-head"><h3>Bluetooth</h3><div class="sv-seg"><button data-btp="off" aria-pressed="${!pw}"${busy?' disabled':''}>Off</button><button data-btp="on" aria-pressed="${pw}"${busy?' disabled':''}>On</button></div></div>`;
  if(b.error) return h+`<div class="bt-msg warn">${E(b.error)}</div>`;
  const devs=b.devices||[], paired=devs.filter(d=>d.paired), found=devs.filter(d=>!d.paired&&d.name);
  const out=b.output||'dac', toBt=out!=='dac';
  // where the sound goes
  h+=`<div class="bt-sec">Sound goes to</div><div class="bt-out"><button data-btout="dac" aria-pressed="${!toBt}"${busy?' disabled':''}>${BIC.dac}${E(b.dac_name||'This player\u2019s DAC')}</button>`;
  paired.filter(d=>d.audio!==false&&!d.room).forEach(d=>{ h+=`<button data-btout="${E(d.mac)}" aria-pressed="${toBt&&out.toUpperCase()===d.mac.toUpperCase()}"${busy||!pw?' disabled':''}>${btIcon(d)}${E(d.name||d.mac)}</button>`; });
  h+='</div>';
  if(toBt){ const d=paired.find(x=>x.mac.toUpperCase()===out.toUpperCase());
    if(d&&!d.connected) h+=`<div class="bt-msg warn">${E(d.name||'The speaker')} isn\u2019t connected. Switch it on (and to its Bluetooth input): Cadence keeps trying every 10 seconds.</div>`; }
  if(!pw) return h+'<div class="bt-msg">Bluetooth is off. Turn it on to use a speaker or radio.</div>'+btJob(job);
  // paired devices
  const doing=(d,op)=>busy&&job.mac&&job.mac.toUpperCase()===d.mac.toUpperCase()&&job.op===op;
  h+='<div class="bt-sec">My devices</div>';
  if(paired.length) h+='<div class="bt-none" style="padding-top:0">Connect plays Cadence here. Make a room gives the device its own player in LMS: pick it in Rooms, or link it with another room to play in sync.'+(b.multi?'':' One Bluetooth device plays at a time.')+'</div>';
  if(!paired.length) h+='<div class="bt-none">None yet. Put your speaker or radio into pairing mode, then search below.</div>';
  else h+='';
  const multi=!!b.multi, room=multi?null:paired.find(x=>x.room);   // one Bluetooth device at a time (the add-on says multi: false)
  paired.forEach(d=>{ const isOut=toBt&&out.toUpperCase()===d.mac.toUpperCase();      // the main player's device, or a room of its own
    const st=doing(d,'connect')?'Connecting\u2026':doing(d,'disconnect')?'Disconnecting\u2026':doing(d,'forget')?'Forgetting\u2026'
      :doing(d,'room-on')?'Making it a room\u2026':doing(d,'room-off')?'Stopping the room\u2026'
      :d.room?(d.paused?`Own room \u201c${E(d.room_name||d.name)}\u201d \u00b7 paused while Cadence plays on Bluetooth`
        :d.connected?`Own room \u201c${E(d.room_name||d.name)}\u201d \u00b7 connected`:`Own room \u201c${E(d.room_name||d.name)}\u201d \u00b7 off \u2014 reconnects when it\u2019s back`)
      :isOut?(d.connected?'Connected \u00b7 playing here':'Waiting for it to switch on\u2026')
      :room&&!room.paused?`Paired \u00b7 using it takes over from the \u201c${E(room.room_name||room.name)}\u201d room`:'Paired';
    const dis=busy?' disabled':'';
    h+=`<div class="bt-dev${(isOut||d.room)&&d.connected?' on':''}"><div class="ic">${btIcon(d)}</div><div style="min-width:0"><div class="nm">${E(d.name||d.mac)}</div><div class="st">${st}</div></div>
      <div class="acts">${(d.room||isOut)&&!d.connected&&!d.paused?`<button class="btn" data-btop="link" data-mac="${E(d.mac)}"${dis}>${doing(d,'link')?'Connecting\u2026':'Reconnect'}</button>`:''}${d.room?`<button class="btn" data-btop="room-off" data-mac="${E(d.mac)}"${dis}>Stop room</button>`
        :`${isOut||d.connected?`<button class="btn" data-btop="disconnect" data-mac="${E(d.mac)}"${dis}>Disconnect</button>`:`<button class="btn" data-btop="connect" data-mac="${E(d.mac)}"${dis}>Connect</button>`}
        ${isOut||(!multi&&toBt)?'':`<button class="btn" data-btop="room-on" data-mac="${E(d.mac)}"${dis}>Make a room</button>`}`}
      <button class="btn${S.btArm===d.mac?' confirm':''}" data-btop="forget" data-mac="${E(d.mac)}"${busy?' disabled':''}>${S.btArm===d.mac?'Tap again to forget':'Forget'}</button></div></div>`; });
  // search
  const scanning=b.discovering||(busy&&job.op==='scan');
  h+=`<div class="bt-sec">Add a device</div><div class="bt-scan"><button class="btn" data-btop="scan"${busy||scanning?' disabled':''}>${scanning?'Searching\u2026':'Search'}</button>
    <span class="h">${scanning?'Looking for 15 seconds\u2026':'Put the speaker or radio into pairing mode first.'}</span></div>`;
  found.forEach(d=>{ const p=doing(d,'pair');
    h+=`<div class="bt-dev"><div class="ic">${btIcon(d)}</div><div style="min-width:0"><div class="nm">${E(d.name)}</div><div class="st">${p?'Pairing\u2026 (up to 30 seconds)':'Found nearby'}</div></div>
      <div class="acts"><button class="btn" data-btop="pair" data-mac="${E(d.mac)}"${busy?' disabled':''}>Pair</button></div></div>`; });
  if(!found.length&&!scanning&&b.searched) h+='<div class="bt-none">Nothing new found. Is it in pairing mode?</div>';
  return h+btJob(job);
}
function btJob(job){
  if(!job||job.op||!job.done) return '';
  const what={link:'Connected','room-on':'Room ready: it\u2019s in Rooms now','room-off':'Room stopped',pair:'Paired',connect:'Connected',disconnect:'Disconnected',forget:'Forgotten',output:'Sound switched','power-on':'Bluetooth on','power-off':'Bluetooth off',scan:'Search finished'}[job.done]||'Done';
  return job.ok?`<div class="bt-msg">${what}.</div>`:`<div class="bt-msg warn">That didn\u2019t work${job.msg?': '+E(job.msg):'.'}</div>`;
}
async function btDo(op,mac){
  try{ await fetch('/bt',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({op,mac})}); }catch(e){}
  if(op==='scan'&&S.bt) S.bt.searched=true;
  await btLoad(); if(S.open) refresh();
}
function wireBt(){
  const el=$('sv-bt'); if(!el||el._w) return; el._w=1;
  el.addEventListener('click',e=>{ const b=e.target.closest('button'); if(!b||b.disabled) return;
    if(b.dataset.btp) return btDo(b.dataset.btp==='on'?'power-on':'power-off');
    if(b.dataset.btout){ if(b.getAttribute('aria-pressed')==='true') return; return btDo('output',b.dataset.btout); }
    if(b.dataset.btop==='forget'&&S.btArm!==b.dataset.mac){                 // like the power buttons: a second tap confirms
      S.btArm=b.dataset.mac; clearTimeout(S.btArmT); S.btArmT=setTimeout(()=>{ S.btArm=null; if(S.open) refresh(); },3000); return refresh(); }
    if(b.dataset.btop==='forget'){ S.btArm=null; clearTimeout(S.btArmT); }
    if(b.dataset.btop) return btDo(b.dataset.btop,b.dataset.mac||''); });
}
/* periodic refresh: update only what changed, never the scroll position */
function refresh(){
  const sys=$('sv-sys'); if(!sys) return render();
  const h=system(S.info); if(h!==S.lastSys){ sys.innerHTML=h; S.lastSys=h; }
  const bt=$('sv-bt'); if(bt){ const bh=btPanel(S.bt); if(bh!==S.lastBt){ bt.innerHTML=bh; S.lastBt=bh; } }
  const pow=$('sv-pow');                       // e.g. power buttons becoming view-only on a phone
  if(pow&&!S.arm&&!S.busy){ const ph=power(); if(ph!==S.lastPow){ pow.innerHTML=ph; S.lastPow=ph; wirePower(); } }
  const dsp=$('sv-disp'); if(dsp){ const dh=display(); if(dh!==dsp._h){ dsp.innerHTML=dh; dsp._h=dh; wireDisplay(); } }   // e.g. once we know this is the player's own screen
}
function wirePower(){
  const v=$('setview');
  v.querySelectorAll('[data-act]').forEach(b=>b.onclick=()=>press(b.dataset.act));
  v.querySelectorAll('[data-force]').forEach(b=>b.onclick=()=>run(b.dataset.force,true));
}

/* ---- formatting ---- */
const gb=b=>b==null?'\u2013':(b/1e9>=100?Math.round(b/1e9):(b/1e9).toFixed(1))+' GB';
function uptime(s){ if(s==null) return '\u2013'; const d=Math.floor(s/86400),h=Math.floor(s%86400/3600),m=Math.floor(s%3600/60);
  return d?`${d} day${d>1?'s':''} ${h} h`:h?`${h} h ${m} min`:`${m} min`; }
const num=n=>n==null?null:Number(n).toLocaleString('en-GB');
function bar(d){ if(!d||!d.total) return ''; const pc=Math.round(100*(d.total-d.free)/d.total);   // matches the 'free of' text
  return `<div class="sv-bar"><i class="${pc>=90?'full':''}" style="width:${pc}%"></i></div>`; }
const row=(k,v,cls='')=>`<div class="sv-row"><div class="k">${k}</div><div class="v ${cls}">${v}</div></div>`;
const dot=(state)=>`<span class="sv-dot ${state}"></span>`;

function system(i){
  if(!i) return '<div class="sv-group">Loading\u2026</div>';
  const L=i.lms||{}, P=i.player||{}, R=i.ripper||{};
  let h='<div class="sv-group">Network</div>'+row('Name',E(i.hostname))+row('IP address',E((i.ips||[]).join(', ')||'\u2013'));
  h+='<div class="sv-group">Library server</div>'+row('Address',E(String(L.url||'').replace(/^https?:\/\//,'')));
  h+=L.ok?row('Status',dot('on')+'Connected'+(L.version?` \u00b7 Lyrion ${E(L.version)}`:''))
         :row('Status',dot('bad')+'Can\u2019t reach the server','warn');
  if(L.ok&&L.albums!=null) h+=row('Library',`${num(L.albums)} albums \u00b7 ${num(L.tracks)} tracks`);
  h+='<div class="sv-group">This player</div>';
  if(!P.mac) h+=row('Status',dot('bad')+'No local player set up','warn');
  else h+=row('Name',E(P.name||'\u2013'))+row('Player ID',E(P.mac))
        +(P.connected===null?'':row('Status',P.connected?dot('on')+'Connected to the server':dot('bad')+'Not connected',P.connected?'':'warn'));
  if(R.installed){
    const st=R.running?(R.state==='ripping'?'Ripping a CD':R.state==='idle'?'Ready':({lookup:'Reading a disc',matches:'Disc waiting to rip',notfound:'Unknown disc in the drive',stopped:'Rip stopped',error:'Needs attention',done:'Rip finished'}[R.state]||'Running')):'Not running';
    h+='<div class="sv-group">CD ripper</div>'+row('Status',(R.running?dot(R.state==='error'?'bad':'on'):dot('bad'))+st,R.running?'':'warn');
    if(R.dir) h+=row('Rip folder',E(R.dir));
  }
  h+='<div class="sv-group">Storage</div>';
  const d=i.disk; h+=row('System disk',d?`${gb(d.free)} free of ${gb(d.total)}${bar(d)}`:'\u2013');
  if(R.disk&&(!d||R.disk.dev!==d.dev)) h+=row('Rip drive',`${gb(R.disk.free)} free of ${gb(R.disk.total)}${bar(R.disk)}`);
  h+='<div class="sv-group">Hardware</div>'+row('Model',E(i.model||'\u2013'));
  if(i.temp!=null) h+=row('Temperature',`${i.temp.toFixed(1)} \u00b0C`,i.temp>=80?'warn':'');
  const m=i.memory||{}; if(m.total) h+=row('Memory',`${gb(m.total-m.available)} used of ${gb(m.total)}`);
  h+=row('Running for',uptime(i.uptime))+row('System',E([i.os,i.kernel].filter(Boolean).join(' \u00b7 ')));
  return h;
}

try{ localStorage.removeItem('cadence.fps'); }catch(e){}   // the old test frame counter's setting
function display(){
  let cur='m'; try{ cur=localStorage.getItem('cadence.cover')||'m'; }catch(e){}
  const b=(v,l)=>`<button data-cover="${v}" aria-pressed="${cur===v}">${l}</button>`;
  let ac='amber'; try{ ac=localStorage.getItem('cadence.accent')||'amber'; }catch(e){}
  const sw=(v,l,c)=>`<button data-accent="${v}" aria-pressed="${ac===v}"><i style="background:${c}"></i>${l}</button>`;
  let h=`<div class="sv-disp"><span class="k">Accent colour</span><div class="sv-seg sv-sw">${sw('amber','Amber','#e6a94b')}${sw('blue','Blue','#0099ff')}${sw('red','Red','#ff4d4d')}${sw('green','Green','#36d17a')}</div>
    <span class="h">Buttons, highlights and the progress bar. Remembered on this screen.</span></div>
    <div class="sv-disp"><span class="k">Cover size</span><div class="sv-seg">${b('s','Small')}${b('m','Medium')}${b('l','Large')}</div>
    <span class="h">Every cover in Cadence. Remembered on this screen.</span></div>`;
  if(S.info&&S.info.local===true){ const m=ssMinutes(), o=(v,l)=>`<button data-ss="${v}" aria-pressed="${m===v}">${l}</button>`;
    h+=`<div class="sv-disp"><span class="k">Screensaver</span><div class="sv-seg">${o(0,'Off')}${o(5,'5 min')}${o(10,'10 min')}${o(30,'30 min')}</div>
      <span class="h">A clock over a slow lava lamp, after this long with no music playing.</span></div>`; }
  if(bpOK()){ const nm=esc(bpName());
    h+=`<div class="sv-disp"><span class="k">Play on this device</span><div class="sv-seg"><button data-bp="0" aria-pressed="${!BPL.on}">Off</button><button data-bp="1" aria-pressed="${BPL.on}">On</button></div>
      <span class="h">This device joins LMS as a room of its own: pick it in Rooms, or link it with another room to play in sync.</span>
      <span class="k">Name in LMS</span><input id="sv-bpname" class="sv-in" maxlength="40" value="${nm}">
      <span class="h">If it sounds early or late next to another room (a TV or soundbar adds its own delay), set its Player Audio Delay in LMS: Settings › Player › Audio.</span>
      <span class="h" id="sv-bpstat"></span></div>`; }
  return h;
}
function wireDisplay(){
  document.querySelectorAll('#sv-disp [data-accent]').forEach(btn=>btn.onclick=()=>{ const v=btn.dataset.accent;
    document.documentElement.dataset.accent=v; try{ localStorage.setItem('cadence.accent',v); }catch(e){}
    document.querySelectorAll('#sv-disp [data-accent]').forEach(x=>x.setAttribute('aria-pressed',x===btn)); });
  document.querySelectorAll('#sv-disp [data-cover]').forEach(btn=>btn.onclick=()=>{ const v=btn.dataset.cover;
    document.documentElement.dataset.cover=v; try{ localStorage.setItem('cadence.cover',v); }catch(e){}
    document.querySelectorAll('#sv-disp [data-cover]').forEach(x=>x.setAttribute('aria-pressed',x===btn));
    window.dispatchEvent(new Event('resize'));                                   // let the A-Z strip re-measure
  });
  document.querySelectorAll('#sv-disp [data-ss]').forEach(btn=>btn.onclick=()=>{ try{ localStorage.setItem('cadence.ss',btn.dataset.ss); }catch(e){}
    SS.lastAct=Date.now(); document.querySelectorAll('#sv-disp [data-ss]').forEach(x=>x.setAttribute('aria-pressed',x===btn)); });
  const bst=()=>{ const el=document.getElementById('sv-bpstat'); if(!el) return;
    if(!BPL.on){ el.textContent='Status: off'; return; }
    const late=Math.round(BPL.err), ok=Math.abs(late)<=5;
    el.textContent='Status: '+(BPL.status||'connecting…')+(BPL.off!=null?' · '+(ok?'on time':(late>0?late+' ms late':(-late)+' ms early'))
      +' · clock check '+Math.round(BPL.rtt)+' ms'+(BPL.gaps?' · dropouts '+BPL.gaps:''):''); };
  bst(); document.removeEventListener('bp-change',window._bpUI||(()=>{})); window._bpUI=()=>{ bst();
    document.querySelectorAll('#sv-disp [data-bp]').forEach(x=>x.setAttribute('aria-pressed',(x.dataset.bp==='1')===BPL.on)); };
  document.addEventListener('bp-change',window._bpUI);
  document.querySelectorAll('#sv-disp [data-bp]').forEach(btn=>btn.onclick=()=>{ btn.dataset.bp==='1'?bpStart():bpStop(); });
  const bn=document.getElementById('sv-bpname');
  if(bn) bn.onchange=()=>{ const v=bn.value.trim().slice(0,40); try{ localStorage.setItem('cadence.bpname',v); }catch(e){}
    if(BPL.on){ const here=PLAYER===bpMac(); bpStop(); bpStart().then(()=>{ if(here) setRoom(bpMac()); }); } bst(); }; }

function power(){
  const i=S.info, remote=i&&i.local===false;
  const btns=ACTIONS.map(a=>{
    const armed=S.arm===a.id;
    return `<button class="btn${armed?' confirm':''}" data-act="${a.id}"${remote||S.busy?' disabled':''}>${SIC[a.icon]}
      <span>${armed?a.armed:a.label}</span>${!armed&&a.sub?`<span class="sub">${a.sub}</span>`:''}</button>`;
  }).join('');
  let note='';
  if(remote) note='<div class="rip-note">Power controls work on the player\u2019s own screen.</div>';
  else if(S.ripBlock) note=`<div class="rip-note warn">${E(S.note)}</div>
      <div class="sv-power"><button class="btn confirm" data-force="${S.ripBlock}">Stop the rip and ${S.ripBlock==='shutdown'?'shut down':'restart'}</button></div>`;
  else if(S.note) note=`<div class="rip-note warn">${E(S.note)}</div>`;
  return `<div class="sv-power">${btns}</div>${note}`;
}

function render(){
  const v=$('setview'); if(!v) return;
  // a full rebuild (after a button press) keeps every scroll position too
  const keep=['.detail','.d-cover','.d-tracks'].map(sel=>{const e=v.querySelector(sel);return e?e.scrollTop:0;});
  S.lastSys=system(S.info); S.lastPow=power();
  v.innerHTML=`<div class="topstrip"><button class="back" id="sv-back">${SIC.back}<span class="lbl">Back</span></button>
      <span class="d-sub" style="margin:0">Cadence ${E((S.info||{}).version||'')}</span></div>
    <div class="detail"><div class="d-cover"><div class="d-title">Settings</div><div class="sv-group" style="padding-left:0">Power</div><div id="sv-pow">${S.lastPow}</div>
      <div class="sv-group" style="padding-left:0">Display</div><div id="sv-disp">${display()}</div></div>
    <div class="d-tracks"><div id="sv-bt">${S.lastBt=btPanel(S.bt)}</div><div class="rip-head"><h3>System</h3></div><div id="sv-sys">${S.lastSys}</div></div></div>`;
  ['.detail','.d-cover','.d-tracks'].forEach((sel,i)=>{const e=v.querySelector(sel);if(e)e.scrollTop=keep[i];});
  $('sv-back').onclick=closeSet;
  wirePower(); wireDisplay(); wireBt();
}

function press(id){
  if(S.arm!==id){ S.arm=id;S.note=null;S.ripBlock=false;render();clearTimeout(S.armT);
    S.armT=setTimeout(()=>{S.arm=null;if(S.open)render();},3000); return; }
  clearTimeout(S.armT); S.arm=null; run(id,false);
}

async function run(id,force){
  S.busy=true; render();
  let r,j={};
  try{ r=await fetch('/sys/power',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({action:id,force})});
       j=await r.json().catch(()=>({})); }catch(e){ r=null; }
  S.busy=false;
  if(r&&r.status===202) return powerScreen(id);
  S.ripBlock=(r&&r.status===409)?id:false;
  S.note=j.message||'That didn\u2019t work. Try again.';
  render();
}

/* ---- the screen shown while the player powers down / restarts ---- */
function powerScreen(id){
  closeSet();
  const pv=$('powerv'), pi5=/Pi 5/.test((S.info||{}).model||'');
  const show=(h2,p,spin)=>{pv.className='powerv'+(spin?' spin':'');pv.innerHTML=`${spin?SIC.reboot:SIC.power}<h2>${h2}</h2><p>${p}</p>`;pv.hidden=false;};
  if(id==='shutdown'){
    show('Shutting down','Please wait\u2026',true);
    setTimeout(()=>show('Safe to switch off','Once the green light on the Raspberry Pi has stopped flashing. '+
      (pi5?'To switch it back on, press its power button.':'To switch it back on, unplug the power and plug it back in.'),false),12000);
    return;
  }
  if(id==='reboot'){ show('Restarting','Cadence will be back in about a minute.',true); return; }
  show('Restarting Cadence','This takes a few seconds.',true);
  const t0=Date.now(); let wentDown=false;
  (async function wait(){
    try{ const r=await fetch('/sys/info',{cache:'no-store'}); if(r.ok&&(wentDown||Date.now()-t0>4000)) return location.reload(); }
    catch(e){ wentDown=true; }
    if(Date.now()-t0>60000){ pv.innerHTML=`${SIC.power}<h2>Taking longer than expected</h2><p>Cadence hasn\u2019t come back yet.</p>
      <button class="btn primary" onclick="location.reload()">Try again</button>`; pv.className='powerv'; return; }
    setTimeout(wait,1000);
  })();
}
})();
</script>
<script>
/* ======================================================================
   Full-screen now playing: Cover / Meters / Info, a queue panel, live meters.
   Built on the player's own state (curMode, npElapsed, curVol...) and commands.
   ====================================================================== */
(()=>{
const $=id=>document.getElementById(id);
const E=s=>String(s??'').replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));
const mmss=s=>{s=Math.max(0,Math.floor(+s||0));return `${Math.floor(s/60)}:${String(s%60).padStart(2,'0')}`;};
const store={get(k,d){try{const v=localStorage.getItem('nf.'+k);return v==null?d:v;}catch(e){return d;}},set(k,v){try{localStorage.setItem('nf.'+k,v);}catch(e){}}};
const NIC={
 list:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M4 6h11M4 12h11M4 18h7"/><path d="M16 15.5v6l4.5-3z" fill="currentColor"/></svg>',
 bin:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M4 7h16M10 11v6M14 11v6M6 7l1 12a2 2 0 0 0 2 2h6a2 2 0 0 0 2-2l1-12M9 7V4h6v3"/></svg>',
 close:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><path d="M6 6l12 12M18 6 6 18"/></svg>',
 disc:'<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.4"><circle cx="12" cy="12" r="9"/><circle cx="12" cy="12" r="2.6"/></svg>'
};
const FMT={flc:'FLAC',alc:'ALAC',wav:'WAV',aif:'AIFF',dsf:'DSD',dff:'DSD',mp3:'MP3',aac:'AAC',mp4:'AAC',ogg:'Ogg Vorbis',ops:'Opus',wma:'WMA'};
/* Meters match JiveLite-Vis exactly (worked out from piCorePlayer screenshots with the Cadence test tones):
   level = mean power of the last 2048 samples, looked up in JiveLite's RMS_MAP, scaled to the meter's frames;
   the needle jumps up instantly and falls back at RTZP seconds from full scale to rest. */
const RTZP=1;          // JiveLite "Frames VU Meter RTZ from Peak" (framesVU_RTZP on your piCorePlayer = 1)
const RMS_MAP=[0,2,5,7,10,21,33,45,57,82,108,133,159,200,242,284,326,387,448,509,570,652,735,817,900,1005,1111,1217,1323,1454,
               1585,1716,1847,2005,2163,2321,2480,2666,2853,3040,3227,3414,3601,3788,3975,4162,4349,4536,4755,5000];
function jlFrame(rms,fc){ const S=16384*Math.pow(10,rms/10); let i0=0;
  for(let i=RMS_MAP.length-1;i>=0;i--){ if(S>RMS_MAP[i]){ i0=i; break; } }
  return Math.min(Math.floor(i0*fc/RMS_MAP.length),fc-1); }
const VU0=-9;          // JiveLite puts 0 VU at -9 dBFS RMS (frame 32 of 49): where a -6 dBFS peak tone sits
const vuFrac=vu=>jlFrame(VU0+vu,49)/48;   // where each VU mark belongs on an equal-step 49-frame arc
/* ======================================================================
   Kiosk looks from spectrum-helper.sh, hosted inside Cadence.
   The drawing code is the addon's own, unchanged. Instead of a Web Audio
   pipeline it is fed from Cadence's level stream:
   - spectrum looks read stand-in analysers that follow the Web Audio
     AnalyserNode recipe exactly (Blackman window, FFT, |X|/N, smoothing,
     dB, 0-255 between min/max dB);
   - meters and ladders read Cadence's JiveLite-matched levels.
   ====================================================================== */
const KV=(function(){
  var FEED={run:false,rate:44100,ver:0};
  var LEV={L:0,R:0,pL:0,pR:0};               // 0..1, set by Cadence each frame
  var VUFRAC=function(vu){ return vuFrac(vu); };
  var canvas={width:0,height:0}, ctx2d=null;
  var FULLVIEW=false;                        // true when drawing for the full Meters view (not Mini Meters)
  var SEPK=1;                                // Cadence: how far apart the meter pair sits (1 = original 27% / 73%)
  var SPREAD={ lgauge:[0.32,0.38,1.12], ldial:[0.34,0.42,1.26], lstudio2:[0.34,0.42,1.26], lchrono:[0.34,0.42,1.26], levpulse:[0.34,0.42,1.26] };

  /* ---- a stand-in AnalyserNode (Web Audio spec recipe) ---- */
  var FFTT={};
  function tables(N){
    if(FFTT[N]) return FFTT[N];
    var bits=Math.round(Math.log2(N)), rev=new Uint32Array(N), win=new Float32Array(N), cos=new Float32Array(N/2), sin=new Float32Array(N/2);
    for(var i=0;i<N;i++){ var r=0,x=i; for(var b=0;b<bits;b++){ r=(r<<1)|(x&1); x>>=1; } rev[i]=r;
      win[i]=0.42-0.5*Math.cos(2*Math.PI*i/N)+0.08*Math.cos(4*Math.PI*i/N); }          // Blackman, alpha 0.16
    for(var k=0;k<N/2;k++){ cos[k]=Math.cos(-2*Math.PI*k/N); sin[k]=Math.sin(-2*Math.PI*k/N); }
    return FFTT[N]={rev:rev,win:win,cos:cos,sin:sin,re:new Float32Array(N),im:new Float32Array(N)};
  }
  function Fake(N,tau){ this.fftSize=N; this.frequencyBinCount=N/2; this.smoothingTimeConstant=tau; this.minDecibels=-90; this.maxDecibels=-10;
    this.td=new Float32Array(N); this.mag=new Float32Array(N/2); this.seen=-1; }
  Fake.prototype.feed=function(src,off){ var N=this.fftSize, n=src.length; for(var i=0;i<N;i++){ var j=n-N+i; this.td[i]=j>=0?src[j]:0; } };
  Fake.prototype.compute=function(){
    if(this.seen===FEED.ver) return; this.seen=FEED.ver;
    var N=this.fftSize, T=tables(N), re=T.re, im=T.im, i, j;
    for(i=0;i<N;i++){ j=T.rev[i]; re[j]=this.td[i]*T.win[i]; im[j]=0; }
    for(var size=2;size<=N;size<<=1){ var half=size>>1, step=N/size;
      for(var k=0;k<half;k++){ var c=T.cos[k*step], s=T.sin[k*step];
        for(i=k;i<N;i+=size){ j=i+half; var tr=c*re[j]-s*im[j], ti=c*im[j]+s*re[j]; re[j]=re[i]-tr; im[j]=im[i]-ti; re[i]+=tr; im[i]+=ti; } } }
    var tau=this.smoothingTimeConstant;
    for(k=0;k<N/2;k++){ var m=Math.sqrt(re[k]*re[k]+im[k]*im[k])/N; this.mag[k]=tau*this.mag[k]+(1-tau)*m; }
  };
  Fake.prototype.getByteFrequencyData=function(out){
    this.compute(); var lo=this.minDecibels, sc=255/(this.maxDecibels-lo), n=Math.min(out.length,this.frequencyBinCount);
    for(var k=0;k<n;k++){ var db=this.mag[k]>0?20*Math.log10(this.mag[k]):-1e9, v=Math.floor(sc*(db-lo)); out[k]=v<0?0:v>255?255:v; }
  };
  Fake.prototype.getByteTimeDomainData=function(out){
    var n=Math.min(out.length,this.fftSize), o=this.fftSize-n;
    for(var i=0;i<n;i++){ var v=Math.floor(128*(1+this.td[o+i])); out[i]=v<0?0:v>255?255:v; }
  };

  /* ---- the addon's own helpers and state ---- */
  function cfg()    { return window.SPECTRUM_ADDON || {}; }
  function svcUrl(p){ return "http://127.0.0.1:" + (cfg().analysisPort || 2026) + p; }

  var BARS = 64;
  // ── Motion / smoothing controls ──────────────────────────────────────
  //  AVG_FRAMES : light frame-averaging for the spectrum bars (1 = off).
  //  METER_ATK  : meter-needle rise speed  (lower = weightier/slower swing).
  //  METER_REL  : meter-needle fall speed  (lower = gentler return).
  //  Defaults give the meters a classic ~300 ms weighted VU swing.
  var AVG_FRAMES = 4;
  var METER_ATK  = 0.20;
  var METER_REL  = 0.10;
  //  METER_GAIN : level-to-deflection gain. LOWER = more headroom, so peaks
  //  touch the top and drop back (like piCorePlayer) instead of pinning at max.
  var METER_GAIN = 2.0;
  // ── silence gate ─────────────────────────────────────────────────────
  //  The <audio> element is our own stream, buffered ahead of the real
  //  speakers, so it can keep decoding for a moment after the music stops.
  //  Rather than trust the decoder, we decide for ourselves when there is
  //  no music and feed the analysers' output as digital silence. The normal
  //  ballistics (METER_REL / AVG_FRAMES) then bring everything down at their
  //  usual graceful pace — no snap to zero, but no phantom movement either.
  //  Is the shm feed alive enough to trust right now?
  function silent() { return !FEED.run; }
  function zeroF(b) { for (var i = 0; i < b.length; i++) b[i] = 0; }    // freq: 0 = nothing
  function zeroT(b) { for (var i = 0; i < b.length; i++) b[i] = 128; }  // time: 128 = midpoint

  // ── reusable scratch buffers (avoid per-frame typed-array allocation) ─
  function fbuf(ch) {
    var n = S.analyserL.frequencyBinCount, k = ch ? "_dR" : "_dL", b = S[k];
    if (!b || b.length !== n) b = S[k] = new Uint8Array(n);
    return b;
  }
  function tbuf(ch, n) {
    var k = ch ? "_tR" : "_tL", b = S[k];
    if (!b || b.length !== n) b = S[k] = new Uint8Array(n);
    return b;
  }
  // ── gradient cache (identical gradients are rebuilt only on resize) ───
  function gcur() {
    var W = canvas.width, H = canvas.height, c = S._gc;
    if (!c || c.W !== W || c.H !== H) c = S._gc = { W: W, H: H, m: {} };
    return c;
  }
  function gget(k) { return gcur().m[k]; }
  function gput(k, g) { gcur().m[k] = g; return g; }
  // Cadence: a gradient that only depends on where it's drawn - make it once, reuse it every frame
  function gmake(k, make) { var g = gget(k); return g || gput(k, make()); }

  function freqAvg(an, out, ch) {
    an.getByteFrequencyData(out);
    if (silent()) zeroF(out);
    if (AVG_FRAMES <= 1) return out;
    var key = ch ? "_faR" : "_faL", buf = S[key];
    if (!buf || buf.length !== out.length) {
      buf = S[key] = new Float32Array(out.length);
      for (var i = 0; i < out.length; i++) buf[i] = out[i];
    }
    var a = 1 / AVG_FRAMES;
    for (var j = 0; j < out.length; j++) { buf[j] += (out[j] - buf[j]) * a; out[j] = buf[j]; }
    return out;
  }

  var SPEC_MODES = [
    { key: "blue",    label: "Blue" },
    { key: "fire",    label: "Fire" },
    { key: "sunset",  label: "Sunset" },
    { key: "pulse",   label: "Pulse" },
    { key: "nblue",   label: "Neon Blue" },
    { key: "ngreen",  label: "Neon Green" },
    { key: "nmulti",  label: "Neon Multi" },
    { key: "radial",  label: "Radial" },
    { key: "matrix",  label: "Dot Matrix" },
    { key: "wave",    label: "Waveform" },
    { key: "popout",  label: "Pop-Out 3D" },
    { key: "aurora",  label: "Aurora" },
    { key: "horizon",   label: "Horizon" },
    { key: "soundwave", label: "Soundwave" }
  ];

  var LADDER_MODES = [
    { key: "lled",    label: "LED" },
    { key: "lamber",  label: "Amber" },
    { key: "lneon",   label: "Neon Blue" },
    { key: "lvubar",  label: "VU Bar" },
    { key: "lvuivory", label: "VU Bar Ivory" },
    { key: "lvuslim",  label: "VU Bar Slim" },
    { key: "lmirror", label: "Mirror" },
    { key: "ldots",   label: "Dots" }
  ];

  var METER_MODES = [
    { key: "lgauge", label: "Gauge" },
    { key: "lhalo",  label: "Halo" },
    { key: "ltach",  label: "Tach" },
    { key: "lbvu",   label: "Blue VU" },
    { key: "lbvug",  label: "Green VU" },
    { key: "lbvua",  label: "Gold VU" },
    { key: "lbvup",  label: "Violet VU" },
    { key: "ldial",   label: "Studio Dial" },
    { key: "lstudio2", label: "Studio II" },
    { key: "lchrono", label: "Chronometer" },
    { key: "levpulse", label: "EV Pulse" },
    { key: "lppm",    label: "Precision PPM" }
  ];

  var FUN_MODES = [
    { key: "aquarium",  label: "Aquarium" },
    { key: "fireworks", label: "Fireworks" }
  ];

  var ALL_MODES = SPEC_MODES.concat(LADDER_MODES).concat(METER_MODES).concat(FUN_MODES);

  var S={ screen:"vis", mode:null, pkL:null, pkR:null, mL:0, mR:0, mpL:0, mpR:0, sigFrames:0, hasSig:false, pulseHue:0, plasmaT:0 };
  var ACTX={sampleRate:44100};
  S.audioCtx=ACTX; S.rtaCtx=ACTX;                                       // the RTA pair is "already built"
  S.analyserL=new Fake(256,0.85); S.analyserR=new Fake(256,0.85);        // the addon's main pair
  S.rtaL=new Fake(2048,0.72);     S.rtaR=new Fake(2048,0.72);            // its hi-res RTA / neon pair
  S.pkL=new Float32Array(BARS); S.pkR=new Float32Array(BARS);          // peak caps, as the addon's pipeline creates them
  function updateLabel(){}                                               // the kiosk's caption: not used in Cadence

  /* ---- the addon's drawing code, unchanged ---- */
  function drawWait(txt) {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    x.clearRect(0, 0, W, H);
    x.fillStyle = "rgba(255,255,255,0.5)"; x.font = "14px sans-serif";
    x.textAlign = "center"; x.textBaseline = "middle";
    x.fillText(txt, W / 2, H / 2);
    x.textAlign = "left"; x.textBaseline = "alphabetic";
  }

  // ══════════════════════════════════════════════════════════════════
  //  SPECTRUM BARS (solid gradient bars + neon block styles)
  // ══════════════════════════════════════════════════════════════════
  var NEON_MODES = { nblue:1, ngreen:1, nmulti:1 };
  var CREATIVE_MODES = { radial:1, matrix:1, wave:1, popout:1 };

  function drawBars(mode) {
    if (NEON_MODES[mode]) { drawNeonBlocks(mode); return; }
    if (mode === "horizon")   { drawHorizon(); return; }
    if (mode === "soundwave") { drawSoundwave(); return; }
    if (mode === "radial") { drawRadial(); return; }
    if (mode === "matrix") { drawMatrix(); return; }
    if (mode === "wave")   { drawWaveform(); return; }
    if (mode === "popout") { drawPopout(); return; }
    if (mode === "aurora") { drawAurora(); return; }
    var x = ctx2d, W = canvas.width, H = canvas.height;
    var dL = fbuf(0);
    var dR = fbuf(1);
    freqAvg(S.analyserL, dL, 0);
    freqAvg(S.analyserR, dR, 1);
    x.clearRect(0, 0, W, H);

    var PB = 1, base = H - PB, usableH = Math.max(1, H - PB - 1);
    var GAP = 2, CG = 2, cx = W / 2;
    var used = Math.min(BARS, dL.length);
    var bw = Math.max(1.5, (cx - CG - GAP * used) / used);
    var hasSig = false;

    S.plasmaT  = (S.plasmaT  || 0) + 0.03;
    S.pulseHue = (S.pulseHue || 0) + 0.8;

    for (var i = 0; i < used; i++) {
      var vL = dL[i] / 255, vR = dR[i] / 255;
      if (vL > 0.01 || vR > 0.01) hasSig = true;

      if (vL >= S.pkL[i]) S.pkL[i] = vL; else S.pkL[i] = Math.max(0, S.pkL[i] - 0.012);
      if (vR >= S.pkR[i]) S.pkR[i] = vR; else S.pkR[i] = Math.max(0, S.pkR[i] - 0.012);

      var hL = Math.max(1, vL * usableH), hR = Math.max(1, vR * usableH);
      var xR = cx + CG + i * (bw + GAP);
      var xL = cx - CG - bw - i * (bw + GAP);

      x.fillStyle = barColour(mode, i, used, vL, base, H);
      rrect(x, xR, base - hR, bw, hR, 2);
      rrect(x, xL, base - hL, bw, hL, 2);

      x.fillStyle = "rgba(255,255,255,0.9)";
      if (S.pkR[i] > 0.03) x.fillRect(xR, base - S.pkR[i] * usableH - 2, bw, 2);
      if (S.pkL[i] > 0.03) x.fillRect(xL, base - S.pkL[i] * usableH - 2, bw, 2);
    }
    S.hasSig = hasSig;
  }
  // ══════════════════════════════════════════════════════════════════
  //  POP-OUT 3D SPECTRUM (forced-perspective bars that burst the glass)
  // ══════════════════════════════════════════════════════════════════
  function drawPopout() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    var N = 12, TOT = N * 2, t = aqNow() / 1000;
    if (!S.po || S.po.n !== N) S.po = { n: N, bl: new Array(N).fill(0), br: new Array(N).fill(0),
      pl: new Array(N).fill(0), pr: new Array(N).fill(0), flecks: [], beat: 0, lastBeat: 0 };
    var po = S.po, hue0 = (t * 10) % 360;                 // palette drifts over time

    // full-spectrum log bands off the shared hi-res pair (same source as Neon
    // Multi): 12 per channel, gentle HF lift so the treble edges also move.
    var smp = rtaSample(), bL = smp.bL, bR = smp.bR, n = smp.n, binHz = smp.binHz, anySig = false;
    var rawL = new Array(N), rawR = new Array(N);
    for (var b = 0; b < N; b++) {
      var glift = 1 + 0.7 * (b / (N - 1));
      var vl = Math.min(1, rtaBand(bL, NEON_FC[b], binHz, n) / 255 * glift);
      var vr = Math.min(1, rtaBand(bR, NEON_FC[b], binHz, n) / 255 * glift);
      if (vl > 0.01 || vr > 0.01) anySig = true;
      rawL[b] = vl; rawR[b] = vr;
    }
    S.hasSig = anySig;

    var bass = (rawL[0] + rawL[1] + rawR[0] + rawR[1]) / 4;
    if (bass > 0.6 && t - po.lastBeat > 0.18) { po.beat = 1; po.lastBeat = t; } else po.beat *= 0.88;
    for (var i = 0; i < N; i++) {
      po.bl[i] += (rawL[i] - po.bl[i]) * 0.34; po.br[i] += (rawR[i] - po.br[i]) * 0.34;
      if (po.bl[i] > po.pl[i]) po.pl[i] = po.bl[i]; else po.pl[i] -= 0.012;
      if (po.br[i] > po.pr[i]) po.pr[i] = po.br[i]; else po.pr[i] -= 0.012;
    }

    var cx = W / 2, backY = H * 0.24, frontY = H * 0.92, frontHalf = W * 0.47, backHalf = W * 0.16;
    var floorBackY = backY + (frontY - backY) * 0.58;
    function lerp(a, bb, f) { return a + (bb - a) * f; }
    function hsl(h, s2, l, a) { return "hsla(" + (((h % 360) + 360) % 360) + "," + s2 + "%," + l + "%," + (a == null ? 1 : a) + ")"; }
    function hueOf(fx, ch) { return hue0 + fx * 120 + ch * 24; }

    x.clearRect(0, 0, W, H);
    var bgr = gget("po:bg");
    if (!bgr) { bgr = x.createRadialGradient(cx, floorBackY, 20, cx, H * 0.6, H * 0.98);
      bgr.addColorStop(0, "#0c1838"); bgr.addColorStop(0.5, "#070d1f"); bgr.addColorStop(1, "#03050b"); gput("po:bg", bgr); }
    x.fillStyle = bgr; x.fillRect(0, 0, W, H);
    var wg = gget("po:wall");
    if (!wg) { wg = x.createLinearGradient(0, backY, 0, floorBackY); wg.addColorStop(0, "#0a1230"); wg.addColorStop(1, "#0d1c44"); gput("po:wall", wg); }
    x.fillStyle = wg; x.fillRect(cx - backHalf, backY, backHalf * 2, floorBackY - backY);
    var hz = x.createLinearGradient(0, floorBackY - 26, 0, floorBackY);
    hz.addColorStop(0, hsl(hue0, 90, 60, 0)); hz.addColorStop(1, hsl(hue0, 90, 60, 0.22));
    x.fillStyle = hz; x.fillRect(cx - backHalf, floorBackY - 26, backHalf * 2, 26);

    x.save();
    x.beginPath(); x.moveTo(cx - frontHalf, frontY); x.lineTo(cx + frontHalf, frontY);
    x.lineTo(cx + backHalf, floorBackY); x.lineTo(cx - backHalf, floorBackY); x.closePath();
    var fg = gget("po:floor");
    if (!fg) { fg = x.createLinearGradient(0, floorBackY, 0, frontY); fg.addColorStop(0, "#0a1838"); fg.addColorStop(1, "#040810"); gput("po:floor", fg); }
    x.fillStyle = fg; x.fill(); x.clip();
    for (var gi = 1; gi <= 9; gi++) { var fr = gi / 9; fr = fr * fr; var yy = lerp(floorBackY, frontY, fr);
      x.strokeStyle = hsl(hue0, 90, 62, 0.05 + 0.12 * fr); x.lineWidth = 1; x.beginPath(); x.moveTo(0, yy); x.lineTo(W, yy); x.stroke(); }
    for (var gv = 0; gv <= TOT; gv++) { var fr2 = gv / TOT;
      var fxp = cx - frontHalf + frontHalf * 2 * fr2, bxp = cx - backHalf + backHalf * 2 * fr2;
      x.strokeStyle = hsl(hue0, 90, 62, 0.08); x.lineWidth = 1; x.beginPath(); x.moveTo(fxp, frontY); x.lineTo(bxp, floorBackY); x.stroke(); }
    x.strokeStyle = "rgba(180,210,255,0.22)"; x.lineWidth = 1.5;
    x.beginPath(); x.moveTo(cx, frontY); x.lineTo(cx, floorBackY); x.stroke();
    x.restore();

    function geo(fx, v) {
      var popFwd = Math.max(0, v - 0.46) * 2.2, depth = 0.5 + popFwd * 0.7, dep = Math.min(1, depth), over = depth > 1 ? depth - 1 : 0;
      var baseY = lerp(floorBackY, frontY, dep) + over * 90, half = lerp(backHalf, frontHalf, dep);
      var bx = cx + (fx - 0.5) * 2 * half, scale = lerp(0.5, 1, dep) * (1 + over * 0.7);
      var bw = (frontHalf * 2 / TOT) * 0.66 * scale, hgt = v * (frontY - backY) * 1.2 * scale;
      return { bx: bx, baseY: baseY, bw: bw, hgt: hgt, scale: scale, over: over, depth: depth };
    }
    var data = [];
    for (var i2 = 0; i2 < N; i2++) {
      var fxL = 0.5 - ((i2 + 0.5) / N) * 0.46, fxR = 0.5 + ((i2 + 0.5) / N) * 0.46;
      data.push({ fx: fxL, v: po.bl[i2], pk: po.pl[i2], hue: hueOf(i2 / (N - 1), 0) });
      data.push({ fx: fxR, v: po.br[i2], pk: po.pr[i2], hue: hueOf(i2 / (N - 1), 1) });
    }
    data.forEach(function (d) { d.g = geo(d.fx, d.v); });
    data.sort(function (a, b) { return a.g.depth - b.g.depth; });          // back to front

    data.forEach(function (d) { if (d.v > 0.35) { var g = d.g, hue = d.hue;
      var rg = x.createRadialGradient(g.bx, g.baseY, 2, g.bx, g.baseY, g.bw * 1.9);
      rg.addColorStop(0, hsl(hue, 95, 60, 0.30 * Math.min(1, d.v))); rg.addColorStop(1, hsl(hue, 95, 60, 0));
      x.fillStyle = rg; x.beginPath(); x.ellipse(g.bx, g.baseY, g.bw * 1.9, g.bw * 0.7, 0, 0, 6.2832); x.fill(); } });

    data.forEach(function (d) {
      var g = d.g, bx = g.bx, baseY = g.baseY, bw = g.bw, hgt = g.hgt, over = g.over, hue = d.hue, out = g.depth > 1;
      var tilt = over * bw * 1.1, topY = baseY - hgt, dx = bw * 0.24 + over * 4;
      if (out) { x.save(); x.globalAlpha = 0.32; x.fillStyle = "#000";
        x.beginPath(); x.ellipse(bx + dx * 0.6, baseY + 5, bw * 0.8, bw * 0.30, 0, 0, 6.2832); x.fill(); x.restore(); }
      x.fillStyle = hsl(hue + 18, 75, 26, 1);
      x.beginPath(); x.moveTo(bx + bw / 2, topY - tilt); x.lineTo(bx + bw / 2 + dx, topY - tilt - bw * 0.14);
      x.lineTo(bx + bw / 2 + dx, baseY - bw * 0.14); x.lineTo(bx + bw / 2, baseY); x.closePath(); x.fill();
      x.fillStyle = hsl(hue, 95, 82, 1);
      x.beginPath(); x.moveTo(bx - bw / 2, topY - tilt); x.lineTo(bx + bw / 2, topY - tilt);
      x.lineTo(bx + bw / 2 + dx, topY - tilt - bw * 0.14); x.lineTo(bx - bw / 2 + dx, topY - tilt - bw * 0.14); x.closePath(); x.fill();
      var g2 = x.createLinearGradient(0, topY - tilt, 0, baseY);
      g2.addColorStop(0, hsl(hue, 95, 70, 1)); g2.addColorStop(1, hsl(hue + 18, 90, 40, 1));
      x.fillStyle = g2; x.fillRect(bx - bw / 2, topY - tilt, bw, baseY - (topY - tilt));
      if (out) { x.save(); 
        x.fillStyle = hsl(hue, 95, 88, 1); x.fillRect(bx - bw / 2, topY - tilt, bw, 3 + over * 3); x.restore();
        x.strokeStyle = hsl(hue, 95, 80, 0.6); x.lineWidth = 1; x.strokeRect(bx - bw / 2, topY - tilt, bw, baseY - (topY - tilt)); }
      else { x.fillStyle = hsl(hue, 95, 86, 0.9); x.fillRect(bx - bw / 2, topY - tilt, bw, 2); }
      if (d.pk > 0.05) { var py = baseY - d.pk * (frontY - backY) * 1.2 * g.scale - tilt;
        x.fillStyle = hsl(hue, 95, 92, 0.85); x.fillRect(bx - bw / 2, py, bw, 2); }
    });

    var sxp = (t * 0.12) % 1.4 - 0.2;
    var sh = x.createLinearGradient((sxp - 0.1) * W, 0, (sxp + 0.1) * W, 0);
    sh.addColorStop(0, "rgba(255,255,255,0)"); sh.addColorStop(0.5, "rgba(255,255,255,0.04)"); sh.addColorStop(1, "rgba(255,255,255,0)");
    x.fillStyle = sh; x.fillRect(0, 0, W, H);

    if (po.beat > 0.5 && po.flecks.length < 70) { for (var fb = 0; fb < 3; fb++) po.flecks.push({ x: cx + (Math.random() - 0.5) * frontHalf * 1.6, y: frontY, vy: 1 + Math.random() * 2.5, life: 1, h: hue0 + Math.random() * 120 }); }
    for (var fi = po.flecks.length - 1; fi >= 0; fi--) { var fl = po.flecks[fi]; fl.y -= fl.vy; fl.life -= 0.012;
      if (fl.life <= 0) { po.flecks.splice(fi, 1); continue; }
      x.fillStyle = hsl(fl.h, 95, 78, fl.life * 0.85); x.beginPath(); x.arc(fl.x, fl.y, 1.7, 0, 6.2832); x.fill(); }

    x.save(); x.fillStyle = "rgba(200,220,255,0.5)"; x.font = "600 12px sans-serif"; x.textAlign = "center";
    x.fillText("L", cx - frontHalf * 0.5, frontY - 8); x.fillText("R", cx + frontHalf * 0.5, frontY - 8); x.restore();

    var vg = x.createRadialGradient(cx, H * 0.55, H * 0.3, cx, H * 0.55, H * 0.85);
    vg.addColorStop(0, "rgba(0,0,0,0)"); vg.addColorStop(1, "rgba(0,0,0,0.55)");
    x.fillStyle = vg; x.fillRect(0, 0, W, H);
  }
  // ══════════════════════════════════════════════════════════════════
  //  AURORA (stereo smooth ribbon — L and R linked at the centre)
  //   One continuous flowing ribbon: the LEFT slope is the L channel's
  //   spectrum envelope, the RIGHT slope is R. At the centre each channel
  //   keeps its own true bass level and a short vertical link line joins
  //   the two, so neither side is averaged away. Glowing crest over a
  //   slowly drifting green->teal->violet gradient. Mirrored like the bar
  //   spectrums, so it keeps the "L <   AURORA   > R" readout label.
  // ══════════════════════════════════════════════════════════════════
  function drawAurora() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    var dL = fbuf(0), dR = fbuf(1);
    freqAvg(S.analyserL, dL, 0);
    freqAvg(S.analyserR, dR, 1);
    var used = Math.min(BARS, dL.length);
    var base = H - 2, usableH = Math.max(1, H - 6), cx = W / 2, half = W / 2, last = used - 1;
    S.plasmaT = (S.plasmaT || 0) + 0.012;

    var eL = S._auL, eR = S._auR;
    if (!eL || eL.length !== used) eL = S._auL = new Float32Array(used);
    if (!eR || eR.length !== used) eR = S._auR = new Float32Array(used);
    var hasSig = false;
    for (var i = 0; i < used; i++) {
      var vL = dL[i] / 255, vR = dR[i] / 255;
      if (vL > 0.01 || vR > 0.01) hasSig = true;
      eL[i] += (vL - eL[i]) * 0.35;            // temporal smoothing => flowing motion
      eR[i] += (vR - eR[i]) * 0.35;
    }
    S.hasSig = hasSig;

    // Build ONE continuous crest: left screen edge -> centre -> right edge.
    // At the centre we keep each channel's TRUE bass level as its own point
    // (L's, then R's) and let the crest step between them — a short vertical
    // link line joins the two halves without averaging either away.
    function yv(v) { return base - Math.max(1, v * usableH); }
    var pts = S._auPts;
    if (!pts || pts.length !== 2 * last + 2) { pts = S._auPts = []; for (var p = 0; p < 2 * last + 2; p++) pts.push({ x: 0, y: 0 }); }
    var n = 0, j;
    for (j = last; j >= 1; j--) { pts[n].x = cx - (j / last) * half; pts[n].y = yv(eL[j]); n++; }   // L: edge -> centre
    pts[n].x = cx; pts[n].y = yv(eL[0]); n++;                                                        // L true bass at centre
    pts[n].x = cx; pts[n].y = yv(eR[0]); n++;                                                        // R true bass (link line between)
    for (j = 1; j <= last; j++) { pts[n].x = cx + (j / last) * half; pts[n].y = yv(eR[j]); n++; }    // R: centre -> edge

    x.clearRect(0, 0, W, H);
    var hue = (S.plasmaT * 40) % 360;
    var g = x.createLinearGradient(0, 0, 0, base);
    g.addColorStop(0,    "hsla(" + ((hue + 280) % 360) + ",90%,62%,0.95)");
    g.addColorStop(0.45, "hsla(" + ((hue + 180) % 360) + ",85%,50%,0.75)");
    g.addColorStop(1,    "hsla(" + ((hue + 120) % 360) + ",80%,40%,0.12)");
    var crest = "hsla(" + ((hue + 300) % 360) + ",95%,82%,0.95)";

    // filled body under the linked ribbon
    x.beginPath(); x.moveTo(pts[0].x, base); x.lineTo(pts[0].x, pts[0].y);
    for (var k = 1; k < n; k++) { var mx = (pts[k - 1].x + pts[k].x) / 2, my = (pts[k - 1].y + pts[k].y) / 2; x.quadraticCurveTo(pts[k - 1].x, pts[k - 1].y, mx, my); }
    x.lineTo(pts[n - 1].x, pts[n - 1].y); x.lineTo(pts[n - 1].x, base); x.closePath();
    x.fillStyle = g; x.fill();

    // single glowing crest spanning the whole ribbon
    x.save(); x.lineJoin = "round"; x.lineCap = "round"; x.lineWidth = 2; x.strokeStyle = crest;   // Cadence: no halo round the crest
    x.beginPath(); x.moveTo(pts[0].x, pts[0].y);
    for (var m = 1; m < n; m++) { var mx2 = (pts[m - 1].x + pts[m].x) / 2, my2 = (pts[m - 1].y + pts[m].y) / 2; x.quadraticCurveTo(pts[m - 1].x, pts[m - 1].y, mx2, my2); }
    x.lineTo(pts[n - 1].x, pts[n - 1].y);
    x.stroke(); x.restore();
  }

  // ══════════════════════════════════════════════════════════════════
  //  Hi-res stereo pair (2048-point) for the Neon block looks and Pop-Out
  //
  //    The shared L/R analysers run at fftSize 256 (~172 Hz/bin), too coarse
  //    for the bass octaves (everything below ~170 Hz collapses into one
  //    bin). So these looks use their OWN 2048-pt stereo pair, fed with the
  //    same samples. (Cadence 2026.10.12: the two LED RTA looks that first
  //    used this pair were dropped.)
  // ══════════════════════════════════════════════════════════════════

  // Neon block modes: 12 log-spaced centres, ~40 Hz .. 16 kHz (a coarse
  // one-octave analyser). Same source + ballistics as the old LED RTA, drawn in
  // the existing 12-band left/right neon look.
  var NEON_N  = 12;
  var NEON_FC = (function(){ var a=[], lo=40, hi=16000, i;
    for (i=0;i<NEON_N;i++) a.push(lo*Math.pow(hi/lo, i/(NEON_N-1)));
    return a; })();


  // (Re)build the dedicated high-res stereo pair. Self-contained: reads only
  // the existing splitter + silent sink, adds only S.rta* state. Rebuilds
  // whenever the audio context changes (new track / restart). Shared by the
  // RTA modes and the Neon block modes.
  function rtaAnalysers() {
    if (S.rtaCtx === S.audioCtx && S.rtaL && S.rtaR) return true;
    S.rtaCtx = S.audioCtx; S.rtaL = null; S.rtaR = null;
    var ctx = S.audioCtx;
    if (!ctx || !S.splitter || !S.silentGain) return false;
    try {
      var a = ctx.createAnalyser();
      var b = ctx.createAnalyser();
      // 2048-pt window for real low-end resolution; a snappier smoothing than
      // the meters so it reads lively and classic, not sluggish.
      a.fftSize = 2048; b.fftSize = 2048;
      a.smoothingTimeConstant = 0.72; b.smoothingTimeConstant = 0.72;
      a.minDecibels = -90; a.maxDecibels = -10;
      b.minDecibels = -90; b.maxDecibels = -10;
      S.splitter.connect(a, 0); S.splitter.connect(b, 1);
      a.connect(S.silentGain);  b.connect(S.silentGain);
      S.rtaL = a; S.rtaR = b;
    } catch (e) { S.rtaL = null; S.rtaR = null; return false; }
    return true;
  }

  // Fill bL/bR with the freshest spectrum from the hi-res pair (no frame
  // averaging), honouring the silence gate. Falls back to the coarse shared
  // analysers if the pair can't be built. Returns { bL, bR, n, binHz }.
  function rtaSample() {
    if (rtaAnalysers()) {
      var aL = S.rtaL, aR = S.rtaR, n = aL.frequencyBinCount;
      if (!S.rtaBL || S.rtaBL.length !== n) { S.rtaBL = new Uint8Array(n); S.rtaBR = new Uint8Array(n); }
      aL.getByteFrequencyData(S.rtaBL); aR.getByteFrequencyData(S.rtaBR);
      if (silent()) { zeroF(S.rtaBL); zeroF(S.rtaBR); }
      return { bL:S.rtaBL, bR:S.rtaBR, n:n, binHz:(S.audioCtx?S.audioCtx.sampleRate:44100)/2048 };
    }
    var dL = fbuf(0), dR = fbuf(1);
    freqAvg(S.analyserL, dL, 0); freqAvg(S.analyserR, dR, 1);
    return { bL:dL, bR:dR, n:dL.length, binHz:(S.audioCtx?S.audioCtx.sampleRate:44100)/256 };
  }

  // Average FFT magnitude across the 1/3-octave band centred on fc.
  function rtaBand(bins, fc, binHz, n) {
    var b0 = Math.floor((fc * 0.8909) / binHz);         // fc / 2^(1/6)
    var b1 = Math.floor((fc * 1.1225) / binHz);         // fc * 2^(1/6)
    if (b0 < 1) b0 = 1;                                 // skip DC bin
    if (b1 >= n) b1 = n - 1;
    if (b1 <= b0) {                                      // narrow (low) band: interpolate at fc
      var cpos = fc / binHz;
      var i0 = Math.max(1, Math.min(n - 2, Math.floor(cpos)));
      return bins[i0] + (bins[i0 + 1] - bins[i0]) * (cpos - i0);
    }
    var s = 0, c = 0;                                    // wide (high) band: average whole bins
    for (var k = b0; k <= b1; k++) { s += bins[k]; c++; }
    return c ? s / c : 0;
  }
  function rrect(x, px, py, w, h, r) {
    x.beginPath();
    if (x.roundRect) x.roundRect(px, py, w, h, [r, r, 0, 0]);
    else x.rect(px, py, w, h);
    x.fill();
  }

  function barColour(mode, i, used, v, base, H) {
    var g;
    if (mode === "blue") {
      g = gget("bar:blue"); if (g) return g;
      g = ctx2d.createLinearGradient(0, base, 0, 0);
      g.addColorStop(0, "#1a5bbf"); g.addColorStop(0.5, "#266ade");
      g.addColorStop(0.8, "#5ba3ff"); g.addColorStop(1, "#ffffff"); return gput("bar:blue", g);
    }
    if (mode === "fire") {
      g = gget("bar:fire"); if (g) return g;
      g = ctx2d.createLinearGradient(0, base, 0, 0);
      g.addColorStop(0, "#7a1500"); g.addColorStop(0.45, "#e23a00");
      g.addColorStop(0.78, "#ff9d2e"); g.addColorStop(1, "#ffe9a8"); return gput("bar:fire", g);
    }
    if (mode === "prism") { return "hsl(" + (240 - (i / (used - 1)) * 240) + ",92%,56%)"; }
    if (mode === "ice") {
      g = gget("bar:ice"); if (g) return g;
      g = ctx2d.createLinearGradient(0, base, 0, 0);
      g.addColorStop(0, "#003f6b"); g.addColorStop(0.5, "#00aadd");
      g.addColorStop(0.85, "#a8eeff"); g.addColorStop(1, "#ffffff"); return gput("bar:ice", g);
    }
    if (mode === "sunset") {
      g = gget("bar:sunset"); if (g) return g;
      g = ctx2d.createLinearGradient(0, base, 0, 0);
      g.addColorStop(0, "#1a0030"); g.addColorStop(0.4, "#8a1060");
      g.addColorStop(0.75, "#f05020"); g.addColorStop(1, "#ffd040"); return gput("bar:sunset", g);
    }
    if (mode === "pulse") {                       // Cadence: its colour moves each frame, but every bar shares it - make it once per frame
      if (S._pulseG && S._pulseHue === S.pulseHue && S._pulseBase === base) return S._pulseG;
      g = ctx2d.createLinearGradient(0, base, 0, 0);
      g.addColorStop(0, "hsl(" + (S.pulseHue % 360) + ",80%,35%)");
      g.addColorStop(1, "hsl(" + ((S.pulseHue + 60) % 360) + ",90%,70%)");
      S._pulseG = g; S._pulseHue = S.pulseHue; S._pulseBase = base; return g;
    }
    if (mode === "plasma") { return "hsl(" + ((i / used * 300 + S.plasmaT * 60) % 360) + ",90%,58%)"; }
    return "#5ba3ff";
  }

  // ── Neon block spectrums ──────────────────────────────────────────
  // The Neon Blue ladder turned upright: wide bars, each a stack of wide
  // rounded segment blocks (wider than tall) filling bottom to top.
  var NBH = 11, NBG = 4, NBR = 4;  // segment height (short), gap, corner radius

  function neonBlockCol(mode, i, used, frac) {
    if (mode === "nblue")  return frac > 0.85 ? "#ff4488" : frac > 0.62 ? "#44ddff" : "#0099ff";
    if (mode === "ngreen") return frac > 0.85 ? "#ffdd00" : frac > 0.62 ? "#00ffaa" : "#00cc55";
    if (mode === "nmulti") return "hsl(" + Math.round(((i / used) * 280 + S.plasmaT * 20) % 360) + ",100%,58%)";
    return "#0099ff";
  }

  function drawNeonCol(bx, bw, v, pk, H, i, used, mode) {
    var unit = NBH + NBG;
    var nSegs = Math.floor((H - 6) / unit);
    var litSegs = Math.round(v * nSegs);
    var pkSeg   = Math.round(pk * nSegs);

    for (var s = 0; s < nSegs; s++) {
      var by   = H - 6 - (s + 1) * unit + NBG;
      var frac = s / nSegs;
      var col  = neonBlockCol(mode, i, used, frac);
      var on   = s < litSegs;

      ctx2d.beginPath();
      if (ctx2d.roundRect) ctx2d.roundRect(bx, by, bw, NBH, NBR);
      else ctx2d.rect(bx, by, bw, NBH);

      // Cadence: crisp lit cells only - no faint unlit grid, no glow pass (as requested)
      if (on) { ctx2d.fillStyle = col; ctx2d.fill(); }

      if (s === pkSeg && pk > 0.03) {
        ctx2d.save();                                  // Cadence: white peak cap, no halo
        ctx2d.fillStyle = "rgba(255,255,255,0.95)";
        ctx2d.beginPath();
        if (ctx2d.roundRect) ctx2d.roundRect(bx, by, bw, NBH, NBR);
        else ctx2d.rect(bx, by, bw, NBH);
        ctx2d.fill();
        ctx2d.restore();
      }
    }
  }

  function drawNeonBlocks(mode) {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    x.clearRect(0, 0, W, H);
    S.plasmaT = (S.plasmaT || 0) + 0.03;

    // ── data: same lively pipeline as the ESD RTA ──────────────────────
    //   Full-spectrum log bands off the shared hi-res pair, no frame
    //   averaging, fast-attack / gentle-release. The LOOK is unchanged:
    //   12 bands, mirrored L/R, same block geometry + palettes below.
    if (!S.neonVL) {
      S.neonVL  = new Float32Array(NEON_N); S.neonVR  = new Float32Array(NEON_N);
      S.neonPkL = new Float32Array(NEON_N); S.neonPkR = new Float32Array(NEON_N);
    }
    var smp = rtaSample(), bL = smp.bL, bR = smp.bR, n = smp.n, binHz = smp.binHz;

    var GAP = 8, CG = 6, cx = W / 2;
    var used = NEON_N;
    var bw = Math.max(20, (cx - CG - GAP * used) / used);
    var hasSig = false;

    for (var i = 0; i < used; i++) {
      var g  = 1 + (i / (used - 1));                    // mild HF lift, as ESD
      var tl = Math.min(1, rtaBand(bL, NEON_FC[i], binHz, n) / 255 * g);
      var tr = Math.min(1, rtaBand(bR, NEON_FC[i], binHz, n) / 255 * g);
      if (tl > 0.01 || tr > 0.01) hasSig = true;

      var cl = S.neonVL[i]; S.neonVL[i] = cl + (tl - cl) * (tl > cl ? 0.6 : 0.16);
      var cr = S.neonVR[i]; S.neonVR[i] = cr + (tr - cr) * (tr > cr ? 0.6 : 0.16);
      if (S.neonVL[i] >= S.neonPkL[i]) S.neonPkL[i] = S.neonVL[i]; else S.neonPkL[i] = Math.max(0, S.neonPkL[i] - 0.010);
      if (S.neonVR[i] >= S.neonPkR[i]) S.neonPkR[i] = S.neonVR[i]; else S.neonPkR[i] = Math.max(0, S.neonPkR[i] - 0.010);

      var xR = cx + CG + i * (bw + GAP);
      var xL = cx - CG - bw - i * (bw + GAP);

      drawNeonCol(xR, bw, S.neonVR[i], S.neonPkR[i], H, i, used, mode);
      drawNeonCol(xL, bw, S.neonVL[i], S.neonPkL[i], H, i, used, mode);
    }
    S.hasSig = hasSig;
  }

  // ══════════════════════════════════════════════════════════════════
  //  Cadence 2026.10.12: two newer spectrum looks, built for a Pi 4 -
  //  no live blur, colours made once, every bar of a colour in ONE fill.
  //    Horizon    - a mirrored stereo analyser: L rises above the line, R falls below
  //    Soundwave  - rounded bars swelling up and down from a centre line
  // ══════════════════════════════════════════════════════════════════
  // log-spaced bands off the hi-res pair, fast attack / gentle release, falling peaks
  function lookBands(key, N, lo, hi, att, rel, fall) {
    var st = S[key];
    if (!st || st.n !== N) {
      st = S[key] = { n: N, fc: new Float32Array(N), vL: new Float32Array(N), vR: new Float32Array(N), pL: new Float32Array(N), pR: new Float32Array(N) };
      for (var f = 0; f < N; f++) st.fc[f] = lo * Math.pow(hi / lo, f / (N - 1));
    }
    var smp = rtaSample(), bL = smp.bL, bR = smp.bR, n = smp.n, binHz = smp.binHz, any = false;
    for (var i = 0; i < N; i++) {
      var g = 1 + 0.8 * (i / (N - 1));                       // gentle treble lift: music tilts down up top
      var tl = Math.min(1, rtaBand(bL, st.fc[i], binHz, n) / 255 * g);
      var tr = Math.min(1, rtaBand(bR, st.fc[i], binHz, n) / 255 * g);
      if (tl > 0.01 || tr > 0.01) any = true;
      st.vL[i] += (tl - st.vL[i]) * (tl > st.vL[i] ? att : rel);
      st.vR[i] += (tr - st.vR[i]) * (tr > st.vR[i] ? att : rel);
      st.pL[i] = st.vL[i] >= st.pL[i] ? st.vL[i] : Math.max(0, st.pL[i] - fall);
      st.pR[i] = st.vR[i] >= st.pR[i] ? st.vR[i] : Math.max(0, st.pR[i] - fall);
    }
    S.hasSig = any;
    return st;
  }
  function pill(x, px, py, w, h) { var r = Math.min(w / 2, h / 2); if (x.roundRect) x.roundRect(px, py, w, h, r); else x.rect(px, py, w, h); }
  var HZ_TAGS = [[31.5, "31"], [63, "63"], [125, "125"], [250, "250"], [500, "500"], [1000, "1k"], [2000, "2k"], [4000, "4k"], [8000, "8k"], [16000, "16k"]];

  // ── Horizon ───────────────────────────────────────────────────────
  function drawHorizon() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    x.clearRect(0, 0, W, H);
    var N = 48, lo = 28, hi = 18000, st = lookBands("_hzB", N, lo, hi, 0.62, 0.15, 0.008);
    var padL = 30, padR = 12, gapMid = 11, cy = Math.round(H / 2);
    var span = W - padL - padR, cell = span / N, bw = Math.max(2, cell * 0.62), maxH = cy - gapMid - 8;
    var up = gmake("hz:up:" + cy + ":" + maxH, function () { var g = x.createLinearGradient(0, cy - gapMid, 0, cy - gapMid - maxH);
      g.addColorStop(0, "#2453c4"); g.addColorStop(0.35, "#3a9dff"); g.addColorStop(0.7, "#8fe6ff"); g.addColorStop(1, "#ffffff"); return g; });
    var dn = gmake("hz:dn:" + cy + ":" + maxH, function () { var g = x.createLinearGradient(0, cy + gapMid, 0, cy + gapMid + maxH);
      g.addColorStop(0, "#2453c4"); g.addColorStop(0.35, "#3a9dff"); g.addColorStop(0.7, "#8fe6ff"); g.addColorStop(1, "#ffffff"); return g; });
    // the bars - each side one fill
    x.fillStyle = up; x.beginPath();
    for (var i = 0; i < N; i++) { var hL = Math.max(bw, st.vL[i] * maxH); pill(x, padL + i * cell + (cell - bw) / 2, cy - gapMid - hL, bw, hL); }
    x.fill();
    x.fillStyle = dn; x.beginPath();
    for (i = 0; i < N; i++) { var hR = Math.max(bw, st.vR[i] * maxH); pill(x, padL + i * cell + (cell - bw) / 2, cy + gapMid, bw, hR); }
    x.fill();
    x.fillStyle = "rgba(255,255,255,0.92)"; x.beginPath();            // peak caps
    for (i = 0; i < N; i++) { var px2 = padL + i * cell + (cell - bw) / 2;
      if (st.pL[i] > 0.04) x.rect(px2, cy - gapMid - st.pL[i] * maxH - 4, bw, 2);
      if (st.pR[i] > 0.04) x.rect(px2, cy + gapMid + st.pR[i] * maxH + 2, bw, 2); }
    x.fill();
    // the horizon: frequency marks along the centre line
    x.font = "9px ui-monospace,monospace"; x.textAlign = "center"; x.textBaseline = "middle"; x.fillStyle = "rgba(207,222,240,0.5)";
    for (var t = 0; t < HZ_TAGS.length; t++) {
      var pos = Math.log(HZ_TAGS[t][0] / lo) / Math.log(hi / lo) * (N - 1);
      x.fillText(HZ_TAGS[t][1], padL + pos * cell + cell / 2, cy);
    }
    x.textAlign = "left"; x.fillStyle = "rgba(127,220,255,0.6)"; x.font = "600 10px sans-serif";
    x.fillText("L", 8, cy - gapMid - 8); x.fillText("R", 8, cy + gapMid + 8);
    x.textBaseline = "alphabetic";
  }

  // ── Soundwave ─────────────────────────────────────────────────────
  function drawSoundwave() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    x.clearRect(0, 0, W, H);
    var N = 28, st = lookBands("_swB", N, 35, 15000, 0.55, 0.13, 0.01);
    var cx = W / 2, cy = H / 2, pad = 20, half = cx - pad, cell = half / N, bw = Math.max(3, cell * 0.56), maxH = Math.min(H * 0.86, H - 16);
    var g = gmake("sw:grad:" + W, function () { var gr = x.createLinearGradient(pad, 0, W - pad, 0);
      gr.addColorStop(0, "#36d6ff"); gr.addColorStop(0.27, "#8f7bff"); gr.addColorStop(0.5, "#ff5c8a");
      gr.addColorStop(0.73, "#8f7bff"); gr.addColorStop(1, "#36d6ff"); return gr; });
    x.fillStyle = g; x.beginPath();                                   // bass in the middle, treble out to each edge
    for (var i = 0; i < N; i++) {
      var hL = Math.max(bw, st.vL[i] * maxH), hR = Math.max(bw, st.vR[i] * maxH);
      pill(x, cx - (i + 1) * cell + (cell - bw) / 2, cy - hL / 2, bw, hL);
      pill(x, cx + i * cell + (cell - bw) / 2, cy - hR / 2, bw, hR);
    }
    x.fill();
    x.globalAlpha = 0.5; x.fillStyle = "#ffffff"; x.beginPath();        // soft peak ticks above and below
    for (i = 0; i < N; i++) {
      var pl = st.pL[i] * maxH / 2, pr = st.pR[i] * maxH / 2, xl = cx - (i + 1) * cell + (cell - bw) / 2, xr = cx + i * cell + (cell - bw) / 2;
      if (pl > bw) { x.rect(xl, cy - pl - 4, bw, 1.5); x.rect(xl, cy + pl + 2.5, bw, 1.5); }
      if (pr > bw) { x.rect(xr, cy - pr - 4, bw, 1.5); x.rect(xr, cy + pr + 2.5, bw, 1.5); }
    }
    x.fill(); x.globalAlpha = 1;
  }

  // ── Radial Burst: spectrum wrapped into a circle ─────────────────
  function drawRadial() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    var dL = fbuf(0);
    var dR = fbuf(1);
    freqAvg(S.analyserL, dL, 0);
    freqAvg(S.analyserR, dR, 1);
    x.clearRect(0, 0, W, H);
    S.plasmaT = (S.plasmaT || 0) + 0.02;

    var cx = W / 2, cy = H / 2;
    var R = Math.min(W, H) * 0.5;
    var inner = R * 0.24, maxLen = R * 0.72;   // peaks reach ~0.96 of the radius
    var used = Math.min(48, dL.length), hasSig = false;
    x.lineCap = "round";

    for (var i = 0; i < used; i++) {
      // alternate L then R around the circle for a stereo feel
      var v = ((i % 2 === 0) ? dL[i] : dR[i]) / 255;
      if (v > 0.01) hasSig = true;
      v = Math.pow(v, 0.7);   // perceptual boost so normal levels fill the circle
      if (v >= S.pkL[i]) S.pkL[i] = v; else S.pkL[i] = Math.max(0, S.pkL[i] - 0.02);

      var ang = (i / used) * Math.PI * 2 - Math.PI / 2;
      var len = inner + v * maxLen;
      var hue = ((i / used) * 280 + S.plasmaT * 30) % 360;
      var col = "hsl(" + Math.round(hue) + ",100%,58%)";

      x.strokeStyle = col; x.lineWidth = 4;
      x.beginPath();
      x.moveTo(cx + Math.cos(ang) * inner, cy + Math.sin(ang) * inner);
      x.lineTo(cx + Math.cos(ang) * len,   cy + Math.sin(ang) * len);
      x.stroke();

      var pl = inner + S.pkL[i] * maxLen;
      x.fillStyle = "#ffffff";
      x.beginPath();
      x.arc(cx + Math.cos(ang) * pl, cy + Math.sin(ang) * pl, 2.5, 0, Math.PI * 2);
      x.fill();
    }
    x.lineCap = "butt";
    x.strokeStyle = "rgba(255,255,255,0.15)"; x.lineWidth = 1;
    x.beginPath(); x.arc(cx, cy, inner - 3, 0, Math.PI * 2); x.stroke();
    S.hasSig = hasSig;
  }

  // ── Dot Matrix: LED dot-panel, columns light bottom-up ───────────
  function drawMatrix() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    var dL = fbuf(0);
    var dR = fbuf(1);
    freqAvg(S.analyserL, dL, 0);
    freqAvg(S.analyserR, dR, 1);
    x.clearRect(0, 0, W, H);

    var cols = 40, rows = 14;
    var cw = W / cols, ch = H / rows;
    var dotR = Math.min(cw, ch) * 0.32;
    var used = Math.min(cols, dL.length), hasSig = false;

    for (var c = 0; c < cols; c++) {
      var bin = Math.floor(c / cols * used);
      var v = (dL[bin] + dR[bin]) / 510;
      if (v > 0.01) hasSig = true;
      var lit = Math.round(v * rows);
      for (var r = 0; r < rows; r++) {
        var fromBottom = rows - r;
        var frac = fromBottom / rows;
        var on = fromBottom <= lit;
        var px = c * cw + cw / 2, py = r * ch + ch / 2;
        var col = frac > 0.8 ? "#ff3366" : frac > 0.55 ? "#ffcc00" : "#00e0ff";
        if (on) {                                      // Cadence: lit dots only - no faint unlit grid
          x.fillStyle = col;                           // Cadence: no glow round the dots
          x.beginPath(); x.arc(px, py, dotR, 0, Math.PI * 2); x.fill();
        }
      }
    }
    S.hasSig = hasSig;
  }

  // ── Waveform Ribbon: layered oscilloscope trace ──────────────────
  function drawWaveform() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    var an = S.analyserW || S.analyserL;
    var n = an.fftSize;
    if (!S.waveBuf || S.waveBuf.length !== n) S.waveBuf = new Uint8Array(n);
    var t = S.waveBuf;
    an.getByteTimeDomainData(t);
    if (silent()) zeroT(t);
    x.clearRect(0, 0, W, H);

    var cy = H / 2, hasSig = false, mid = 128;

    // trigger on a rising zero-crossing so the trace holds still instead of scrolling
    var trig = 0, lim = Math.min(n >> 1, n - 2);
    for (var k = 1; k < lim; k++) { if (t[k-1] < mid && t[k] >= mid) { trig = k; break; } }
    var span = n - trig;

    var pts = 480;
    if (!S.waveY || S.waveY.length !== pts) { S.waveY = new Float32Array(pts); for (var z = 0; z < pts; z++) S.waveY[z] = cy; }
    var sm = 0.5; // frame-to-frame smoothing: higher = calmer

    for (var p = 0; p < pts; p++) {
      var idx = trig + ((p * span / pts) | 0);
      if (idx > n - 1) idx = n - 1;
      var s = (t[idx] - 128) / 128;            // -1..1
      if (s > 0.02 || s < -0.02) hasSig = true;
      var ty = cy + s * cy * 0.82;
      S.waveY[p] = S.waveY[p] * sm + ty * (1 - sm);
    }

    for (var pass = 2; pass >= 0; pass--) {
      var alpha = [0.9, 0.5, 0.25][pass], lw = [2.5, 5, 9][pass], amp = 1 - pass * 0.18;
      x.strokeStyle = "rgba(0,210,255," + alpha + ")";
      x.lineWidth = lw; x.lineJoin = "round"; x.lineCap = "round";
      x.beginPath();
      for (var q = 0; q < pts; q++) {
        var xx = q / (pts - 1) * W;
        var yy = cy + (S.waveY[q] - cy) * amp;
        if (q === 0) x.moveTo(xx, yy); else x.lineTo(xx, yy);
      }
      x.stroke();
    }
    S.hasSig = hasSig;
  }

  // ══════════════════════════════════════════════════════════════════
  //  LEVEL READING (time-domain RMS)
  // ══════════════════════════════════════════════════════════════════
  /* meters and ladders: Cadence's JiveLite-matched level instead of readLevels() */
  function lvlL() { return LEV.L; }
  function lvlR() { return LEV.R; }
  function pkL()  { return LEV.pL; }
  function pkR()  { return LEV.pR; }

  // ══════════════════════════════════════════════════════════════════
  //  LADDERS (6 styles)
  // ══════════════════════════════════════════════════════════════════
  function rr2(x, px, py, w, h, r) {
    x.beginPath();
    if (x.roundRect) x.roundRect(px, py, w, h, r);
    else x.rect(px, py, w, h);
  }

  // Cadence: the row's segments are drawn once, all lit and all unlit, into two small pictures. Each frame then
  // shows the unlit row and the lit part over it (2 pictures + the peak), instead of ~75 separate rounded shapes.
  function segRow(x, px, py, w, h, lvl, pk, colFn, glowOn) {
    var SEG = Math.max(16, Math.floor(w / 13)), gap = 3, sw = (w - gap * (SEG - 1)) / SEG;
    var sc = x.getTransform ? x.getTransform().a : 1, key = S.mode + ":" + w + ":" + h + ":" + sc;
    var lad = S._lad || (S._lad = {}), c = lad[key];
    if (!c) {
      if (Object.keys(lad).length > 8) lad = S._lad = {};
      var mk = function (lit) {
        var cv = document.createElement("canvas"); cv.width = Math.ceil(w * sc); cv.height = Math.ceil(h * sc);
        var g = cv.getContext("2d"); g.scale(sc, sc);
        for (var i = 0; i < SEG; i++) {
          g.fillStyle = lit ? colFn((i + 1) / SEG, true) : "rgba(255,255,255,0.05)";
          rr2(g, i * (sw + gap), 0, sw, h, 2); g.fill();
        }
        return cv;
      };
      c = lad[key] = { off: mk(false), on: mk(true) };
    }
    x.drawImage(c.off, px, py, w, h);
    var k = Math.max(0, Math.min(SEG, Math.floor(lvl * SEG + 1e-9)));        // lit segments: (i+1)/SEG <= lvl
    if (k > 0) { var wk = Math.min(w, k * (sw + gap)); x.drawImage(c.on, 0, 0, wk * sc, c.on.height, px, py, wk, h); }
    if (pk > 0) {
      var pi = Math.round(pk * SEG) - 1;                                  // the segment nearest the held peak
      if (pi >= 0 && pi < SEG) { x.fillStyle = "#ffffff"; rr2(x, px + pi * (sw + gap), py, sw, h, 2); x.fill(); }
    }
  }

  function ladderPair(colFn, glowOn) {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    x.clearRect(0, 0, W, H);
    // Cadence: taller rows when there's room (the full Meters view); the mini box keeps the original sizes
    var big = FULLVIEW;
    var padX = 34, mw = W - padX - 16, rowH = big ? Math.min(75, H * 0.16) : Math.min(30, H * 0.20), gap = big ? Math.round(rowH * 0.55) : 22;
    var yL = H / 2 - gap / 2 - rowH, yR = H / 2 + gap / 2;
    x.fillStyle = "rgba(255,255,255,0.55)"; x.font = big ? "16px sans-serif" : "13px sans-serif";
    x.textBaseline = "middle"; x.textAlign = "left";
    x.fillText("L", 10, yL + rowH / 2);
    x.fillText("R", 10, yR + rowH / 2);
    segRow(x, padX, yL, mw, rowH, lvlL(), pkL(), colFn, glowOn);
    segRow(x, padX, yR, mw, rowH, lvlR(), pkR(), colFn, glowOn);
    x.textBaseline = "alphabetic";
  }

  function drawLED()        { ladderPair(function(f){ return f>0.86?"#ff4d4d":f>0.62?"#ffc233":"#36d17a"; }, true); }
  function drawAmber()      { ladderPair(function(f){ return f>0.86?"#ff5a00":f>0.62?"#ffaa00":"#cc7700"; }, true); }
  function drawNeonLadder() { ladderPair(function(f){ return f>0.86?"#ff4488":f>0.62?"#44ddff":"#0099ff"; }, true); }

  function drawGauge() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    x.clearRect(0, 0, W, H);
    var R = Math.min((W / 2) * 0.32, H * 0.38), cy = H * 0.5;
    function dial(cx, cy, frac, pk, lab) {
      var aS = Math.PI * 0.75, sw = Math.PI * 1.5;
      x.lineCap = "round"; x.lineWidth = Math.max(6, R * 0.16);
      x.strokeStyle = "rgba(255,255,255,0.10)"; x.beginPath(); x.arc(cx, cy, R, aS, aS + sw, false); x.stroke();
      var col = frac > 0.86 ? "#ff4d4d" : frac > 0.62 ? "#ffc233" : "#36d17a";
      glowArc(x, cx, cy, R, Math.max(6, R * 0.16), aS, aS + sw * Math.max(0, Math.min(1, frac)), sw, col, 10, 0.85);
      x.lineCap = "round"; x.lineWidth = Math.max(6, R * 0.16); x.strokeStyle = col;
      x.beginPath(); x.arc(cx, cy, R, aS, aS + sw * Math.max(0, Math.min(1, frac)), false); x.stroke();
      x.lineCap = "butt";
      if (pk > 0) {
        var pa = aS + sw * Math.min(1, pk);
        x.strokeStyle = "#fff"; x.lineWidth = 2;
        x.beginPath(); x.moveTo(cx + Math.cos(pa) * (R - R * 0.16), cy + Math.sin(pa) * (R - R * 0.16));
        x.lineTo(cx + Math.cos(pa) * (R + R * 0.10), cy + Math.sin(pa) * (R + R * 0.10)); x.stroke();
      }
      var na = aS + sw * Math.max(0, Math.min(1, frac));
      glowNeedle(x, cx, cy, na, R * 0.74, 1.2, 0.01, "#ffffff", 6, 0.45);
      x.strokeStyle = "rgba(255,255,255,0.85)"; x.lineWidth = 2;
      x.beginPath(); x.moveTo(cx, cy); x.lineTo(cx + Math.cos(na) * R * 0.74, cy + Math.sin(na) * R * 0.74); x.stroke();
      x.fillStyle = "rgba(255,255,255,0.85)"; x.beginPath(); x.arc(cx, cy, 3.5, 0, Math.PI * 2); x.fill();
      x.fillStyle = "rgba(255,255,255,0.6)"; x.font = "13px sans-serif"; x.textAlign = "center";
      x.fillText(lab, cx, cy + R * 0.52); x.textAlign = "left";
    }
    dial(W / 2 - W * 0.23 * SEPK, cy, lvlL(), pkL(), "L");
    dial(W / 2 + W * 0.23 * SEPK, cy, lvlR(), pkR(), "R");
  }

  function drawVUBar() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    x.clearRect(0, 0, W, H);
    var big = FULLVIEW;                                  // Cadence: taller rows in the full Meters view
    var padX = 42, mw = W - padX - 16, rowH = big ? Math.min(75, H * 0.16) : Math.min(36, H * 0.24), gap = big ? Math.max(28, Math.round(rowH * 0.55)) : 28;
    var yL = H / 2 - gap / 2 - rowH, yR = H / 2 + gap / 2;
    function vuBarRow(px, py, w, h, lvl, pk) {
      x.fillStyle = "#111318"; rr2(x, px, py, w, h, 3); x.fill();
      var bw = Math.max(0, lvl * w);
      if (bw > 0) {
        var g = gmake("vubar:" + px + ":" + w, function () { var gg = x.createLinearGradient(px, 0, px + w, 0);
          gg.addColorStop(0, "#1a6a2a"); gg.addColorStop(0.62, "#2ab040");
          gg.addColorStop(0.75, "#e0a010"); gg.addColorStop(0.86, "#e05010"); gg.addColorStop(1, "#cc1010"); return gg; });
        x.fillStyle = g; rr2(x, px, py, bw, h, 3); x.fill();
      }
      var marks = [-20,-10,-5,0,3].map(VUFRAC), mLabels = ["-20", "-10", "-5", "0", "+3"];   // calibrated (Cadence)
      x.strokeStyle = "rgba(255,255,255,0.35)"; x.lineWidth = 1;
      for (var mi = 0; mi < marks.length; mi++) {
        var mx = px + marks[mi] * w;
        x.beginPath(); x.moveTo(mx, py); x.lineTo(mx, py + h); x.stroke();
        x.fillStyle = "rgba(255,255,255,0.5)"; x.font = "9px sans-serif";
        x.textAlign = "center"; x.fillText(mLabels[mi], mx, py - 3);
      }
      if (pk > 0) { x.fillStyle = "#ffffff"; x.fillRect(px + Math.min(1, pk) * w - 2, py, 2, h); }
    }
    x.fillStyle = "rgba(255,255,255,0.55)"; x.font = big ? "16px sans-serif" : "13px sans-serif"; x.textBaseline = "middle"; x.textAlign = "left";
    x.fillText("L", 12, yL + rowH / 2); x.fillText("R", 12, yR + rowH / 2);
    vuBarRow(padX, yL, mw, rowH, lvlL(), pkL());
    vuBarRow(padX, yR, mw, rowH, lvlR(), pkR());
    x.textBaseline = "alphabetic"; x.textAlign = "left";
  }

  // ── Mirror ladder: segments light from the CENTRE outward to both ──
  //  ends (louder pushes toward the red edges) instead of left-to-right.
  function mirrorRow(x, px, py, w, h, lvl, pk) {
    var HALF = 10, cx = px + w / 2, gap = 3, sw = (w / 2 - gap * HALF) / HALF;
    for (var i = 0; i < HALF; i++) {
      var frac = (i + 1) / HALF, on = frac <= lvl;
      var col = frac > 0.86 ? "#ff4d4d" : frac > 0.62 ? "#ffc233" : "#36d17a";
      var xr = cx + gap / 2 + i * (sw + gap);
      var xl = cx - gap / 2 - sw - i * (sw + gap);
      x.fillStyle = on ? col : "rgba(255,255,255,0.05)";
      rr2(x, xr, py, sw, h, 2); x.fill(); rr2(x, xl, py, sw, h, 2); x.fill();
      if (pk > 0 && Math.abs(frac - pk) < 0.5 / HALF) {
        x.fillStyle = "#ffffff"; rr2(x, xr, py, sw, h, 2); x.fill(); rr2(x, xl, py, sw, h, 2); x.fill();
      }
    }
  }
  function drawMirrorLadder() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    x.clearRect(0, 0, W, H);
    var padX = 34, mw = W - padX - 16, rowH = Math.min(30, H * 0.20), gap = 22;
    var yL = H / 2 - gap / 2 - rowH, yR = H / 2 + gap / 2;
    x.fillStyle = "rgba(255,255,255,0.55)"; x.font = "13px sans-serif";
    x.textBaseline = "middle"; x.textAlign = "left";
    x.fillText("L", 10, yL + rowH / 2); x.fillText("R", 10, yR + rowH / 2);
    mirrorRow(x, padX, yL, mw, rowH, lvlL(), pkL());
    mirrorRow(x, padX, yR, mw, rowH, lvlR(), pkR());
    x.textBaseline = "alphabetic";
  }

  // ── Dots ladder: a row of round LED dots instead of rectangular ──
  //  segments; green/amber/red with a white peak dot.
  function dotRow(x, px, cy, w, lvl, pk) {
    var N = Math.max(14, Math.floor(w / 22)), gap = w / (N - 1), r = Math.min(7, gap * 0.32);
    for (var i = 0; i < N; i++) {
      var frac = (i + 1) / N, on = frac <= lvl;
      var col = frac > 0.86 ? "#ff4d4d" : frac > 0.62 ? "#ffc233" : "#36d17a";
      var dx = px + i * gap;
      x.beginPath(); x.arc(dx, cy, r, 0, 6.2832);
      x.fillStyle = on ? col : "rgba(255,255,255,0.06)"; x.fill();
      if (pk > 0 && Math.abs(frac - pk) < 0.5 / N) {
        x.fillStyle = "#ffffff"; x.beginPath(); x.arc(dx, cy, r, 0, 6.2832); x.fill();
      }
    }
  }
  function drawDotLadder() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    x.clearRect(0, 0, W, H);
    var padX = 34, mw = W - padX - 16, gap = 22, rowH = Math.min(30, H * 0.20);
    var yL = H / 2 - gap / 2 - rowH, yR = H / 2 + gap / 2;
    x.fillStyle = "rgba(255,255,255,0.55)"; x.font = "13px sans-serif";
    x.textBaseline = "middle"; x.textAlign = "left";
    x.fillText("L", 10, yL + rowH / 2); x.fillText("R", 10, yR + rowH / 2);
    dotRow(x, padX, yL + rowH / 2, mw, lvlL(), pkL());
    dotRow(x, padX, yR + rowH / 2, mw, lvlR(), pkR());
    x.textBaseline = "alphabetic";
  }

  // ══════════════════════════════════════════════════════════════════
  //  PREMIUM LADDERS (Halo · Tach · Blue VU · Studio Dial · Precision PPM)
  // ══════════════════════════════════════════════════════════════════
  function zoneC(f){ return f > 0.86 ? "#ff5a5a" : f > 0.62 ? "#ffbe3d" : "#34d27a"; }

  // ── colour ramps + shared dial helpers (Tach recolour / Studio II / EV Pulse) ──
  function lerpN(a, b, t){ return a + (b - a) * t; }
  function mixC(c1, c2, t){ return [Math.round(lerpN(c1[0],c2[0],t)), Math.round(lerpN(c1[1],c2[1],t)), Math.round(lerpN(c1[2],c2[2],t))]; }
  function rgbC(c){ return "rgb(" + c[0] + "," + c[1] + "," + c[2] + ")"; }
  function rgbaC(c, a){ return "rgba(" + c[0] + "," + c[1] + "," + c[2] + "," + a + ")"; }
  var TACH_LO = [0,255,156], TACH_MID = [0,229,255], TACH_HI = [74,160,255];   // green -> cyan -> blue
  function tealZone(f){ return f < 0.6 ? mixC(TACH_LO, TACH_MID, f/0.6) : mixC(TACH_MID, TACH_HI, (f-0.6)/0.4); }
  var EVC_G = [46,224,106], EVC_A = [255,194,58], EVC_R = [255,59,48];          // green -> amber -> red
  function evCol(f){ return f < 0.5 ? mixC(EVC_G, EVC_A, f/0.5) : mixC(EVC_A, EVC_R, (f-0.5)/0.5); }

  function fullBevel(x, cx, cy, R) {
    var TAU = Math.PI * 2, bz = R * 1.18, lw = R * 0.16;
    x.lineWidth = lw; x.lineCap = "butt";
    x.strokeStyle = "#2c2f35"; x.beginPath(); x.arc(cx, cy, bz, 0, TAU); x.stroke();
    x.strokeStyle = "rgba(150,160,175,0.55)"; x.lineWidth = lw * 0.6;
    x.beginPath(); x.arc(cx, cy, bz, Math.PI * 1.12, Math.PI * 1.88); x.stroke();
    x.strokeStyle = "rgba(0,0,0,0.55)"; x.beginPath(); x.arc(cx, cy, bz, Math.PI * 0.12, Math.PI * 0.88); x.stroke();
    x.lineWidth = 1.2; x.strokeStyle = "rgba(255,255,255,0.14)";
    x.beginPath(); x.arc(cx, cy, bz - lw * 0.5, 0, TAU); x.stroke();
  }
  function faceGlass(x, cx, cy, R) {
    var fg = gmake("face:" + cx + ":" + cy + ":" + R, function () { var g = x.createRadialGradient(cx - R * 0.3, cy - R * 0.3, R * 0.1, cx, cy, R * 1.05);
      g.addColorStop(0, "#202329"); g.addColorStop(1, "#0a0b0d"); return g; });
    x.fillStyle = fg; x.beginPath(); x.arc(cx, cy, R * 1.05, 0, Math.PI * 2); x.fill();
  }
  function sheenGlass(x, cx, cy, R) {
    var TAU = Math.PI * 2;
    x.save(); x.beginPath(); x.arc(cx, cy, R * 1.05, 0, TAU); x.clip();
    var sgr = gmake("sheen:" + cx + ":" + cy + ":" + R, function () { var g = x.createLinearGradient(cx - R, cy - R, cx, cy);
      g.addColorStop(0, "rgba(255,255,255,0.16)"); g.addColorStop(1, "rgba(255,255,255,0)"); return g; });
    x.fillStyle = sgr; x.beginPath(); x.arc(cx, cy - R * 0.3, R * 0.85, Math.PI, TAU); x.fill(); x.restore();
  }
  function hubDot(x, cx, cy) {
    var hg = gmake("hub:" + cx + ":" + cy, function () { var g = x.createRadialGradient(cx - 2, cy - 2, 1, cx, cy, 7);
      g.addColorStop(0, "#dfe6ef"); g.addColorStop(1, "#6b7079"); return g; });
    x.fillStyle = hg; x.beginPath(); x.arc(cx, cy, 6, 0, Math.PI * 2); x.fill();
  }
  function readoutBox(x, cx, cy, R, txt, col) {
    rrp3(x, cx - 19, cy + R * 0.42, 38, 15, 3); x.fillStyle = "#060808"; x.fill();
    x.strokeStyle = "rgba(255,255,255,0.12)"; x.lineWidth = 1; x.stroke();
    x.fillStyle = col; x.font = "10px ui-monospace,monospace"; x.textAlign = "center";
    x.fillText(txt, cx, cy + R * 0.42 + 11);
  }
  function rrp3(x, px, py, w, h, r) {
    r = Math.min(r, w / 2, h / 2);
    x.beginPath(); x.moveTo(px + r, py);
    x.arcTo(px + w, py, px + w, py + h, r);
    x.arcTo(px + w, py + h, px, py + h, r);
    x.arcTo(px, py + h, px, py, r);
    x.arcTo(px, py, px + w, py, r); x.closePath();
  }
  function ndl(x, cx, cy, a, len, bw, tail, col) {
    var ux = Math.cos(a), uy = Math.sin(a), wx = -uy, wy = ux;
    x.fillStyle = col; x.beginPath();
    x.moveTo(cx + ux * len, cy + uy * len);
    x.lineTo(cx + wx * bw, cy + wy * bw);
    x.lineTo(cx - ux * tail + wx * bw * 0.6, cy - uy * tail + wy * bw * 0.6);
    x.lineTo(cx - ux * tail - wx * bw * 0.6, cy - uy * tail - wy * bw * 0.6);
    x.lineTo(cx - wx * bw, cy - wy * bw); x.closePath(); x.fill();
  }
  // ── Cadence: soft glows for the dials, drawn ONCE into small pictures (the halo only) and then just placed
  //    each frame - no live blur. Arcs are trimmed to the level; needle halos are turned to the needle's angle.
  var GLOW = {};
  function glowKeep(k, make) { var c = GLOW[k]; if (!c) { if (Object.keys(GLOW).length > 80) GLOW = {}; c = GLOW[k] = make(); } return c; }
  function haloPic(wC, hC, sc, blur, col, draw) {
    var cv = document.createElement("canvas"); cv.width = Math.ceil(wC * sc); cv.height = Math.ceil(hC * sc);
    var g = cv.getContext("2d"), OFF = wC + hC + blur * 4;
    g.scale(sc, sc); g.translate(-OFF, 0);                           // the shape itself lands off the picture...
    g.shadowColor = col; g.shadowBlur = blur * sc; g.shadowOffsetX = OFF * sc;   // ...only its soft shadow lands on it
    draw(g); return cv;
  }
  function glowArc(x, cx, cy, r, lw, a0, a1, aFull, col, blur, alpha) {
    if (!(a1 > a0)) return;
    var sc = x.getTransform ? x.getTransform().a : 1, half = r + lw / 2 + blur * 2;
    var cv = glowKeep("arc:" + [r, lw, a0, aFull, col, blur, sc].join(":"), function () {
      return haloPic(half * 2, half * 2, sc, blur, col, function (g) {
        g.lineCap = "round"; g.lineWidth = lw; g.strokeStyle = col; g.beginPath(); g.arc(half, half, r, a0, a0 + aFull); g.stroke(); }); });
    var m0 = (lw / 2 + blur * 2.5) / r;                                // the start: the picture's own rounded end
    x.save(); x.beginPath(); x.moveTo(cx, cy); x.arc(cx, cy, half, a0 - m0, a1); x.closePath(); x.clip();
    x.globalAlpha = alpha; x.drawImage(cv, cx - half, cy - half, half * 2, half * 2); x.restore();
    // the moving end: the glow of a rounded tip, only on the far side of the level line
    var dr = lw / 2 + blur * 2, dot = glowKeep("dot:" + [lw, col, blur, sc].join(":"), function () {
      return haloPic(dr * 2, dr * 2, sc, blur, col, function (g) { g.fillStyle = col; g.beginPath(); g.arc(dr, dr, lw / 2, 0, Math.PI * 2); g.fill(); }); });
    var ex = cx + Math.cos(a1) * r, ey = cy + Math.sin(a1) * r;
    x.save(); x.beginPath(); x.moveTo(cx, cy); x.arc(cx, cy, half, a1, a1 + Math.PI / 2); x.closePath(); x.clip();
    x.globalAlpha = alpha; x.drawImage(dot, ex - dr, ey - dr, dr * 2, dr * 2); x.restore();
  }
  function glowNeedle(x, cx, cy, a, len, bw, tail, col, blur, alpha) {
    var sc = x.getTransform ? x.getTransform().a : 1, pad = blur * 2 + bw, w = len + tail + pad * 2, h = (bw + pad) * 2;
    var cv = glowKeep("ndl:" + [len, bw, tail, col, blur, sc].join(":"), function () {
      return haloPic(w, h, sc, blur, col, function (g) { ndl(g, pad + tail, h / 2, 0, len, bw, tail, col); }); });
    x.save(); x.translate(cx, cy); x.rotate(a); x.globalAlpha = alpha; x.drawImage(cv, -(pad + tail), -h / 2, w, h); x.restore();
  }
  function evStep(f) { return rgbC(evCol(Math.round(Math.max(0, Math.min(1, f)) * 12) / 12)); }   // glow colour in 12 steps
  function dbS(f) {
    var d = 20 * Math.log(Math.max(0.0001, f)) / Math.LN10;
    if (d < -60) d = -60;
    return (d > 0 ? "+" : "") + d.toFixed(1);
  }

  function drawHalo() {
    var x = ctx2d, W = canvas.width, H = canvas.height, TAU = Math.PI * 2;
    x.clearRect(0, 0, W, H);
    var R = Math.min((W / 2) * 0.34, H * 0.42), cy = H * 0.5, AS = Math.PI * 0.75, SW = Math.PI * 1.5;
    function d(cx, frac, pk, lab) {
      x.lineCap = "round"; x.lineWidth = Math.max(9, R * 0.24);
      x.strokeStyle = "rgba(255,255,255,0.07)"; x.beginPath(); x.arc(cx, cy, R, AS, AS + SW); x.stroke();
      var c = zoneC(frac); x.strokeStyle = c; 
      x.beginPath(); x.arc(cx, cy, R, AS, AS + SW * frac); x.stroke(); 
      x.lineWidth = Math.max(2, R * 0.05); x.strokeStyle = "rgba(255,255,255,0.06)";
      x.beginPath(); x.arc(cx, cy, R * 0.78, AS, AS + SW * frac); x.stroke();
      x.lineWidth = 1; x.strokeStyle = "rgba(255,255,255,0.10)";
      x.beginPath(); x.arc(cx, cy, R * 1.20, AS, AS + SW); x.stroke();
      if (pk > 0) {
        var pa = AS + SW * Math.min(1, pk); x.fillStyle = "#fff"; 
        x.beginPath(); x.arc(cx + Math.cos(pa) * R * 1.20, cy + Math.sin(pa) * R * 1.20, 3, 0, TAU); x.fill(); 
      }
      x.lineCap = "butt";
      x.fillStyle = "rgba(255,255,255,0.9)"; x.font = "600 19px sans-serif"; x.textAlign = "center"; x.textBaseline = "middle";
      x.fillText(lab, cx, cy); x.textBaseline = "alphabetic";
    }
    d(W / 2 - W * 0.23 * SEPK, lvlL(), pkL(), "L"); d(W / 2 + W * 0.23 * SEPK, lvlR(), pkR(), "R");
  }

  function drawTach() {
    var x = ctx2d, W = canvas.width, H = canvas.height, TAU = Math.PI * 2;
    x.clearRect(0, 0, W, H);
    var R = Math.min((W / 2) * 0.34, H * 0.40), cy = H * 0.66, aS = Math.PI, sw = Math.PI;
    function d(cx, frac, pk, lab) {
      x.lineCap = "round"; x.lineWidth = Math.max(7, R * 0.18);
      x.strokeStyle = "rgba(0,229,255,0.09)"; x.beginPath(); x.arc(cx, cy, R, aS, aS + sw); x.stroke();
      x.strokeStyle = "rgba(0,255,210,0.28)"; x.beginPath(); x.arc(cx, cy, R, aS + sw * 0.82, aS + sw); x.stroke();
      var c = rgbC(tealZone(frac)); x.strokeStyle = c; 
      x.beginPath(); x.arc(cx, cy, R, aS, aS + sw * frac); x.stroke(); x.lineCap = "butt";
      x.fillStyle = "rgba(220,235,245,0.55)"; x.font = "9px sans-serif"; x.textAlign = "center";
      for (var t = 0; t <= 6; t++) {
        var a = aS + sw * (t / 6);
        x.strokeStyle = "rgba(0,229,255,0.4)"; x.lineWidth = 1.5; x.beginPath();
        x.moveTo(cx + Math.cos(a) * (R + R * 0.10), cy + Math.sin(a) * (R + R * 0.10));
        x.lineTo(cx + Math.cos(a) * (R + R * 0.20), cy + Math.sin(a) * (R + R * 0.20)); x.stroke();
        x.fillText(t, cx + Math.cos(a) * (R + R * 0.34), cy + Math.sin(a) * (R + R * 0.34) + 3);
      }
      var na = aS + sw * Math.max(0, Math.min(1, frac));
      x.strokeStyle = "#00ffd0"; x.lineWidth = 2.5; x.lineCap = "round";
      x.beginPath(); x.moveTo(cx - Math.cos(na) * R * 0.14, cy - Math.sin(na) * R * 0.14);
      x.lineTo(cx + Math.cos(na) * R * 0.88, cy + Math.sin(na) * R * 0.88); x.stroke(); x.lineCap = "butt"; 
      x.fillStyle = "rgba(235,250,255,0.95)"; x.beginPath(); x.arc(cx, cy, 4.5, 0, TAU); x.fill();
      x.fillStyle = "rgba(220,235,245,0.6)"; x.font = "12px sans-serif"; x.fillText(lab, cx, cy + R * 0.40);
    }
    d(W / 2 - W * 0.23 * SEPK, lvlL(), pkL(), "L"); d(W / 2 + W * 0.23 * SEPK, lvlR(), pkR(), "R");
  }

  function bvuCore(c0, c1, c2) {
    var x = ctx2d, W = canvas.width, H = canvas.height, TAU = Math.PI * 2;
    x.clearRect(0, 0, W, H);
    function face(fx, fw, frac, pk, lab) {
      var availH = H - 30;
      var fh = Math.min(availH, fw * 0.66), fy = 8 + (availH - fh) / 2, cx = fx + fw / 2;
      rrp3(x, fx, fy, fw, fh, 8);
      var bgr = x.createRadialGradient(cx, fy + fh * 0.62, fh * 0.1, cx, fy + fh * 0.62, fh * 0.95);
      bgr.addColorStop(0, c0); bgr.addColorStop(0.55, c1); bgr.addColorStop(1, c2);
      x.fillStyle = bgr; x.fill();
      x.save(); rrp3(x, fx, fy, fw, fh, 8); x.clip();
      var sh = x.createLinearGradient(0, fy, 0, fy + fh * 0.5);
      sh.addColorStop(0, "rgba(255,255,255,0.30)"); sh.addColorStop(1, "rgba(255,255,255,0)");
      x.fillStyle = sh; x.fillRect(fx, fy, fw, fh * 0.5); x.restore();
      x.lineWidth = 1.5; x.strokeStyle = "rgba(220,232,255,0.55)"; rrp3(x, fx, fy, fw, fh, 8); x.stroke();
      var half = 0.30 * Math.PI, pad = 8, sw = half * 2, aS = -Math.PI / 2 - half;
      var Ra = Math.min(fh * 0.78, (fw / 2 - pad) / Math.sin(half));
      var tail = Ra * 0.14;
      var pvx = cx, pvy = fy + fh * 0.94;
      var majors = [[0, "-20"], [0.3, "-10"], [0.55, "-5"], [0.78, "0"], [1, "+3"]];
      x.strokeStyle = "rgba(255,255,255,0.85)"; x.lineWidth = 1.5;
      x.beginPath(); x.arc(pvx, pvy, Ra, aS, aS + sw * 0.78); x.stroke();
      x.strokeStyle = "#ff5a5a"; x.beginPath(); x.arc(pvx, pvy, Ra, aS + sw * 0.78, aS + sw); x.stroke();
      for (var i = 0; i <= 20; i++) {
        var f = i / 20, a = aS + sw * f, r0 = Ra - (i % 5 === 0 ? 7 : 4);
        x.strokeStyle = f >= 0.78 ? "rgba(255,150,150,0.9)" : "rgba(255,255,255,0.6)"; x.lineWidth = 1;
        x.beginPath(); x.moveTo(pvx + Math.cos(a) * r0, pvy + Math.sin(a) * r0);
        x.lineTo(pvx + Math.cos(a) * Ra, pvy + Math.sin(a) * Ra); x.stroke();
      }
      x.font = "8px sans-serif"; x.textAlign = "center";
      for (var j = 0; j < majors.length; j++) {
        var mm = majors[j], a2 = aS + sw * mm[0];
        x.fillStyle = mm[0] >= 0.78 ? "#ffb0b0" : "rgba(255,255,255,0.85)";
        x.fillText(mm[1], pvx + Math.cos(a2) * (Ra - 15), pvy + Math.sin(a2) * (Ra - 15) + 3);
      }
      x.fillStyle = "rgba(255,255,255,0.9)"; x.font = "italic 9px Georgia,serif";
      x.fillText("VU", pvx, pvy - Ra * 0.30);
      var na = aS + sw * Math.max(0, Math.min(1, frac));
      ndl(x, pvx, pvy, na, Ra * 0.93, 2.2, tail, "#0b1626");
      x.fillStyle = "#cfe2ff"; x.beginPath(); x.arc(pvx, pvy, 3, 0, TAU); x.fill();
      x.fillStyle = "rgba(255,255,255,0.55)"; x.font = "12px sans-serif"; x.fillText(lab, cx, Math.min(H - 4, fy + fh + 14));
    }
    face(8, W * 0.5 - 14, lvlL(), pkL(), "L");
    face(W * 0.5 + 6, W * 0.5 - 14, lvlR(), pkR(), "R");
  }
  function drawBVU()  { bvuCore("#3a97ff", "#1357b0", "#0a2750"); }
  function drawBVUG() { bvuCore("#43d98a", "#138a4a", "#06331d"); }
  function drawBVUA() { bvuCore("#ffd45a", "#cf8f16", "#3f2906"); }
  function drawBVUP() { bvuCore("#bb86ff", "#6a34c0", "#220a47"); }

  function drawDial() {
    var x = ctx2d, W = canvas.width, H = canvas.height, TAU = Math.PI * 2;
    x.clearRect(0, 0, W, H);
    var cy = H * 0.50, R = Math.min((W / 2) * 0.34, H * 0.42), aS = Math.PI * 0.75, sw = Math.PI * 1.5;
    function d(cx, frac, pk, lab) {
      var bz = R * 1.18; x.lineWidth = R * 0.14;
      x.strokeStyle = "#3a3d42"; x.beginPath(); x.arc(cx, cy, bz, Math.PI * 0.75, Math.PI * 1.75); x.stroke();
      x.strokeStyle = "#15171a"; x.beginPath(); x.arc(cx, cy, bz, Math.PI * 1.75, Math.PI * 2.75); x.stroke();
      var fg = gmake("face:" + cx + ":" + cy + ":" + R, function () { var g = x.createRadialGradient(cx - R * 0.3, cy - R * 0.3, R * 0.1, cx, cy, R * 1.05);
        g.addColorStop(0, "#202329"); g.addColorStop(1, "#0a0b0d"); return g; });
      x.fillStyle = fg; x.beginPath(); x.arc(cx, cy, R * 1.05, 0, TAU); x.fill();
      for (var i = 0; i <= 50; i++) {
        var f = i / 50, a = aS + sw * f, maj = i % 5 === 0, r0 = R - (maj ? 9 : 5);
        x.strokeStyle = maj ? "rgba(255,255,255,0.6)" : "rgba(255,255,255,0.22)"; x.lineWidth = maj ? 1.3 : 0.8;
        x.beginPath(); x.moveTo(cx + Math.cos(a) * r0, cy + Math.sin(a) * r0);
        x.lineTo(cx + Math.cos(a) * R, cy + Math.sin(a) * R); x.stroke();
      }
      x.lineWidth = R * 0.07; x.lineCap = "round";
      x.strokeStyle = "#ffbe3d"; x.beginPath(); x.arc(cx, cy, R * 0.80, aS + sw * 0.62, aS + sw * 0.86); x.stroke();
      x.strokeStyle = "#ff5a5a"; x.beginPath(); x.arc(cx, cy, R * 0.80, aS + sw * 0.86, aS + sw); x.stroke(); x.lineCap = "butt";
      var na = aS + sw * Math.max(0, Math.min(1, frac));
      glowNeedle(x, cx, cy, na, R * 0.82, 2.6, R * 0.20, "#e8eef6", 8, 0.5);
      ndl(x, cx, cy, na, R * 0.82, 2.6, R * 0.20, "#e8eef6");
      x.fillStyle = "#ff5a5a"; x.beginPath();
      x.arc(cx + Math.cos(na) * R * 0.82, cy + Math.sin(na) * R * 0.82, 2.4, 0, TAU); x.fill();
      var hg = gmake("hub:" + cx + ":" + cy, function () { var g = x.createRadialGradient(cx - 2, cy - 2, 1, cx, cy, 7);
        g.addColorStop(0, "#dfe6ef"); g.addColorStop(1, "#6b7079"); return g; });
      x.fillStyle = hg; x.beginPath(); x.arc(cx, cy, 6, 0, TAU); x.fill();
      x.save(); x.beginPath(); x.arc(cx, cy, R * 1.05, 0, TAU); x.clip();
      var sgr = gmake("sheen:" + cx + ":" + cy + ":" + R, function () { var g = x.createLinearGradient(cx - R, cy - R, cx, cy);
        g.addColorStop(0, "rgba(255,255,255,0.16)"); g.addColorStop(1, "rgba(255,255,255,0)"); return g; });
      x.fillStyle = sgr; x.beginPath(); x.arc(cx, cy - R * 0.3, R * 0.85, Math.PI, TAU); x.fill(); x.restore();
      rrp3(x, cx - 19, cy + R * 0.42, 38, 15, 3); x.fillStyle = "#060808"; x.fill();
      x.strokeStyle = "rgba(255,255,255,0.12)"; x.lineWidth = 1; x.stroke();
      x.fillStyle = zoneC(frac); x.font = "10px ui-monospace,monospace"; x.textAlign = "center";
      x.fillText(dbS(frac), cx, cy + R * 0.42 + 11);
      x.fillStyle = "rgba(255,255,255,0.55)"; x.font = "12px sans-serif"; x.fillText(lab, cx, cy - R * 0.46);
    }
    d(W / 2 - W * 0.23 * SEPK, lvlL(), pkL(), "L"); d(W / 2 + W * 0.23 * SEPK, lvlR(), pkR(), "R");
  }

  function drawChrono() {
    var x = ctx2d, W = canvas.width, H = canvas.height, TAU = Math.PI * 2;
    x.clearRect(0, 0, W, H);
    var cy = H * 0.50, R = Math.min((W / 2) * 0.34, H * 0.42), aS = Math.PI * 0.75, sw = Math.PI * 1.5;
    function d(cx, frac, pk, lab) {
      var bz = R * 1.18; x.lineWidth = R * 0.14;
      x.strokeStyle = "#3a3d42"; x.beginPath(); x.arc(cx, cy, bz, Math.PI * 0.75, Math.PI * 1.75); x.stroke();
      x.strokeStyle = "#15171a"; x.beginPath(); x.arc(cx, cy, bz, Math.PI * 1.75, Math.PI * 2.75); x.stroke();
      var fg = gmake("face:" + cx + ":" + cy + ":" + R, function () { var g = x.createRadialGradient(cx - R * 0.3, cy - R * 0.3, R * 0.1, cx, cy, R * 1.05);
        g.addColorStop(0, "#202329"); g.addColorStop(1, "#0a0b0d"); return g; });
      x.fillStyle = fg; x.beginPath(); x.arc(cx, cy, R * 1.05, 0, TAU); x.fill();
      for (var i = 0; i <= 60; i++) {
        var f = i / 60, a = aS + sw * f, maj = i % 5 === 0, r0 = R - (maj ? 9 : 5);
        x.strokeStyle = maj ? "rgba(255,255,255,0.55)" : "rgba(255,255,255,0.18)"; x.lineWidth = maj ? 1.2 : 0.7;
        x.beginPath(); x.moveTo(cx + Math.cos(a) * r0, cy + Math.sin(a) * r0);
        x.lineTo(cx + Math.cos(a) * R, cy + Math.sin(a) * R); x.stroke();
      }
      x.lineCap = "round"; x.lineWidth = 2.4; x.strokeStyle = "rgba(220,235,255,0.9)";
      for (var m = 0; m <= 12; m++) {
        var ba = aS + sw * (m / 12);
        x.beginPath(); x.moveTo(cx + Math.cos(ba) * R * 0.86, cy + Math.sin(ba) * R * 0.86);
        x.lineTo(cx + Math.cos(ba) * R * 0.95, cy + Math.sin(ba) * R * 0.95); x.stroke();
      }
      var col = zoneC(frac);
      glowArc(x, cx, cy, R * 0.60, R * 0.09, aS, aS + sw * Math.max(0, Math.min(1, frac)), sw, col, 10, 0.85);
      x.lineWidth = R * 0.09; x.strokeStyle = col;
      x.beginPath(); x.arc(cx, cy, R * 0.60, aS, aS + sw * Math.max(0, Math.min(1, frac))); x.stroke();
      x.lineCap = "butt";
      if (pk > 0) {
        var pa = aS + sw * Math.min(1, pk); x.strokeStyle = "#fff"; x.lineWidth = 2;
        x.beginPath(); x.moveTo(cx + Math.cos(pa) * (R - 12), cy + Math.sin(pa) * (R - 12));
        x.lineTo(cx + Math.cos(pa) * R, cy + Math.sin(pa) * R); x.stroke();
      }
      var na = aS + sw * Math.max(0, Math.min(1, frac));
      glowNeedle(x, cx, cy, na, R * 0.78, 2.4, R * 0.18, "#e8eef6", 8, 0.5);
      ndl(x, cx, cy, na, R * 0.78, 2.4, R * 0.18, "#e8eef6");
      var hg = gmake("hub:" + cx + ":" + cy, function () { var g = x.createRadialGradient(cx - 2, cy - 2, 1, cx, cy, 7);
        g.addColorStop(0, "#dfe6ef"); g.addColorStop(1, "#6b7079"); return g; });
      x.fillStyle = hg; x.beginPath(); x.arc(cx, cy, 6, 0, TAU); x.fill();
      x.save(); x.beginPath(); x.arc(cx, cy, R * 1.05, 0, TAU); x.clip();
      var sgr = gmake("sheen:" + cx + ":" + cy + ":" + R, function () { var g = x.createLinearGradient(cx - R, cy - R, cx, cy);
        g.addColorStop(0, "rgba(255,255,255,0.16)"); g.addColorStop(1, "rgba(255,255,255,0)"); return g; });
      x.fillStyle = sgr; x.beginPath(); x.arc(cx, cy - R * 0.3, R * 0.85, Math.PI, TAU); x.fill(); x.restore();
      rrp3(x, cx - 19, cy + R * 0.42, 38, 15, 3); x.fillStyle = "#060808"; x.fill();
      x.strokeStyle = "rgba(255,255,255,0.12)"; x.lineWidth = 1; x.stroke();
      x.fillStyle = col; x.font = "10px ui-monospace,monospace"; x.textAlign = "center";
      x.fillText(dbS(frac), cx, cy + R * 0.42 + 11);
      x.fillStyle = "rgba(255,255,255,0.55)"; x.font = "12px sans-serif"; x.fillText(lab, cx, cy - R * 0.46);
    }
    d(W / 2 - W * 0.23 * SEPK, lvlL(), pkL(), "L"); d(W / 2 + W * 0.23 * SEPK, lvlR(), pkR(), "R");
  }

  function drawStudio2() {
    var x = ctx2d, W = canvas.width, H = canvas.height, TAU = Math.PI * 2;
    x.clearRect(0, 0, W, H);
    var cy = H * 0.50, R = Math.min((W / 2) * 0.34, H * 0.42), aS = Math.PI * 0.75, sw = Math.PI * 1.5;
    function d(cx, frac, pk, lab) {
      fullBevel(x, cx, cy, R);
      faceGlass(x, cx, cy, R);
      for (var i = 0; i <= 50; i++) {
        var f = i / 50, a = aS + sw * f, maj = i % 5 === 0, r0 = R - (maj ? 9 : 5);
        x.strokeStyle = maj ? "rgba(255,255,255,0.6)" : "rgba(255,255,255,0.22)"; x.lineWidth = maj ? 1.3 : 0.8;
        x.beginPath(); x.moveTo(cx + Math.cos(a) * r0, cy + Math.sin(a) * r0);
        x.lineTo(cx + Math.cos(a) * R, cy + Math.sin(a) * R); x.stroke();
      }
      x.lineWidth = R * 0.07; x.lineCap = "round";
      x.strokeStyle = "#ffbe3d"; x.beginPath(); x.arc(cx, cy, R * 0.80, aS + sw * 0.62, aS + sw * 0.86); x.stroke();
      x.strokeStyle = "#ff5a5a"; x.beginPath(); x.arc(cx, cy, R * 0.80, aS + sw * 0.86, aS + sw); x.stroke(); x.lineCap = "butt";
      var na = aS + sw * Math.max(0, Math.min(1, frac));
      var nc = evCol(frac), ncs = rgbC(nc);
      glowNeedle(x, cx, cy, na, R * 0.82, 2.6, R * 0.20, evStep(frac), 9, 0.8);
      ndl(x, cx, cy, na, R * 0.82, 2.6, R * 0.20, ncs);
      x.fillStyle = rgbaC(mixC(nc, [255,255,255], 0.4), 0.95); x.beginPath();
      x.arc(cx + Math.cos(na) * R * 0.82, cy + Math.sin(na) * R * 0.82, 2.4, 0, TAU); x.fill();
      hubDot(x, cx, cy); sheenGlass(x, cx, cy, R);
      readoutBox(x, cx, cy, R, dbS(frac), zoneC(frac));
      x.fillStyle = "rgba(255,255,255,0.55)"; x.font = "12px sans-serif"; x.textAlign = "center";
      x.fillText(lab, cx, cy - R * 0.46);
    }
    d(W / 2 - W * 0.23 * SEPK, lvlL(), pkL(), "L"); d(W / 2 + W * 0.23 * SEPK, lvlR(), pkR(), "R");
  }

  function drawEVPulse() {
    var x = ctx2d, W = canvas.width, H = canvas.height, TAU = Math.PI * 2;
    x.clearRect(0, 0, W, H);
    var cy = H * 0.50, R = Math.min((W / 2) * 0.34, H * 0.42), aS = Math.PI * 0.75, sw = Math.PI * 1.5;
    var tms = (window.performance && performance.now) ? performance.now() : Date.now();
    function d(cx, frac, pk, lab) {
      fullBevel(x, cx, cy, R);
      faceGlass(x, cx, cy, R);
      for (var i = 0; i <= 60; i++) {
        var f = i / 60, a = aS + sw * f, maj = i % 5 === 0, r0 = R - (maj ? 9 : 5);
        x.strokeStyle = maj ? "rgba(255,255,255,0.5)" : "rgba(255,255,255,0.16)"; x.lineWidth = maj ? 1.2 : 0.7;
        x.beginPath(); x.moveTo(cx + Math.cos(a) * r0, cy + Math.sin(a) * r0);
        x.lineTo(cx + Math.cos(a) * R, cy + Math.sin(a) * R); x.stroke();
      }
      var c = evCol(frac), cs = rgbC(c);
      glowArc(x, cx, cy, R * 0.80, R * 0.09, aS, aS + sw * Math.max(0, Math.min(1, frac)), sw, evStep(frac), 10, 0.85);
      x.lineWidth = R * 0.09; x.lineCap = "round"; x.strokeStyle = cs;
      x.beginPath(); x.arc(cx, cy, R * 0.80, aS, aS + sw * Math.max(0, Math.min(1, frac))); x.stroke();
      x.lineCap = "butt";
      if (pk > 0) {
        var pa = aS + sw * Math.min(1, pk); x.strokeStyle = "#fff"; x.lineWidth = 2;
        x.beginPath(); x.moveTo(cx + Math.cos(pa) * (R - 12), cy + Math.sin(pa) * (R - 12));
        x.lineTo(cx + Math.cos(pa) * R, cy + Math.sin(pa) * R); x.stroke();
      }
      var pulse = 0.85 + 0.15 * Math.sin(tms / 260 + cx);
      var gR = R * (0.30 + 0.34 * frac) * pulse;
      x.save();
      var g = x.createRadialGradient(cx, cy, 1, cx, cy, gR);
      g.addColorStop(0, rgbaC(c, 0.95)); g.addColorStop(0.35, rgbaC(c, 0.55)); g.addColorStop(1, rgbaC(c, 0));
      x.fillStyle = g; x.beginPath(); x.arc(cx, cy, gR, 0, TAU); x.fill();
      x.restore();
      x.fillStyle = rgbaC(mixC(c, [255,255,255], 0.4), 0.95);
      x.beginPath(); x.arc(cx, cy, Math.max(3, R * 0.07), 0, TAU); x.fill();
      sheenGlass(x, cx, cy, R);
      readoutBox(x, cx, cy, R, dbS(frac), cs);
      x.fillStyle = "rgba(255,255,255,0.55)"; x.font = "12px sans-serif"; x.textAlign = "center";
      x.fillText(lab, cx, cy - R * 0.46);
    }
    d(W / 2 - W * 0.23 * SEPK, lvlL(), pkL(), "L"); d(W / 2 + W * 0.23 * SEPK, lvlR(), pkR(), "R");
  }

  function drawPPM() {
    var x = ctx2d, W = canvas.width, H = canvas.height;
    x.clearRect(0, 0, W, H);
    var lx = 26, rdW = 58, tx = lx, tw = W - lx - rdW - 10, rowH = Math.min(20, H * 0.20);
    var yL = H * 0.26, yR = H * 0.56;
    var scale = [[0, "-60"], [0.2, "-40"], [0.4, "-20"], [0.58, "-10"], [0.72, "-5"], [0.86, "0"], [1, "+6"]];
    function row(y, frac, pk, lab) {
      rrp3(x, tx, y, tw, rowH, 4);
      var bg = gmake("ppmbg:" + y + ":" + rowH, function () { var g = x.createLinearGradient(0, y, 0, y + rowH);
        g.addColorStop(0, "#0a0b0d"); g.addColorStop(0.5, "#16181c"); g.addColorStop(1, "#0c0e11"); return g; });
      x.fillStyle = bg; x.fill();
      x.save(); rrp3(x, tx, y, tw, rowH, 4); x.clip();
      var fw = frac * tw;
      var fg = gmake("ppmfg:" + tx + ":" + tw, function () { var g = x.createLinearGradient(tx, 0, tx + tw, 0);
        g.addColorStop(0, "#1d8f4a"); g.addColorStop(0.58, "#34d27a"); g.addColorStop(0.74, "#ffbe3d");
        g.addColorStop(0.88, "#ff8a2a"); g.addColorStop(1, "#ff5a5a"); return g; });
      x.fillStyle = fg; x.fillRect(tx, y, fw, rowH);
      var sheen = gmake("ppmsh:" + y + ":" + rowH, function () { var g = x.createLinearGradient(0, y, 0, y + rowH * 0.6);
        g.addColorStop(0, "rgba(255,255,255,0.28)"); g.addColorStop(1, "rgba(255,255,255,0)"); return g; });
      x.fillStyle = sheen; x.fillRect(tx, y, fw, rowH * 0.55);
      x.strokeStyle = "rgba(0,0,0,0.35)"; x.lineWidth = 1;
      for (var sx = tx + 4; sx < tx + tw; sx += 5) { x.beginPath(); x.moveTo(sx, y); x.lineTo(sx, y + rowH); x.stroke(); }
      x.restore();
      var pkx = tx + Math.min(1, pk) * tw; x.fillStyle = "#fff"; 
      x.fillRect(pkx - 1.5, y - 2, 3, rowH + 4); 
      x.strokeStyle = "rgba(255,255,255,0.14)"; x.lineWidth = 1; rrp3(x, tx, y, tw, rowH, 4); x.stroke();
      x.fillStyle = "rgba(255,255,255,0.6)"; x.font = "11px sans-serif"; x.textAlign = "left"; x.textBaseline = "middle";
      x.fillText(lab, 6, y + rowH / 2);
      rrp3(x, W - rdW - 4, y, rdW, rowH, 3); x.fillStyle = "#060809"; x.fill();
      x.strokeStyle = "rgba(255,255,255,0.10)"; x.stroke();
      x.fillStyle = zoneC(frac); x.font = "11px ui-monospace,monospace"; x.textAlign = "right";
      x.fillText(dbS(frac), W - 9, y + rowH / 2 + 0.5); x.textBaseline = "alphabetic";
    }
    row(yL, lvlL(), pkL(), "L"); row(yR, lvlR(), pkR(), "R");
    x.textAlign = "center"; x.font = "8px sans-serif";
    for (var k = 0; k < scale.length; k++) {
      var mm = scale[k], sx = tx + mm[0] * tw;
      x.strokeStyle = "rgba(255,255,255,0.25)"; x.lineWidth = 1;
      x.beginPath(); x.moveTo(sx, yR + rowH + 2); x.lineTo(sx, yR + rowH + 6); x.stroke();
      x.fillStyle = (mm[1] === "0" || mm[1] === "+6") ? "rgba(255,150,150,0.8)" : "rgba(255,255,255,0.45)";
      x.fillText(mm[1], sx, yR + rowH + 15);
    }
  }

  // ══════════════════════════════════════════════════════════════════
  //  LABEL
  // ══════════════════════════════════════════════════════════════════

  /* readouts: needle position back to VU dB along the JiveLite curve (from the middle of the
     needle's frame), so a needle on 0 reads 0.0 on every kiosk meter */
  var VU_INV=(function(){ var t=[]; for(var db=-30;db<=8.0001;db+=0.02){ var Sx=16384*Math.pow(10,(-9+db)/10), i=0;
      while(i<RMS_MAP.length-1&&Sx>RMS_MAP[i+1]) i++;
      var lo=RMS_MAP[i], hi=RMS_MAP[Math.min(i+1,RMS_MAP.length-1)];
      t.push([db, i+(hi>lo?Math.min(1,Math.max(0,(Sx-lo)/(hi-lo))):0)]); } return t; })();
  dbS=function(f){
    if(f<=0.004) return "-20.0";
    var want=f*48*50/49+0.51, t=VU_INV, a=0, b=t.length-1;
    if(want>=t[b][1]) return "+"+t[b][0].toFixed(1);
    while(b-a>1){ var m=(a+b)>>1; if(t[m][1]<want) a=m; else b=m; }
    var d=t[b][0]; if(d<-20) d=-20; if(Math.abs(d)<0.05) d=0;
    return (d>0?"+":"")+d.toFixed(1); };
  // ══════════════════════════════════════════════════════════════════
  //  Cadence 2026.10.12: two variations on VU Bar. Everything that doesn't move is drawn
  //  once into pictures; each frame adds only the moving bar, peak and readout.
  //    VU Bar Ivory - a lamp-lit cream scale like a classic VU face, charcoal bar, red over 0
  //    VU Bar Slim  - a fine line with a softly glowing tip, scale beneath, big dB readout
  // ══════════════════════════════════════════════════════════════════
  function pic(wC, hC, sc, draw) { var cv = document.createElement("canvas"); cv.width = Math.ceil(wC * sc); cv.height = Math.ceil(hC * sc);
    var g = cv.getContext("2d"); g.scale(sc, sc); draw(g); return cv; }

  var VU_MARKS = [[-20, "-20"], [-10, "-10"], [-7, "-7"], [-5, "-5"], [-3, "-3"], [-1, "-1"], [0, "0"], [1, "+1"], [2, "+2"], [3, "+3"]];
  function fracToVU(f) {                                         // the scale position back to VU dB (the scale is not linear)
    if (f <= VUFRAC(-40)) return -Infinity; var lo = -40, hi = 6;
    for (var i = 0; i < 22; i++) { var m = (lo + hi) / 2; if (VUFRAC(m) < f) lo = m; else hi = m; }
    return (lo + hi) / 2; }
  function vuRows(H, big) {                                      // the same two-row layout as VU Bar
    var rowH = big ? Math.min(75, H * 0.16) : Math.min(36, H * 0.24), gap = big ? Math.max(28, Math.round(rowH * 0.55)) : 28;
    return { rowH: rowH, yL: Math.round(H / 2 - gap / 2 - rowH), yR: Math.round(H / 2 + gap / 2) };
  }

  // ── VU Bar Ivory ──────────────────────────────────────────────────
  function drawVUIvory() {
    var x = ctx2d, W = canvas.width, H = canvas.height, big = FULLVIEW;
    x.clearRect(0, 0, W, H);
    var sc = x.getTransform ? x.getTransform().a : 1, L = vuRows(H, big), padX = big ? 30 : 14;
    var scaleH = big ? 20 : 13, bandH = Math.round(L.rowH * (big ? 0.5 : 0.55)), stripH = scaleH + bandH + (big ? 14 : 9);
    var sx = padX, swd = W - padX * 2, tx = sx + (big ? 44 : 28), tw = swd - (big ? 44 : 28) - (big ? 20 : 10), z0 = VUFRAC(0);
    var tops = [Math.round(L.yL + L.rowH - stripH), Math.round(L.yR)];
    var P = glowKeep("ivory:" + [W, H, big, sc].join(":"), function () {
      return pic(W, H, sc, function (g) {
        tops.forEach(function (sy, r) {
          var bg = g.createLinearGradient(0, sy, 0, sy + stripH);           // lamp-lit cream, a touch warmer at the foot
          bg.addColorStop(0, "#f4ecd6"); bg.addColorStop(1, "#e3d3ad");
          g.fillStyle = bg; g.beginPath(); if (g.roundRect) g.roundRect(sx, sy, swd, stripH, 8); else g.rect(sx, sy, swd, stripH); g.fill();
          var vg = g.createRadialGradient(sx + swd * 0.5, sy + stripH * 0.4, 10, sx + swd * 0.5, sy + stripH * 0.4, swd * 0.62);
          vg.addColorStop(0, "rgba(255,250,235,0)"); vg.addColorStop(1, "rgba(120,90,40,0.18)"); g.fillStyle = vg; g.fill();
          var by = sy + scaleH + (big ? 6 : 4);
          g.fillStyle = "rgba(60,45,25,0.10)"; g.fillRect(tx, by, tw, bandH);                 // the bar's well
          g.fillStyle = "rgba(200,40,30,0.16)"; g.fillRect(tx + z0 * tw, by, tw * (1 - z0), bandH);   // red zone above 0
          g.fillStyle = "#c8281e"; g.fillRect(tx + z0 * tw, sy + scaleH - 2, tw * (1 - z0), big ? 3 : 2);   // the printed red line
          g.font = (big ? "600 11px" : "600 8px") + " Georgia,serif"; g.textAlign = "center"; g.textBaseline = "alphabetic";
          for (var m = 0; m < VU_MARKS.length; m++) { var mx = tx + VUFRAC(VU_MARKS[m][0]) * tw, red = VU_MARKS[m][0] >= 0;
            g.fillStyle = red ? "#b8261c" : "#2b241b"; g.fillText(VU_MARKS[m][1], mx, sy + scaleH - (big ? 5 : 4));
            g.fillRect(mx - 0.6, sy + scaleH - 1, 1.2, big ? 6 : 4); }
          g.font = "italic " + (big ? "600 15px" : "600 10px") + " Georgia,serif"; g.fillStyle = "#2b241b"; g.textAlign = "left";
          g.fillText("VU", sx + (big ? 10 : 6), by + bandH * 0.8);
          g.font = (big ? "600 12px" : "600 9px") + " sans-serif"; g.fillStyle = "rgba(43,36,27,0.7)";
          g.fillText(r ? "R" : "L", sx + (big ? 12 : 7), sy + scaleH - (big ? 5 : 4));
          g.strokeStyle = "rgba(0,0,0,0.35)"; g.lineWidth = 1; g.beginPath();
          if (g.roundRect) g.roundRect(sx + 0.5, sy + 0.5, swd - 1, stripH - 1, 8); else g.rect(sx + 0.5, sy + 0.5, swd - 1, stripH - 1); g.stroke();
        });
      });
    });
    x.drawImage(P, 0, 0, W, H);
    [[tops[0], lvlL(), pkL()], [tops[1], lvlR(), pkR()]].forEach(function (r) {
      var by = r[0] + scaleH + (big ? 6 : 4), v = Math.max(0, Math.min(1, r[1])), bw = v * tw;
      if (bw > 0) { x.fillStyle = "rgba(38,33,28,0.88)"; x.fillRect(tx, by + 2, Math.min(bw, z0 * tw), bandH - 4);
        if (v > z0) { x.fillStyle = "#c8281e"; x.fillRect(tx + z0 * tw, by + 2, bw - z0 * tw, bandH - 4); } }
      if (r[2] > 0.02) { x.fillStyle = "#c8281e"; x.fillRect(tx + Math.min(1, r[2]) * tw - 1, by - 1, 2, bandH + 2); }
    });
  }

  // ── VU Bar Slim ───────────────────────────────────────────────────
  function drawVUSlim() {
    var x = ctx2d, W = canvas.width, H = canvas.height, big = FULLVIEW;
    x.clearRect(0, 0, W, H);
    var sc = x.getTransform ? x.getTransform().a : 1, L = vuRows(H, big);
    var padX = big ? 30 : 14, labW = big ? 30 : 20, readW = big ? 92 : 56, t = big ? 10 : 6;
    var tx = padX + labW, tw = W - padX * 2 - labW - readW, z0 = VUFRAC(0), zA = VUFRAC(-7);
    var grad = gmake("vuslim:" + tx + ":" + tw, function () { var g = x.createLinearGradient(tx, 0, tx + tw, 0);
      g.addColorStop(0, "#1f8f4a"); g.addColorStop(zA, "#34d27a"); g.addColorStop(Math.min(0.99, (zA + z0) / 2), "#ffbe3d");
      g.addColorStop(z0, "#ff8a2a"); g.addColorStop(1, "#ff4d4d"); return g; });
    var cols = ["#34d27a", "#ffbe3d", "#ff4d4d"], r0 = t * 0.9;
    var dots = cols.map(function (c) { return glowKeep("sdot:" + [c, t, sc].join(":"), function () {
      var d = r0 + 10; return haloPic(d * 2, d * 2, sc, 8, c, function (g) { g.fillStyle = c; g.beginPath(); g.arc(d, d, r0, 0, Math.PI * 2); g.fill(); }); }); });
    var P = glowKeep("slim:" + [W, H, big, sc].join(":"), function () {     // tracks, scales and labels: drawn once
      return pic(W, H, sc, function (g) {
        [[L.yL, "L"], [L.yR, "R"]].forEach(function (rr) {
          var cy = Math.round(rr[0] + L.rowH / 2);
          g.fillStyle = "rgba(255,255,255,0.07)"; g.beginPath(); pill(g, tx, cy - t / 2, tw, t); g.fill();
          g.font = (big ? "9px" : "8px") + " ui-monospace,monospace"; g.textAlign = "center"; g.textBaseline = "top";
          for (var m = 0; m < VU_MARKS.length; m++) { if (!big && Math.abs(VU_MARKS[m][0]) === 1) continue;
            var mx = tx + VUFRAC(VU_MARKS[m][0]) * tw; g.fillStyle = VU_MARKS[m][0] >= 0 ? "rgba(255,120,100,0.75)" : "rgba(255,255,255,0.4)";
            g.fillRect(mx - 0.5, cy + t / 2 + 3, 1, 4); g.fillText(VU_MARKS[m][1], mx, cy + t / 2 + 9); }
          g.textBaseline = "middle"; g.textAlign = "left"; g.fillStyle = "rgba(255,255,255,0.55)"; g.font = "600 " + (big ? "14px" : "11px") + " sans-serif";
          g.fillText(rr[1], padX, cy);
        });
      });
    });
    x.drawImage(P, 0, 0, W, H);
    function row(yy, v, pk, side) {
      var cy = Math.round(yy + L.rowH / 2), v1 = Math.max(0, Math.min(1, v)), ex = tx + v1 * tw;
      if (v1 > 0.005) { x.fillStyle = grad; x.beginPath(); pill(x, tx, cy - t / 2, Math.max(t, v1 * tw), t); x.fill();
        var ci = v1 > z0 ? 2 : v1 > zA ? 1 : 0, d = r0 + 10;          // the tip, softly lit in its zone's colour
        x.drawImage(dots[ci], ex - d, cy - d, d * 2, d * 2);
        x.fillStyle = "#ffffff"; x.beginPath(); x.arc(ex, cy, t * 0.32, 0, Math.PI * 2); x.fill(); }
      if (pk > 0.02) { var pkx = tx + Math.min(1, pk) * tw; x.fillStyle = "rgba(255,255,255,0.9)"; x.fillRect(pkx - 1, cy - t - 4, 2, t * 2 + 8); }
      var db = fracToVU(v1);
      x.textBaseline = "middle"; x.textAlign = "right"; x.fillStyle = v1 > z0 ? "#ff6b5a" : "rgba(240,240,245,0.92)"; x.font = "300 " + (big ? "30px" : "18px") + " ui-monospace,monospace";
      x.fillText(isFinite(db) ? (db >= 0 ? "+" : "") + db.toFixed(1) : "-∞", W - padX, cy);
    }
    row(L.yL, lvlL(), pkL(), "L"); row(L.yR, lvlR(), pkR(), "R");
    x.textBaseline = "alphabetic"; x.textAlign = "left";
  }

  var DIALS={ ldial:1, lchrono:1, lstudio2:1, levpulse:1 };   // bezel reaches 1.26 x radius: keep them width-sized
  var FOOT={};                                                 // room below a look's labels, if it has any
  var METER_DRAW={ lled:drawLED, lamber:drawAmber, lneon:drawNeonLadder, lvubar:drawVUBar,
                   lgauge:drawGauge, lvuivory:drawVUIvory, lvuslim:drawVUSlim, ldial:drawDial, lstudio2:drawStudio2, lchrono:drawChrono, levpulse:drawEVPulse };
  var SPEC=['blue','fire','sunset','pulse','nblue','ngreen','nmulti','aurora','horizon','soundwave','matrix'];
  var LADDER=['lled','lamber','lneon','lvubar','lvuivory','lvuslim'], METER=['lgauge','ldial','lstudio2','lchrono','levpulse'];
  function label(k){ var m=ALL_MODES.filter(function(x){ return x.key===k; })[0]; return m?m.label:k; }

  return {
    SPEC:SPEC, LADDER:LADDER, METER:METER, label:label,
    has:function(k){ return SPEC.indexOf(k)>=0||LADDER.indexOf(k)>=0||METER.indexOf(k)>=0; },
    /* stereo samples (-1..1) arrive with each new level reading */
    feed:function(L,R,rate,run){ FEED.run=!!run; FEED.rate=rate||44100; ACTX.sampleRate=FEED.rate; FEED.ver++;
      S.analyserL.feed(L); S.analyserR.feed(R); S.rtaL.feed(L); S.rtaR.feed(R); },
    silence:function(){ FEED.run=false; },
    levels:function(l,r,pl,pr){ LEV.L=l; LEV.R=r; LEV.pL=pl; LEV.pR=pr; S.hasSig=FEED.run; },
    draw:function(key,g,W,H,full){ ctx2d=g; S.mode=key; FULLVIEW=!!full; g.save();
      try{
        var w=W, h=H-(FOOT[key]||0);
        if(DIALS[key]){ w=Math.min(W,h*2.2); g.translate((W-w)/2,0); }   // narrower, centred: the dials size from width
        SEPK=1;
        if(SPREAD[key]){                        // Cadence: same size, more space between the pair, never off-screen
          var sp=SPREAD[key], R=Math.min(w/2*sp[0], h*sp[1]), maxD=W-2*sp[2]*R-2*Math.max(12,W*0.03);   // keep a frame at the edges
          SEPK=Math.max(1, Math.min(1.4, maxD/(0.46*w))); }
        canvas.width=Math.round(w); canvas.height=Math.round(h);
        if(METER_DRAW[key]) METER_DRAW[key](); else drawBars(key);
      } finally{ g.restore(); } }
  };
})();


/* ---------------- build the view once ---------------- */
const root=document.createElement('div'); root.id='nf'; root.hidden=true; root.className='m-cover';
root.innerHTML=`
<div class="nf-amb" id="nf-amb"></div>
<div class="nf-top"><button class="back" id="nf-back">${IC.back}<span class="lbl">Back</span></button>
  <div class="nf-modes" role="tablist" aria-label="View"><button role="tab" data-m="0">Cover</button><button role="tab" data-m="1">Mini Meters</button><button role="tab" data-m="2">Meters</button><button role="tab" data-m="3">Info</button></div>
  <div class="nf-right"><div class="nf-where">${esc(roomWhere())}</div>
    <div class="nf-modes nf-mstyle" role="group" aria-label="Meter style"><button data-s="vu" aria-pressed="false">VU</button><button data-s="bars" aria-pressed="false">Bars</button><button data-s="spec" aria-pressed="false">Spectrum</button></div>
    <div class="nf-modes nf-itab" role="group" aria-label="Info"><button data-i="track">Track</button><button data-i="artist">Artist</button><button data-i="album">Album</button><button data-i="lyrics">Lyrics</button></div></div></div>
<div class="nf-stage" id="nf-stage"><div class="nf-track" id="nf-track">
  <section class="nf-page nf-cov" aria-label="Cover"><div class="nf-big" id="nf-big"></div>
    <div class="nf-meta"><div class="pos" id="nf-pos"></div><h1 id="nf-title"></h1><div class="artist" id="nf-artist"></div><div class="album" id="nf-album"></div><div class="gap"></div>
      <button class="nf-next" id="nf-next"><span id="nf-nico"></span><span>Next: <b id="nf-nname"></b></span></button></div></section>
  <section class="nf-page nf-cov nf-mview" aria-label="Mini Meters"><div class="nf-big" id="nf-big2"></div>
    <div class="nf-meta"><div class="pos" id="nf-pos2"></div><h1 id="nf-title2"></h1><div class="artist" id="nf-artist2"></div><div class="album" id="nf-album2"></div>
      <div class="nf-mm" id="nf-mm"><canvas id="nf-cv2"></canvas>
        <div class="nf-mmsg2" id="nf-mmsg2" hidden>Meters aren\u2019t switched on. On the player, run <code>bash cadence-meters.sh</code> once.</div></div>
      <button class="nf-next" id="nf-next2"><span id="nf-nico2"></span><span>Next: <b id="nf-nname2"></b></span></button></div></section>
  <section class="nf-page nf-mtr" aria-label="Meters"><canvas id="nf-cv"></canvas>
    <div class="nf-mmsg" id="nf-mmsg" hidden><h2>Meters aren\u2019t switched on</h2>
      <p>They read the audio through Squeezelite\u2019s visualiser feed. On the player, run <code>bash cadence-meters.sh</code> once.</p></div></section>
  <section class="nf-page nf-info" id="nf-info" aria-label="Info"></section>
</div></div>
<div class="nf-deck">
  <div class="nf-prog"><span id="nf-t1">0:00</span><div class="nf-bar" id="nf-bar"><i id="nf-fill"></i><b id="nf-knob"></b></div><span class="t2" id="nf-t2"></span></div>
  <div class="nf-row"><div class="nf-now"><div class="nf-mini" id="nf-mini"></div><div style="min-width:0"><div class="nf-tt" id="nf-tt"></div><div class="nf-path" id="nf-path"></div></div></div>
    <div class="nf-tport"><button class="nf-tile" id="nf-shuf" aria-label="Shuffle"></button><button class="nf-tile" id="nf-prev" aria-label="Previous track"></button>
      <button class="nf-tile primary" id="nf-play" aria-label="Play or pause"></button><button class="nf-tile" id="nf-nxt" aria-label="Next track"></button>
      <button class="nf-tile" id="nf-rep" aria-label="Repeat"></button></div>
    <div class="nf-vol"><button class="nf-tile" id="nf-qbtn" aria-label="Show the queue" aria-pressed="false"></button><span class="nf-vsep"></span>
      <button class="nf-tile" id="nf-vdn" aria-label="Volume down"></button><div class="lvl"><i id="nf-vl"></i></div><button class="nf-tile" id="nf-vup" aria-label="Volume up"></button></div></div>
</div>
<div class="nf-iline"><i id="nf-il"></i></div>
<div class="nf-cap"><div class="ct" id="nf-ct"></div><div class="ca" id="nf-ca"></div></div>
<div class="nf-toast" id="nf-toast" aria-live="polite"></div>
<div class="nf-qscrim" id="nf-qs"></div>
<aside class="nf-queue" id="nf-q" aria-label="Queue" aria-hidden="true">
  <div class="nf-qh"><div><h3>Playing next</h3><div class="nf-qsum" id="nf-qsum"></div></div><button class="nf-qclr" id="nf-qx" aria-label="Clear the queue"></button></div>
  <div class="nf-ql" id="nf-ql"></div></aside>`;
document.body.appendChild(root);
$('nf-shuf').innerHTML=IC.shuffle; $('nf-prev').innerHTML=IC.prev; $('nf-nxt').innerHTML=IC.next;
$('nf-vdn').innerHTML=IC.voldn; $('nf-vup').innerHTML=IC.volup; $('nf-qbtn').innerHTML=NIC.list;  $('nf-nico').innerHTML=NIC.list; $('nf-nico2').innerHTML=NIC.list;

/* Mini Meters: size the meters once for the screen (as if the title took two lines), not per track */
(function(){
  const meta=document.querySelector('.nf-mview .nf-meta'), mm=$('nf-mm'), h1=$('nf-title2'); if(!meta||!mm||!h1) return;
  const outer=el=>{ if(!el||el.offsetParent===null) return 0; const cs=getComputedStyle(el); return el.offsetHeight+parseFloat(cs.marginTop)+parseFloat(cs.marginBottom); };
  function fix(){
    const H=meta.clientHeight; if(!H) return;
    // lay the text out as if the title took two lines, measure where it ends, then put everything back (all before the screen redraws)
    const nx=$('nf-next2'), al=$('nf-album2'), ar=$('nf-artist2'), ps=$('nf-pos2'), keep=[h1,ar,al,ps].map(e=>e.innerHTML);
    h1.innerHTML='M<br>M'; ar.textContent=al.textContent=ps.textContent='M'; mm.style.display='none';   // stand-in text: lines may still be empty
    const textB=(al.offsetTop+al.offsetHeight)-(al.offsetParent===meta.offsetParent?meta.offsetTop:0);   // layout positions: slide-in animations don't skew them
    const nextH=nx&&nx.offsetParent!==null?nx.offsetHeight+parseFloat(getComputedStyle(nx).marginTop)+parseFloat(getComputedStyle(nx).marginBottom):0;
    [h1,ar,al,ps].forEach((e,i)=>e.innerHTML=keep[i]); mm.style.display='';
    const m=getComputedStyle(mm), pb=parseFloat(getComputedStyle(meta).paddingBottom);
    const h=Math.max(70,Math.floor(H-pb-nextH-textB-16-parseFloat(m.marginBottom)));
    if(mm._h!==h){ mm._h=h; mm.style.height=h+'px'; mm.classList.add('fixed'); }
  }
  new ResizeObserver(fix).observe(meta);
  if(document.fonts&&document.fonts.ready) document.fonts.ready.then(fix);
})();
const VIEWS=['cover','mini','meters','info'];
function savedView(){ const v=store.get('view',null); if(VIEWS.includes(v)) return VIEWS.indexOf(v);
  return VIEWS.indexOf(['cover','meters','info'][Math.min(2,Math.max(0,+store.get('mode',0)||0))]); }   // from the 3-view numbering
const S={open:false,mode:savedView(),style:store.get('style','vu'),cur:null,idx:0,total:0,next:null,out:null,
         lastTrack:null,shown:null,idleT:null,swallow:0,pollT:null,deckT:null,qOpen:false,q:[],qStart:0,qT:null,qCloseT:null,lastQTouch:0};

/* ---------------- current track ---------------- */
const coverSrc=(c,sz)=>artOf(c,sz||1000);
/* Streams (Bandcamp and the like) can send the page's web address as the album and "Album - Artist" as the artist:
   show the album's name and the artist's instead. Library tracks pass through untouched. */
function tidyMeta(c){
  if(!c) return c;
  const u=String(c.album||'').trim(); if(!/^[a-z][a-z0-9+.-]*:\/\//i.test(u)) return c;
  const o=Object.assign({},c); let segs=[];
  try{ segs=new URL(u).pathname.split('/').filter(Boolean).map(x=>decodeURIComponent(x)); }catch(e){}
  const last=segs[segs.length-1]||'', kind=(segs[segs.length-2]||'').toLowerCase();
  const pretty=!/^(album|albums|release|releases)$/.test(kind)?'':last.replace(/\.[a-z0-9]{2,5}$/i,'').replace(/[-_+]+/g,' ').trim().replace(/\b\w/g,m=>m.toUpperCase());
  const norm=x=>String(x||'').toLowerCase().replace(/[^a-z0-9]/g,'');
  const parts=String(c.artist||'').split(' - ');
  if(parts.length>=2&&pretty&&norm(parts[0])===norm(pretty)){ o.album=parts[0].trim(); o.artist=parts.slice(1).join(' - ').trim(); }
  else o.album=pretty;
  return o;
}
async function nfPoll(){
  if(!S.open) return;
  try{
    const s=await lms(['status','-',1,'tags:acdeglorstuyIKTYN'],PLAYER);
    const c=(s.playlist_loop&&s.playlist_loop[0])||null;
    if(!c||!parseInt(s.playlist_tracks||0)){ closeFull(); return; }
    S.cur=tidyMeta(c); S.idx=parseInt(s.playlist_cur_index||0)||0; S.total=parseInt(s.playlist_tracks||0)||0;
    const tid=(c.id!=null?String(c.id):'')+'|'+S.idx;
    if(tid!==S.lastTrack){ S.lastTrack=tid; loadNext(); if(S.qOpen) loadQueue(true); }
    paintMeta();
  }catch(e){}
}
async function loadNext(){
  if(S.idx+1>=S.total){ S.next=null; paintMeta(); return; }
  try{ const s=await lms(['status',String(S.idx+1),'1','tags:a'],PLAYER); S.next=(s.playlist_loop&&s.playlist_loop[0])||null; }catch(e){ S.next=null; }
  paintMeta();
}
function setCover(src,again){
  if(S.shown===src&&!again) return; S.shown=src; if(!again) S.coverTry=0;
  const im=src?`<img src="${src}${again?(src.includes('?')?'&':'?')+'r='+again:''}" alt="" onerror="coverFail(this,'${src.replace(/'/g,"%27")}')">`:'';
  $('nf-big').innerHTML=$('nf-big2').innerHTML=`<div class="ph">${NIC.disc}</div>${im}`; $('nf-mini').innerHTML=im;
  ambBlur(src);
}
function coverFail(img,src){ img.remove();                   // try again a few times, a little later each time
  if(S.shown!==src||S.coverTry>=4) return; const n=++S.coverTry;
  clearTimeout(S.coverT); S.coverT=setTimeout(()=>{ if(S.shown===src) setCover(src,n); },2000*n);
}
window.coverFail=coverFail;
/* The soft cover glow behind full screen: blurred once, into a tiny picture the screen stretches, rather than
   a live 70px blur the graphics chip would redo every frame the meters move. */
function ambBlur(src){
  const el=$('nf-amb'); ambBlur.want=src;
  if(!src){ el.classList.remove('raw'); el.style.backgroundImage='none'; return; }
  const im=new Image(); im.decoding='async';
  im.onload=()=>{ if(ambBlur.want!==src) return;
    try{ const c=document.createElement('canvas'); c.width=96; c.height=96; const g=c.getContext('2d');
      g.filter='blur(5px) saturate(1.15)'; g.drawImage(im,-12,-12,120,120);
      el.style.backgroundImage=`url("${c.toDataURL('image/png')}")`; el.classList.remove('raw'); }
    catch(e){ el.classList.add('raw'); el.style.backgroundImage=`url("${src}")`; } };
  im.onerror=()=>{ if(ambBlur.want===src){ el.classList.add('raw'); el.style.backgroundImage=`url("${src}")`; } };
  im.src=src; }
function khz(r){ r=parseFloat(r||0); return r?(r%1000===0?r/1000:(r/1000).toFixed(1)):''; }
function pathInfo(){
  const c=S.cur||{}, o=S.out||{}, t=(c.type||'').toLowerCase(), fmt=FMT[t]||(t?t.toUpperCase():'');
  const bits=parseInt(c.samplesize||0), k=khz(c.samplerate), lossless=['FLAC','ALAC','WAV','AIFF','DSD'].includes(fmt);
  const src=lossless&&bits&&k?`${fmt} ${bits}/${k}`:(c.bitrate?`${fmt} ${String(c.bitrate).replace(/\s*kbps.*/i,'')} kbps`:(fmt||'Stream'));
  if(PLAYER!==HOME) return {text:src,bp:false};          // another room: its DAC and volume aren't this Pi's
  let mid='', bp=false;
  if(o.mode==='bitperfect'){ if((curVol||0)>=100){ mid='bit-perfect'; bp=true; } else mid=`digital volume ${curVol}%`; }
  else if(o.mode==='standard') mid='via ALSA';
  else if(o.mode==='bluetooth') mid=`volume ${curVol}% \u2192 Bluetooth`;
  return {text:[src,mid,o.dac||'DAC'].filter(Boolean).join(' \u2192 '), bp};
}
function paintMeta(){
  const c=S.cur; if(!c) return;
  const who=c.artist||'', alb=c.album?[c.album,c.year&&c.year!=='0'?c.year:''].filter(Boolean).join(', '):(c.remote_title&&c.remote_title!==c.title&&!/^[a-z]+:\/\//i.test(c.remote_title)?c.remote_title:'');   // radio: LMS's station name
  ['','2'].forEach(k=>{ $('nf-title'+k).textContent=c.title||''; $('nf-artist'+k).textContent=who; $('nf-album'+k).textContent=alb;
    $('nf-pos'+k).textContent=c.tracknum?`Track ${c.tracknum}`:''; $('nf-nname'+k).textContent=S.next?S.next.title:(S.total?'end of the queue':''); });
  $('nf-tt').textContent=[c.title,who].filter(Boolean).join(' \u00b7 ');
  $('nf-ct').textContent=c.title||''; $('nf-ca').textContent=who;
  setCover(coverSrc(c));
  const p=pathInfo(), el=$('nf-path'); el.className='nf-path'+(p.bp?' bp':''); el.innerHTML=`<span class="d"></span>${E(p.text)}`;
  if(V()==='info') renderInfo();
}
const MAI=new Map();                                          // looked-up artist/album/lyrics, kept for the session
function maiClean(h){                                         // the plugin's HTML, reduced to plain paragraphs and emphasis
  const t=document.createElement('template'); t.innerHTML=String(h||'');
  const KEEP=new Set(['P','B','I','EM','STRONG','BR','UL','OL','LI']), DROP=new Set(['SCRIPT','STYLE','LINK','IFRAME','IMG','OBJECT','SVG','VIDEO','AUDIO','FORM','INPUT','BUTTON','SUP']);
  (function walk(n){ [...n.childNodes].forEach(k=>{ if(k.nodeType!==1) return;
    if(DROP.has(k.tagName)){ k.remove(); return; } walk(k);
    if(!KEEP.has(k.tagName)){ k.replaceWith(...k.childNodes); return; }
    [...k.attributes].forEach(a=>k.removeAttribute(a.name)); }); })(t.content);
  t.content.querySelectorAll('p').forEach(p=>{ if(!p.textContent.trim()) p.remove(); });
  return t.innerHTML.trim();
}
function renderMore(tab){
  const c=S.cur||{}, info=$('nf-info'); info.classList.add('more');
  const aid=c.artist_id!=null?String(c.artist_id).split(',')[0]:'', alid=c.album_id!=null?String(c.album_id):'', tid=c.id!=null?String(c.id):'';
  const want=tab==='artist'?(aid?['biography','artist_id:'+aid]:null):tab==='album'?(alid?['albumreview','album_id:'+alid]:null):(tid?['lyrics','track_id:'+tid]:null);
  const key=tab+':'+(want?want[1]:'none');
  const pic=tab==='artist'?(aid?'/img?artist='+encodeURIComponent(aid):''):coverSrc(c,600);
  const name=tab==='artist'?(c.artist||''):tab==='album'?(c.album||''):(c.title||'');
  const sub=tab==='artist'?'Biography':tab==='album'?[c.artist,c.year&&c.year!=='0'?c.year:''].filter(Boolean).join(' · ')+' · Review':c.artist||'';
  const cap=tab==='artist'?c.artist:[c.album,c.artist].filter(Boolean).join(' · ');
  const what=tab==='artist'?'biography':tab==='album'?'album review':'lyrics', whose=tab==='artist'?(c.artist||'this artist'):tab==='album'?(c.album||'this album'):(c.title||'this track');
  const page=body=>`<div class="ix"><div><div class="pic">${pic?`<img src="${pic}" alt="" onerror="this.remove()">`:''}</div><div class="cap">${E(cap||'')}</div></div>
    <div class="body"><h2 class="n">${E(name)}</h2><div class="sub">${E(sub)}</div>${body}</div></div>`;
  const draw=html=>{ if(info.dataset.h===html) return; const keep=info.dataset.k===key?(info.querySelector('.txt')||{}).scrollTop:0;
    info.innerHTML=html; info.dataset.h=html; info.dataset.k=key; const tx=info.querySelector('.txt'); if(tx&&keep) tx.scrollTop=keep; };
  const show=r=>{
    if(r==='err') return draw(page(`<div class="none">Couldn’t reach the Music &amp; Artist Information plugin in LMS. Check it’s installed and enabled.</div>`));
    const raw=r&&(tab==='artist'?r.biography:tab==='album'?r.albumreview:r.lyrics);
    if(!raw||!String(raw).trim()) return draw(page(`<div class="none">No ${what} found for ${E(whose)}.</div>`));
    const body=tab==='lyrics'?`<div class="txt ly">${E(String(raw).replace(/<[^>]+>/g,'').trim())}</div>`:`<div class="txt">${maiClean(raw)}</div>`;
    draw(page(body+`<div class="src">via Music &amp; Artist Information</div>`)); };
  if(!want) return show(null);
  if(MAI.has(key)) return show(MAI.get(key));
  draw(page(`<div class="none">Looking up the ${what}…</div>`));
  lms(['musicartistinfo',want[0],want[1],'html:1'],PLAYER).then(r=>{ MAI.set(key,r||{}); if(MAI.size>60) MAI.delete(MAI.keys().next().value); },
    ()=>{ MAI.set(key,'err'); setTimeout(()=>MAI.delete(key),60000); })
    .then(()=>{ if(V()==='info'&&S.itab===tab&&info.dataset.k===key) show(MAI.get(key)); });
}
function renderInfo(){
  if(S.itab&&S.itab!=='track') return renderMore(S.itab);
  $('nf-info').classList.remove('more'); delete $('nf-info').dataset.k;
  const c=S.cur||{}, o=S.out||{}, t=(c.type||'').toLowerCase(), fmt=FMT[t]||(t?t.toUpperCase():'');
  const bits=parseInt(c.samplesize||0), k=khz(c.samplerate), rg=c.replay_gain;
  const rows=[['Format',fmt],['Resolution',bits&&k?`${bits}-bit / ${k} kHz`:''],['Bitrate',c.bitrate],['Length',c.duration?mmss(c.duration):''],
              ['Genre',c.genre],['ReplayGain',rg!=null&&rg!==''?`${(+rg).toFixed(1)} dB`:''],['Track',c.tracknum]].filter(r=>r[1]);
  const out=[['Output',o.mode==='bitperfect'?'Bit-perfect (Best)':o.mode==='standard'?'Standard (via ALSA)':'\u2013'],['DAC',o.dac||'\u2013'],
             ['Meters',o.levels?'On':'Off \u2013 run cadence-meters.sh'],
             ['Meter drawing',!LOWLAT?'Standard (low-latency off)':DESYNC?'Low-latency':'Standard (low-latency not supported here)']];
  const kv=r=>`<dl class="nf-kv">${r.map(([a,b])=>`<dt>${E(a)}</dt><dd>${E(b)}</dd>`).join('')}</dl>`;
  const src=coverSrc(c,360);
  const html=`<div><h2>Album</h2><div class="nf-ialb"><div class="c">${src?`<img src="${src}" alt="" onerror="this.remove()">`:''}</div>
      <div><div class="t">${E(c.album||'')}</div><div class="a">${E(c.artist||'')}</div><div class="y">${E(c.year&&c.year!=='0'?c.year:'')}</div></div></div>
      <h2 style="margin-top:26px">Playing through</h2>${kv(out)}</div>
    <div><h2>This track</h2>${kv(rows)}</div>`;
  if($('nf-info').dataset.h!==html){ $('nf-info').innerHTML=html; $('nf-info').dataset.h=html; }
}

/* ---------------- deck ---------------- */
function paintDeck(){
  const d=npDuration||0, e=Math.min(npElapsed||0,d||Infinity), f=d?100*e/d:0;
  $('nf-fill').style.width=f+'%'; $('nf-knob').style.left=f+'%'; $('nf-il').style.width=f+'%';
  $('nf-t1').textContent=mmss(e); $('nf-t2').textContent=d?'\u2212'+mmss(d-e):'';
  const playing=curMode==='play'; root.classList.toggle('paused',!playing);
  const ph=playing?IC.pause:IC.play; if($('nf-play').dataset.h!==ph){ $('nf-play').innerHTML=ph; $('nf-play').dataset.h=ph; }
  $('nf-shuf').classList.toggle('on',curShuffle>0);
  const rh=curRepeat===1?IC.repeatOne:IC.repeat; if($('nf-rep').dataset.h!==rh){ $('nf-rep').innerHTML=rh; $('nf-rep').dataset.h=rh; }
  $('nf-rep').classList.toggle('on',curRepeat>0); $('nf-vl').style.width=(curVol||0)+'%';
  if(S.qOpen) qSummary();
}
const soon=()=>{ refresh(); setTimeout(nfPoll,250); };
$('nf-play').onclick=()=>{ tPlay(); setTimeout(nfPoll,250); };
$('nf-prev').onclick=()=>{ tPrev(); setTimeout(nfPoll,300); };
$('nf-nxt').onclick=()=>{ tNext(); setTimeout(nfPoll,300); };
$('nf-shuf').onclick=()=>pcmd(['playlist','shuffle',curShuffle>0?'0':'1']).then(soon).catch(()=>{});
$('nf-rep').onclick=()=>{ const nx=curRepeat===0?2:(curRepeat===2?1:0); pcmd(['playlist','repeat',String(nx)]).then(soon).catch(()=>{}); };
$('nf-vdn').onclick=()=>pcmd(['mixer','volume','-5']).then(soon).catch(()=>{});
$('nf-vup').onclick=()=>pcmd(['mixer','volume','+5']).then(soon).catch(()=>{});
(function seek(){
  const bar=$('nf-bar'); let drag=false;
  const at=e=>{ const r=bar.getBoundingClientRect(); return Math.max(0,Math.min(1,(e.clientX-r.left)/r.width)); };
  bar.addEventListener('pointerdown',e=>{ drag=true; bar.setPointerCapture(e.pointerId); npElapsed=at(e)*(npDuration||0); paintDeck(); });
  bar.addEventListener('pointermove',e=>{ if(drag){ npElapsed=at(e)*(npDuration||0); paintDeck(); } });
  bar.addEventListener('pointerup',e=>{ if(!drag) return; drag=false; const sec=Math.round(at(e)*(npDuration||0));
    pcmd(['time',String(sec)]).then(soon).catch(()=>{}); });
})();

/* ---------------- modes ---------------- */
const V=()=>VIEWS[S.mode];
function setMode(m,instant){
  S.mode=Math.max(0,Math.min(VIEWS.length-1,m)); store.set('view',V());
  const tr=$('nf-track'); if(instant) tr.style.transition='none';
  tr.style.transform=`translateX(${-100*S.mode}%)`; if(instant) requestAnimationFrame(()=>tr.style.transition='');
  root.classList.remove('m-cover','m-mini','m-meters','m-info'); root.classList.add('m-'+V());
  root.querySelectorAll('.nf-modes button').forEach(b=>b.setAttribute('aria-selected',+b.dataset.m===S.mode));
  if(V()==='info') renderInfo();
  syncFeed(); if(V()==='meters'||V()==='mini') requestAnimationFrame(fit);
}
/* Families: each button holds a set of looks; tapping it again steps through them.
   VU = your meter packs + kiosk meters; Bars = kiosk ladders; Spectrum = kiosk spectrums.
   Each family remembers its last look. */
const fam=st=>{ if(st==='vu'||st==='skin'||(st&&st.startsWith('bi:'))) return 'vu';
  if(st&&st.startsWith('kv:')){ const k=st.slice(3); return KV.LADDER.includes(k)?'bars':KV.METER.includes(k)?'vu':'spec'; } return st; };
const faceOf=()=>S.style==='skin'&&PK?'pack:'+PK.id:S.style==='vu'?'drawn':S.style;
function looks(f){ if(f==='vu') return [...BI_DESIGNS.map(d=>'bi:'+d.id),...PACKS.map(p=>'pack:'+p.id),...KV.METER.map(k=>'kv:'+k)];
  if(f==='bars') return KV.LADDER.map(k=>'kv:'+k); return KV.SPEC.map(k=>'kv:'+k); }
function firstStyle(f){ const id=looks(f)[0];             // a family's first look, as a style
  if(id.startsWith('pack:')){ const p=PACKS.find(x=>x.id===id.slice(5)); if(p){ PK=p; prepPack(p); store.set('skin',p.id); return 'skin'; } }
  return id; }
function lookName(id){
  if(id.startsWith('bi:')) return BI[id.slice(3)]?BI[id.slice(3)].name:'VU';
  if(id.startsWith('pack:')){ const p=PACKS.find(x=>x.id===id.slice(5)); return p?p.name:'VU'; } return KV.label(id.slice(3)); }
function setStyle(st){
  const ok=(st==='skin'&&PK)||(typeof st==='string'&&((st.startsWith('kv:')&&KV.has(st.slice(3)))||(st.startsWith('bi:')&&BI[st.slice(3)])));
  if(!ok&&st==='skin'&&!S.packsLoaded) S.style='skin';   // your pack is on its way: show nothing rather than flash another meter
  else { S.style=ok?st:firstStyle(['vu','bars','spec'].includes(st)?st:/^kv:rta/.test(st)?'spec':'vu');   // older Cadence looks move to the family's first
    store.set('style',S.style); if(S.style==='skin'&&PK) store.set('skin',PK.id); store.set('face.'+fam(S.style),faceOf()); }
  root.querySelectorAll('.nf-mstyle button').forEach(b=>b.setAttribute('aria-pressed',b.dataset.s===fam(S.style)));
  syncFeed(); }
function applyFace(id){
  if(id.startsWith('pack:')){ const p=PACKS.find(x=>x.id===id.slice(5)); if(p){ PK=p; prepPack(p); store.set('skin',p.id); setStyle('skin'); return; } return setStyle('vu'); }
  setStyle(id); }
function remembered(f){ const v=store.get('face.'+f,null); if(v) return v;
  if(f==='vu'){ const o=store.get('vuface',null); return o&&o!=='drawn'?'pack:'+o:'drawn'; }   // from the earlier VU-only setting
  return f; }
const HEART='<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 20s-7.5-4.6-7.5-10.2A4.3 4.3 0 0 1 12 7.4a4.3 4.3 0 0 1 7.5 2.4C19.5 15.4 12 20 12 20z"/></svg>';
function toast(t){ const el=$('nf-toast'); el.textContent=t; el.classList.add('show'); clearTimeout(S.toastT);
  S.toastT=setTimeout(()=>el.classList.remove('show'),1600); }
function pickFamily(f){
  const list=looks(f);
  if(fam(S.style)===f){ if(list.length<2) return; applyFace(list[(list.indexOf(faceOf())+1)%list.length]); }   // step to the next look
  else { const r=remembered(f); applyFace(list.includes(r)?r:list[0]); }                                           // back to your last look
  if(list.length>1) toast(lookName(faceOf()));
}
root.querySelectorAll('.nf-modes button[data-m]').forEach(b=>b.onclick=()=>setMode(+b.dataset.m));
root.querySelectorAll('.nf-mstyle button').forEach(b=>b.onclick=()=>pickFamily(b.dataset.s));
S.itab=['track','artist','album','lyrics'].includes(store.get('itab','track'))?store.get('itab','track'):'track';
function paintItab(){ root.querySelectorAll('.nf-itab button').forEach(b=>b.setAttribute('aria-pressed',b.dataset.i===S.itab)); }
root.querySelectorAll('.nf-itab button').forEach(b=>b.onclick=()=>{ S.itab=b.dataset.i; store.set('itab',S.itab); paintItab(); renderInfo(); });
paintItab();
// belt and braces: if anything ever scrolls the stage sideways, put it straight back
['nf-stage'].map($).concat(root).forEach(el=>el.addEventListener('scroll',()=>{ if(el.scrollLeft||el.scrollTop){ el.scrollLeft=0; el.scrollTop=0; } }));
(function swipe(){
  const st=$('nf-stage'), tr=$('nf-track'); let x0=null,y0=0,dx=0,drag=false;
  st.addEventListener('pointerdown',e=>{ if(e.target.closest('button')) return; x0=e.clientX; y0=e.clientY; dx=0; drag=false; });
  st.addEventListener('pointermove',e=>{ if(x0===null) return; dx=e.clientX-x0;
    if(!drag&&Math.abs(dx)>12&&Math.abs(dx)>Math.abs(e.clientY-y0)){ drag=true; tr.style.transition='none'; st.setPointerCapture(e.pointerId); }
    if(drag) tr.style.transform=`translateX(${-100*S.mode+100*dx/st.clientWidth}%)`; });
  const end=()=>{ if(x0===null) return; tr.style.transition='';
    if(drag){ S.lastSwipe=performance.now(); const w=st.clientWidth; setMode(S.mode+(dx<-w*.18?1:dx>w*.18?-1:0)); } x0=null; drag=false; };
  st.addEventListener('pointerup',end); st.addEventListener('pointercancel',end);
})();

/* No idle fade: the controls and track details stay on screen in every view. */
function wake(){}

/* ---------------- queue panel ---------------- */
async function loadQueue(follow){
  if(!S.qOpen) return;
  try{
    const start=Math.max(0,S.idx-30);
    const s=await lms(['status',String(start),'160','tags:acdeltK'],PLAYER);
    S.q=(s.playlist_loop||[]).map(it=>Object.assign({},it,{pi:parseInt(it['playlist index'])}));
    S.qStart=start; S.total=parseInt(s.playlist_tracks||S.total)||0;
    if(s.playlist_cur_index!=null) S.idx=parseInt(s.playlist_cur_index)||0;
    renderQueue(follow);
  }catch(e){}
}
function qSummary(){
  const left=Math.max(0,S.total-1-S.idx);
  const secs=Math.max(0,(npDuration||0)-(npElapsed||0))+S.q.filter(x=>x.pi>S.idx).reduce((a,x)=>a+(+x.duration||0),0);
  $('nf-qsum').textContent=left?`${left} track${left>1?'s':''} to go \u00b7 ${Math.round(secs/60)} min left`:'Last track in the queue';
}
function renderQueue(follow){
  let h='', key=null, head='';
  if(S.qStart>0) h+=`<div class="nf-qmore">${S.qStart} earlier track${S.qStart>1?'s':''}</div>`;
  S.q.forEach(x=>{
    const k=(x.album_id!=null?x.album_id:x.album)||'';
    if(k!==key){ key=k; head=x.artist||''; const src=coverSrc(x,120);
      h+=`<div class="nf-qa"><div class="c">${src?`<img src="${src}" alt="" loading="lazy" onerror="this.remove()">`:''}</div>
          <div><div class="t">${E(x.album||'')}</div><div class="a">${E(head)}${x.year&&x.year!=='0'?', '+E(x.year):''}</div></div></div>`; }
    const cls=x.pi<S.idx?'past':x.pi===S.idx?'cur':'', ar=x.artist&&x.artist!==head?`<div class="ar">${E(x.artist)}</div>`:'';
    h+=`<button class="nf-qr ${cls}" data-pi="${x.pi}" aria-current="${x.pi===S.idx}"><span class="n"><span class="num">${E(x.tracknum||'')}</span><span class="nf-qeq"><i></i><i></i><i></i></span></span>
        <span style="min-width:0"><div class="ti">${E(x.title||'')}</div>${ar}</span><span class="d">${x.duration?mmss(x.duration):''}</span></button>`;
  });
  const end=S.qStart+S.q.length; if(end<S.total) h+=`<div class="nf-qmore">${S.total-end} more track${S.total-end>1?'s':''}</div>`;
  const L=$('nf-ql'), keep=L.scrollTop; L.innerHTML=h; L.scrollTop=keep;
  L.querySelectorAll('.nf-qr').forEach(b=>b.onclick=()=>{ const pi=+b.dataset.pi; S.idx=pi; renderQueue(false);
    pcmd(['playlist','index',String(pi)]).then(soon).catch(()=>{}); armQClose(); });
  qSummary(); $('nf-qx').disabled=!S.total;
  if(follow&&Date.now()-S.lastQTouch>4000) toCurrent(true);   // follow the music unless you've just been reading
}
function toCurrent(smooth){
  const L=$('nf-ql'), row=L.querySelector('.nf-qr.cur'); if(!row) return;
  const off=row.getBoundingClientRect().top-L.getBoundingClientRect().top+L.scrollTop;
  const head=(L.querySelector('.nf-qa')||{offsetHeight:0}).offsetHeight;
  L.scrollTo({top:Math.max(0,off-Math.max(head+12,L.clientHeight*.3)),behavior:smooth?'smooth':'auto'});
}
function armQClose(){ clearTimeout(S.qCloseT); S.qCloseT=setTimeout(()=>closeQ(),45000); }
async function openQ(){ if(S.qOpen) return; S.qOpen=true; root.classList.add('q-open'); $('nf-q').setAttribute('aria-hidden','false');
  $('nf-qbtn').classList.add('on'); $('nf-qbtn').setAttribute('aria-pressed','true'); armQClose();
  await loadQueue(false); toCurrent(false); clearInterval(S.qT); S.qT=setInterval(()=>loadQueue(false),4000); }
function closeQ(quiet){ if(!S.qOpen) return; S.qOpen=false; root.classList.remove('q-open'); $('nf-q').setAttribute('aria-hidden','true');
  $('nf-q').style.transform=''; $('nf-qbtn').classList.remove('on'); $('nf-qbtn').setAttribute('aria-pressed','false');
  clearTimeout(S.qCloseT); clearInterval(S.qT); clearTimeout(S.qClrT); qClrDraw(false); if(!quiet) wake(); }
$('nf-qbtn').onclick=()=>S.qOpen?closeQ():openQ();
$('nf-next').onclick=openQ; $('nf-next2').onclick=openQ;
function qClrDraw(arm){ const b=$('nf-qx'); b.classList.toggle('arm',!!arm);
  b.innerHTML=NIC.bin+`<span>${arm?'Clear all?':'Clear'}</span>`; b.setAttribute('aria-label',arm?'Tap again to clear the queue':'Clear the queue'); }
qClrDraw(false);
$('nf-qx').onclick=()=>{                                   // two taps: the first asks, the second clears (stops and empties the queue)
  const b=$('nf-qx'); clearTimeout(S.qClrT); armQClose();
  if(!b.classList.contains('arm')){ qClrDraw(true); S.qClrT=setTimeout(()=>qClrDraw(false),3500); return; }
  qClrDraw(false); pcmd(['playlist','clear']).then(()=>{ closeQ(true); soon(); }).catch(()=>{}); };
$('nf-qs').onclick=()=>closeQ();
$('nf-ql').addEventListener('scroll',armQClose,{passive:true});
['wheel','touchmove','pointerdown'].forEach(ev=>$('nf-ql').addEventListener(ev,()=>{ S.lastQTouch=Date.now(); },{passive:true}));
$('nf-q').addEventListener('pointerdown',armQClose);
(function swipeShut(){
  const el=$('nf-q'); let x0=null,y0=0,dx=0,drag=false;
  el.addEventListener('pointerdown',e=>{ x0=e.clientX; y0=e.clientY; dx=0; drag=false; });
  el.addEventListener('pointermove',e=>{ if(x0===null) return; dx=e.clientX-x0;
    if(!drag&&dx>14&&Math.abs(dx)>Math.abs(e.clientY-y0)*1.3){ drag=true; el.style.transition='none'; el.setPointerCapture(e.pointerId); }
    if(drag) el.style.transform=`translateX(${Math.max(0,dx)}px)`; });
  const end=()=>{ if(x0===null) return; el.style.transition=''; if(drag){ if(dx>el.clientWidth*.3) closeQ(); else el.style.transform=''; } x0=null; drag=false; };
  el.addEventListener('pointerup',end); el.addEventListener('pointercancel',end);
  el.addEventListener('click',e=>{ if(Math.abs(dx)>14){ e.stopPropagation(); e.preventDefault(); dx=0; } },true);
})();

/* ======================================================================
   METERS: levels from /levels (Squeezelite's visualiser feed), delayed to
   line up with what you hear, then real VU / peak / spectrum ballistics.
   ====================================================================== */
/* Low-latency drawing: a 'desynchronized' canvas reaches the screen without waiting for the page
   compositor. Chromium may decline it (driver support); the Info view reports what was granted. */
const LOWLAT='__METER_LOWLAT__'==='1';
function mkCtx(el){ let c=null; try{ if(LOWLAT) c=el.getContext('2d',{desynchronized:true}); }catch(e){} return c||el.getContext('2d'); }
const CVS={full:{el:$('nf-cv'),W:0,H:0},mini:{el:$('nf-cv2'),W:0,H:0}};   // Meters view and Mini Meters view
for(const k in CVS) CVS[k].ctx=mkCtx(CVS[k].el);
const cv=CVS.full.el;
let cx=CVS.full.ctx;
const DESYNC=!!(cx.getContextAttributes&&cx.getContextAttributes().desynchronized);
let W=0,H=0,DPR=1,face=null,RES=62,OUT=true;   // RES: room kept for the style switch; OUT: margins round the pair
function useCanvas(k){ const c=CVS[k]; cx=c.ctx; W=c.W; H=c.H; RES=k==='full'?16:0; OUT=k==='full'; }
function fit(){ DPR=Math.min(2,window.devicePixelRatio||1);
  for(const k in CVS){ const c=CVS[k], r=c.el.getBoundingClientRect(); if(!r.width) continue;
    c.W=r.width; c.H=r.height; c.el.width=Math.round(c.W*DPR); c.el.height=Math.round(c.H*DPR); c.ctx.setTransform(DPR,0,0,DPR,0,0); }
  face=null; }
for(const k in CVS) new ResizeObserver(fit).observe(CVS[k].el);

let es=null, frames=[], lastF=null, avail=null;
function metersOn(){ return S.open&&(V()==='meters'||V()==='mini')&&!document.hidden; }
function feedURL(){ return S.style&&S.style.startsWith('kv:')&&KV.SPEC.includes(S.style.slice(3))?'/levels?pcm=1':'/levels'; }
function syncFeed(){
  const src=metersOn()?meterSource():null, want=src==='pi'?feedURL():null;
  devFeed(src==='dev');
  if(es&&es._u!==want){ es.close(); es=null; frames=[]; }
  if(want&&!es){ es=new EventSource(want); es._u=want;
    es.onmessage=ev=>{ try{ frames.push({t:performance.now(),f:JSON.parse(ev.data)}); if(frames.length>90) frames.shift(); }catch(e){} }; }
}
/* this device playing as a room: read its own audio (before the volume) ~60 times a second. Each reading is
   stamped for when it will actually be heard (the device's output delay), so the needles move with the sound. */
let devT=null; const DEV_L=new Float32Array(2048), DEV_R=new Float32Array(2048);
function devFeed(on){
  if(!on){ if(devT){ clearInterval(devT); devT=null; frames=[]; } return; }
  if(devT) return; frames=[];
  const db=x=>x>0?Math.max(-120,20*Math.log10(x)):-120;
  devT=setInterval(()=>{
    const c=BPL.ctx; if(!c||!BPL.anL){ frames.push({t:performance.now(),f:{avail:true,run:false,rate:44100}}); return; }
    const lat=(c.outputLatency||c.baseLatency||0)*1000, run=BPL.q.length>0, f={avail:true,run,rate:c.sampleRate};
    if(run){ BPL.anL.getFloatTimeDomainData(DEV_L); BPL.anR.getFloatTimeDomainData(DEV_R);
      let sl=0,sr=0,pl=0,pr=0; for(let i=0;i<2048;i++){ const l=DEV_L[i], r=DEV_R[i]; sl+=l*l; sr+=r*r; const al=l<0?-l:l, ar=r<0?-r:r; if(al>pl) pl=al; if(ar>pr) pr=ar; }
      f.rms=[db(Math.sqrt(sl/2048)),db(Math.sqrt(sr/2048))]; f.pk=[db(pl),db(pr)];
      if(S.style&&S.style.startsWith('kv:')&&KV.SPEC.includes(S.style.slice(3))){ f.stL=DEV_L; f.stR=DEV_R; } }
    frames.push({t:performance.now()+lat,f}); if(frames.length>90) frames.shift();
  },1000/60);
}
let PCM_L=null, PCM_R=null;
function feedKV(b64,rate){                               // interleaved 16-bit stereo -> the kiosk looks' analysers
  const bin=atob(b64), n=bin.length>>2;
  if(!PCM_L||PCM_L.length!==n){ PCM_L=new Float32Array(n); PCM_R=new Float32Array(n); }
  for(let i=0,o=0;i<n;i++,o+=4){ let l=bin.charCodeAt(o)|(bin.charCodeAt(o+1)<<8), r=bin.charCodeAt(o+2)|(bin.charCodeAt(o+3)<<8);
    if(l>32767) l-=65536; if(r>32767) r-=65536; PCM_L[i]=l/32768; PCM_R[i]=r/32768; }
  KV.feed(PCM_L,PCM_R,rate,true);
}
document.addEventListener('visibilitychange',syncFeed);

/* spectrum: 1024-point FFT of the mono block, into 31 third-octave bands */
const N=1024, BANDS=31, HANN=new Float32Array(N), re=new Float32Array(N), imv=new Float32Array(N), REV=new Uint16Array(N);
for(let i=0;i<N;i++){ HANN[i]=.5-.5*Math.cos(2*Math.PI*i/(N-1)); let r=0; for(let b=0,x=i;b<10;b++){ r=(r<<1)|(x&1); x>>=1; } REV[i]=r; }
function fft(){
  for(let i=0;i<N;i++){ const j=REV[i]; if(j>i){ let t=re[i]; re[i]=re[j]; re[j]=t; t=imv[i]; imv[i]=imv[j]; imv[j]=t; } }
  for(let size=2;size<=N;size<<=1){ const half=size>>1, a=-2*Math.PI/size;
    for(let k=0;k<half;k++){ const c=Math.cos(a*k), s=Math.sin(a*k);
      for(let i=k;i<N;i+=size){ const j=i+half, tr=c*re[j]-s*imv[j], ti=s*re[j]+c*imv[j]; re[j]=re[i]-tr; imv[j]=imv[i]-ti; re[i]+=tr; imv[i]+=ti; } } }
}
function spectrum(b64,rate){
  const bin=atob(b64), n=Math.min(N,bin.length>>1), out=new Array(BANDS).fill(-120);
  for(let i=0;i<N;i++){ let v=0; if(i<n){ v=(bin.charCodeAt(2*i)|(bin.charCodeAt(2*i+1)<<8)); if(v>32767) v-=65536; } re[i]=v/32768*HANN[i]; imv[i]=0; }
  fft(); const df=rate/N, ref=(N/4)*(N/4);
  for(let b=0;b<BANDS;b++){ const fc=1000*Math.pow(2,(b-17)/3), lo=fc/Math.pow(2,1/6), hi=fc*Math.pow(2,1/6);
    let k0=Math.ceil(lo/df), k1=Math.floor(hi/df); if(k1<k0){ k0=k1=Math.max(1,Math.round(fc/df)); } if(k0>=N/2) continue;
    let p=0; for(let k=k0;k<=Math.min(k1,N/2-1);k++) p+=re[k]*re[k]+imv[k]*imv[k];
    out[b]=Math.max(-120,10*Math.log10(p/ref+1e-12)); }
  return out;
}

const M={cap:[0,0],jp:[0,0],led:[0,0],bar:[-120,-120],hold:[{db:-120,t:0},{db:-120,t:0}],spec:new Array(BANDS).fill(-120),dot:new Array(BANDS).fill(-120)};
let T={L:-120,R:-120,pL:-120,pR:-120,bands:new Array(BANDS).fill(-120)};
function takeFrame(now){
  const delay=devT?0:S.out&&S.out.delay_ms!=null?S.out.delay_ms:0; let pick=null;   // 0 must mean 0 (not 'use the default'); this device's own readings are already timed
  while(frames.length&&frames[0].t<=now-delay) pick=frames.shift();
  if(!pick||pick===lastF) return; lastF=pick; const f=pick.f;
  if(f.avail===false){ KV.silence(); avail=false; showMsg(); T={L:-120,R:-120,pL:-120,pR:-120,bands:new Array(BANDS).fill(-120)}; return; }
  if(avail!==true){ avail=true; showMsg(); }
  if(!f.run){ KV.silence(); T={L:-120,R:-120,pL:-120,pR:-120,bands:new Array(BANDS).fill(-120)}; return; }
  if(f.stL) KV.feed(f.stL,f.stR,f.rate||44100,true); else if(f.st) feedKV(f.st,f.rate||44100);
  T={L:f.rms[0],R:f.rms[1],pL:f.pk[0],pR:f.pk[1],bands:f.s?spectrum(f.s,f.rate||44100):T.bands};
}
window.__meterRoom=()=>{ syncFeed(); showMsg(); };
window.__mt=k=>{ if(k) setStyle(k); return {L:T.L,R:T.R,pL:T.pL,pR:T.pR,st:!!(lastF&&lastF.f&&lastF.f.stL),dev:!!devT,spec:KV.SPEC[0]}; };   // test hook: what the meters are showing
function showMsg(){ const away=!meterRoomOK(), off=away||(!devT&&(avail===false||(avail===null&&S.out&&!S.out.levels)));
  const m=$('nf-mmsg'), m2=$('nf-mmsg2'); if(!m) return;
  if(!m._t){ m._t=m.innerHTML; m2._t=m2.innerHTML; }                     // the usual 'switch them on' wording
  const hn=(roomOf(HOME)||{}).name||'the main player';
  const here=bpOK()?' or play it on this device (Rooms \u203a Play here)':'';
  if(HOME==='-'){                                          // server edition: meters come only from a device playing as a room
    const how=bpOK()?' Play it on this device (Rooms \u203a Play here) to see them.':'';
    m.innerHTML=away?`<h2>No meters for this room</h2><p>Meters read the sound of the device you\u2019re looking at when it plays as a room.${how}</p>`:m._t;
    m2.innerHTML=away?`No meters for this room.${how}`:m2._t;
  }else{
  m.innerHTML=away?`<h2>No meters for this room</h2><p>Meters read the audio of ${esc(hn)}, or of this device when it plays as a room. Link this room with ${esc(hn)}${here} to see them.</p>`:m._t;
  m2.innerHTML=away?`No meters for this room. Link it with ${esc(hn)}${here} to see them.`:m2._t; }
  m.hidden=m2.hidden=!off; cv.style.visibility=CVS.mini.el.style.visibility=off?'hidden':''; }
function step(dt){
  const fc=S.style==='skin'&&PK?PK.framecount:49;      // position as a fraction of the arc: frame / (frames - 1)
  [T.L,T.R].forEach((db,c)=>{ const t=jlFrame(db,fc)/(fc-1);
    M.cap[c]=t>=M.cap[c]?t:Math.max(0,M.cap[c]-dt/RTZP);
    M.jp[c]=M.cap[c]>=M.jp[c]?M.cap[c]:Math.max(0,M.jp[c]-0.24*dt); });   // kiosk peak markers: same fall as on the kiosk   // up at once, back down at full scale per RTZP seconds
  [T.pL,T.pR].forEach((pk,c)=>{ if(pk>-1.2) M.led[c]=.35; M.led[c]=Math.max(0,M.led[c]-dt);
    M.bar[c]=pk>M.bar[c]?pk:Math.max(pk,M.bar[c]-11.8*dt);
    const h=M.hold[c]; if(pk>=h.db){ h.db=pk; h.t=1.5; } else { h.t-=dt; if(h.t<=0) h.db=Math.max(-120,h.db-20*dt); } });
  T.bands.forEach((db,i)=>{ M.spec[i]=db>M.spec[i]?M.spec[i]+(db-M.spec[i])*Math.min(1,dt*28):Math.max(db,M.spec[i]-30*dt);
    M.dot[i]=M.spec[i]>M.dot[i]?M.spec[i]:Math.max(-120,M.dot[i]-9*dt); });
}

const A='230,169,75';
function rr(g,x,y,w,h,r){ g.beginPath(); g.moveTo(x+r,y); g.arcTo(x+w,y,x+w,y+h,r); g.arcTo(x+w,y+h,x,y+h,r); g.arcTo(x,y+h,x,y,r); g.arcTo(x,y,x+w,y,r); g.closePath(); }
function geo(w,h){ const px=w/2, py=h*1.06, R=Math.min(h*.86,w*.56), A0=-50*Math.PI/180, A1=50*Math.PI/180;
  return {px,py,R,ang:p=>-Math.PI/2+A0+(A1-A0)*p}; }
/* the static parts of a VU face are drawn once per size and reused every frame */
function buildFace(w,h){
  const mk=()=>{ const c=document.createElement('canvas'); c.width=Math.round(w*DPR); c.height=Math.round(h*DPR); const g=c.getContext('2d'); g.setTransform(DPR,0,0,DPR,0,0); return [c,g]; };
  const [fa,g]=mk(), [ho,k]=mk(), G=geo(w,h), {px,py,R,ang}=G;
  g.save(); rr(g,0,0,w,h,14); g.clip();
  const bg=g.createLinearGradient(0,0,0,h); bg.addColorStop(0,'#1e1c18'); bg.addColorStop(1,'#121213'); g.fillStyle=bg; g.fillRect(0,0,w,h);
  const gl=g.createRadialGradient(w/2,h*.42,0,w/2,h*.42,w*.62); gl.addColorStop(0,`rgba(${A},.17)`); gl.addColorStop(1,`rgba(${A},0)`); g.fillStyle=gl; g.fillRect(0,0,w,h);
  g.strokeStyle='rgba(236,231,221,.78)'; g.lineWidth=2; g.beginPath(); g.arc(px,py,R*.86,ang(0),ang(vuFrac(0))); g.stroke();
  g.strokeStyle='#d98a7a'; g.lineWidth=6; g.beginPath(); g.arc(px,py,R*.86+2,ang(vuFrac(0)),ang(1)); g.stroke();
  g.font=`500 ${Math.max(10,Math.round(h*.052))}px "IBM Plex Mono",monospace`; g.textAlign='center'; g.textBaseline='middle';
  [-20,-10,-7,-5,-3,-2,-1,0,1,2,3].forEach(db=>{ const a=ang(vuFrac(db)), major=[-20,-10,-5,-3,0,3].includes(db);
    g.strokeStyle=db>0?'#d98a7a':'rgba(236,231,221,.8)'; g.lineWidth=major?2:1.4;
    g.beginPath(); g.moveTo(px+Math.cos(a)*R*.86,py+Math.sin(a)*R*.86); g.lineTo(px+Math.cos(a)*R*(major?.96:.93),py+Math.sin(a)*R*(major?.96:.93)); g.stroke();
    g.fillStyle=db>0?'#d98a7a':'rgba(236,231,221,.86)'; g.fillText(db>0?'+'+db:String(Math.abs(db)),px+Math.cos(a)*R*1.03,py+Math.sin(a)*R*1.03); });
  g.strokeStyle='rgba(236,231,221,.28)'; g.lineWidth=1; g.beginPath(); g.arc(px,py,R*.74,ang(0),ang(vuFrac(0))); g.stroke();
  g.font=`${Math.max(8,Math.round(h*.045))}px "IBM Plex Mono",monospace`; g.fillStyle='rgba(236,231,221,.36)';
  [0,50,100].forEach(pc=>{ const a=ang(pc===0?0:vuFrac(20*Math.log10(pc/100))); g.fillText(String(pc),px+Math.cos(a)*R*.68,py+Math.sin(a)*R*.68); });
  g.font=`500 ${Math.round(h*.1)}px "Space Grotesk",sans-serif`; g.fillStyle='rgba(236,231,221,.55)'; g.fillText('VU',px,h*.6);
  g.font=`${Math.max(8,Math.round(h*.042))}px "IBM Plex Mono",monospace`; g.fillStyle='rgba(236,231,221,.35)'; g.textAlign='right'; g.fillText('PEAK',w-37,23);
  g.restore();
  const hy=h*.8, hg=k.createLinearGradient(0,hy,0,h); hg.addColorStop(0,'#232427'); hg.addColorStop(1,'#141416');
  k.save(); rr(k,0,0,w,h,14); k.clip(); k.fillStyle=hg; k.beginPath(); k.moveTo(0,h); k.lineTo(0,hy+10); k.quadraticCurveTo(px,hy-12,w,hy+10); k.lineTo(w,h); k.closePath(); k.fill();
  k.strokeStyle='rgba(255,255,255,.07)'; k.lineWidth=1; k.beginPath(); k.moveTo(0,hy+10); k.quadraticCurveTo(px,hy-12,w,hy+10); k.stroke(); k.restore();
  k.strokeStyle='rgba(255,255,255,.08)'; rr(k,.5,.5,w-1,h-1,14); k.stroke();
  return {w,h,fa,ho,G};
}
function drawVU(x,y,w,h,ch,pos,led){
  if(!face||face.w!==w||face.h!==h) face=buildFace(w,h);
  cx.drawImage(face.fa,x,y,w,h);
  const {px,py,R,ang}=face.G, a=ang(pos), tx=x+px+Math.cos(a)*R*.99, ty=y+py+Math.sin(a)*R*.99;
  cx.save(); rr(cx,x,y,w,h,14); cx.clip();
  cx.lineCap='round'; cx.strokeStyle='rgba(0,0,0,.45)'; cx.lineWidth=3.2; cx.beginPath(); cx.moveTo(x+px+3,y+py+2); cx.lineTo(tx+3,ty+2); cx.stroke();
  cx.strokeStyle='#f3efe6'; cx.lineWidth=1.8; cx.beginPath(); cx.moveTo(x+px,y+py); cx.lineTo(tx,ty); cx.stroke(); cx.restore();
  cx.drawImage(face.ho,x,y,w,h);
  cx.font=`500 ${Math.round(h*.07)}px "Space Grotesk",sans-serif`; cx.fillStyle='rgba(236,231,221,.5)'; cx.textAlign='left'; cx.textBaseline='middle'; cx.fillText(ch,x+18,y+h-h*.08);
  const lx=x+w-26, ly=y+22; cx.beginPath(); cx.arc(lx,ly,5,0,Math.PI*2); cx.fillStyle=led>0?'#ff9b7f':'#3a2622'; cx.fill();
}
/* ---- your own Jivelite-Vis meter packs ---- */
let PACKS=[], PK=null;
async function loadPacks(){
  try{ const r=await fetch('/meters',{cache:'no-store'}); PACKS=(await r.json()).packs||[]; }catch(e){ PACKS=[]; }
  S.packsLoaded=true;
  PK=PACKS.find(p=>p.id===store.get('skin',''))||PACKS[0]||null; if(PK) prepPack(PK);
  setStyle(store.get('style',S.style));   // now the packs are here, apply the saved choice
}
function prepPack(p){
  if(p.img) return; const ld=u=>{ const im=new Image(); im.decoding='async'; im.src=u; return im; };
  if(p.format==='discrete'){ const L=p.left.map(ld); p.img={L,R:p.right?p.right.map(ld):L}; }
  else { const L=ld(p.left); p.img={L,R:p.right?ld(p.right):L}; }
}
function nextSkin(){ if(!PACKS.length) return; PK=PACKS[(PACKS.indexOf(PK)+1)%PACKS.length]; prepPack(PK); store.set('skin',PK.id); setStyle('skin'); }
function drawSkin(){
  const p=PK; if(!p||!p.img) return;
  const probe=p.format==='discrete'?p.img.L[0]:p.img.L;
  if(!probe.complete||!probe.naturalWidth){ cx.fillStyle='rgba(236,231,221,.5)'; cx.font='14px "Space Grotesk",sans-serif'; cx.textAlign='center'; cx.fillText('Loading meter\u2026',W/2,H/2); return; }
  const fw=p.format==='discrete'?probe.naturalWidth:probe.naturalWidth/p.framecount, fh=probe.naturalHeight;
  const gap=Math.max(OUT?16:12,W*.02), res=RES, sc=Math.min((W-gap*(OUT?3:1))/2/fw,(H-res)/fh), dw=fw*sc, dh=fh*sc, y=(H-res-dh)/2+(OUT?8:0), x=(W-(dw*2+gap))/2;
  cx.imageSmoothingQuality='high';
  [0,1].forEach(c=>{ const f=Math.round(M.cap[c]*(p.framecount-1)), set=c?p.img.R:p.img.L, dx=x+c*(dw+gap);
    if(p.format==='discrete'){ const im=set[Math.min(f,set.length-1)]; if(im.complete&&im.naturalWidth) cx.drawImage(im,dx,y,dw,dh); }
    else if(set.complete&&set.naturalWidth) cx.drawImage(set,f*fw,0,fw,fh,dx,y,dw,dh); });
}
function drawBars(){
  const padX=Math.max(40,W*.07), bh=Math.min(46,H*.13), gap=bh*1.2, w=W-padX*2, segs=48, sw=w/segs, lo=-48, top=(H-(2*bh+gap+40))/2-14;
  cx.font='500 13px "IBM Plex Mono",monospace'; cx.textBaseline='middle';
  ['L','R'].forEach((ch,c)=>{ const y=top+c*(bh+gap), lvl=M.bar[c], hold=M.hold[c].db, step=-lo/segs;
    cx.fillStyle='rgba(236,231,221,.55)'; cx.textAlign='right'; cx.fillText(ch,padX-14,y+bh/2);
    for(let i=0;i<segs;i++){ const top_=lo+(i+1)*step, lit=lvl>=top_-step/2, isHold=hold>-100&&Math.abs(hold-top_)<step/2+.001, hot=top_>-3, warm=top_>-12;
      cx.fillStyle=lit?(hot?'#e8927c':warm?'#e6a94b':'#b98a3f'):isHold?(hot?'#e8927c':'#f0c47a'):'rgba(255,255,255,.055)';
      cx.fillRect(padX+i*sw+1,y,sw-2.5,bh); }
    cx.textAlign='left'; cx.fillStyle='rgba(236,231,221,.7)'; cx.fillText(hold>-100?hold.toFixed(1):'\u2013\u221e',padX+w+14,y+bh/2); });
  const ys=top+2*bh+gap+26; cx.fillStyle='rgba(236,231,221,.4)'; cx.textAlign='center'; cx.font='12px "IBM Plex Mono",monospace';
  [-48,-36,-24,-18,-12,-6,-3,0].forEach(db=>cx.fillText(db===0?'0 dB':String(db),padX+w*(db-lo)/(-lo),ys));
}
function drawSpec(){
  const padX=Math.max(40,W*.06), top=H*.08, bot=H*.82, w=W-padX*2, cw=w/BANDS, rows=22, rh=(bot-top)/rows, bw=cw-4;
  cx.fillStyle='rgba(230,169,75,.07)'; for(let i=0;i<BANDS;i++) cx.fillRect(padX+i*cw+2,top,bw,bot-top);
  for(let i=0;i<BANDS;i++){ const n=Math.round(Math.max(0,Math.min(1,(M.spec[i]+60)/60))*rows); if(!n) continue;
    const hot=Math.round(rows*.82), x=padX+i*cw+2;
    cx.fillStyle='#e6a94b'; cx.fillRect(x,bot-Math.min(n,hot)*rh,bw,Math.min(n,hot)*rh);
    if(n>hot){ cx.fillStyle='#f6c77a'; cx.fillRect(x,bot-n*rh,bw,(n-hot)*rh); } }
  for(let i=0;i<BANDS;i++){ const n=Math.round(Math.max(0,Math.min(1,(M.spec[i]+60)/60))*rows), d=Math.round(Math.max(0,Math.min(1,(M.dot[i]+60)/60))*rows);
    if(d>n){ cx.fillStyle='#f6d9a3'; cx.fillRect(padX+i*cw+2,bot-d*rh,bw,rh); } }
  cx.globalCompositeOperation='destination-out'; cx.fillStyle='#000';          // cut the rows into VFD cells
  for(let r=0;r<=rows;r++) cx.fillRect(padX,bot-r*rh-1.5,w,3);
  cx.globalCompositeOperation='source-over';
  cx.fillStyle='rgba(236,231,221,.4)'; cx.font='12px "IBM Plex Mono",monospace'; cx.textAlign='center'; cx.textBaseline='top';
  [['63',5],['250',11],['1k',17],['4k',23],['16k',29]].forEach(([l,i])=>cx.fillText(l,padX+i*cw+cw/2,bot+10));
}
/* ---------- built-in VU meters: the five Cadence designs, drawn live (no image files) ----------
   Each face's static parts are drawn once per size into hidden canvases; every frame only the
   needle and peak light are drawn. Same levels, scale and 1-second fall as the other VU meters. */
const BI_DESIGNS=[
 {id:'amber', name:"Cadence Amber", face:["#2b251c","#15120e"], lamp:"rgba(255,186,96,0.32)", scale:"#f1e6cf", minor:"rgba(241,230,207,0.6)", red:"#e0573f", needle:"#f8eedb",
  bezel:["#5a5040","#211d17"], hood:["#1a1712","#050404"], legend:"rgba(241,230,207,0.85)", led:"#ff5a3c"},
 {id:'ivory', name:"Ivory Classic", face:["#f4eddc","#ddd1b4"], lamp:"rgba(255,236,190,0.55)", scale:"#1b1814", minor:"rgba(27,24,20,0.55)", red:"#c1281f", needle:"#14110e",
  bezel:["#b9aa88","#5d5340"], hood:["#2e2a23","#0c0b09"], legend:"rgba(27,24,20,0.85)", chan:"#eee4cc", led:"#ff3b2a"},
 {id:'blue', name:"Midnight Blue", face:["#1a3b80","#0a1a40"], lamp:"rgba(120,190,255,0.34)", scale:"#f2f6ff", minor:"rgba(242,246,255,0.6)", red:"#ff6464", needle:"#ffffff",
  bezel:["#4c72c0","#101f45"], hood:["#0b1838","#02060f"], legend:"rgba(242,246,255,0.85)", led:"#ff5050"},
 {id:'graphite', name:"Graphite", face:["#2f3135","#17181b"], lamp:"rgba(255,255,255,0.06)", scale:"#ececed", minor:"rgba(236,236,237,0.55)", red:"#ff7432", needle:"#ff7a1a",
  bezel:["#62666d","#1c1d20"], hood:["#151618","#030304"], legend:"rgba(236,236,237,0.8)", led:"#ff7a1a"},
 {id:'green', name:"Phosphor Green", face:["#123222","#06140d"], lamp:"rgba(90,255,160,0.24)", scale:"#a3ffc8", minor:"rgba(163,255,200,0.55)", red:"#ff7a5a", needle:"#e6fff1",
  bezel:["#3f7d5b","#0c2418"], hood:["#08180f","#010402"], legend:"rgba(163,255,200,0.85)", led:"#ff6a4a"},
];
const BI={}; BI_DESIGNS.forEach(d=>BI[d.id]=d);
const BI_A0=-38, BI_SWEEP=76, BI_NUM="'Barlow Condensed','Arial Narrow',sans-serif";
let BIC={};                                          // cached face layers, by design + size + channel
const biLed=[0,0]; let biT=performance.now();

function biRR(g,x,y,w,h,r){ g.beginPath(); g.moveTo(x+r,y); g.arcTo(x+w,y,x+w,y+h,r); g.arcTo(x+w,y+h,x,y+h,r); g.arcTo(x,y+h,x,y,r); g.arcTo(x,y,x+w,y,r); g.closePath(); }
function biGeo(Wt,Ht){ const B=Math.round(Ht*0.028), r=Ht*0.085, x=B, y=B, w=Wt-2*B, h=Ht-2*B;
  return {B,r,x,y,w,h,ri:r-B*0.7,px:x+w/2,py:y+h*1.46,R:h*1.18}; }   // pivot just out of sight below the face
function biAng(f){ return (BI_A0+BI_SWEEP*f-90)*Math.PI/180; }

/* the parts that never move: face, scale, numbers, legend (base), and hood + glass (overlay) */
function biBuild(D,Wt,Ht,ch){
  const mk=()=>{ const c=document.createElement('canvas'); c.width=Math.round(Wt*DPR); c.height=Math.round(Ht*DPR);
    const g=c.getContext('2d'); g.setTransform(DPR,0,0,DPR,0,0); return [c,g]; };
  const [base,g]=mk(), [over,o]=mk(), G=biGeo(Wt,Ht), {x,y,w,h,ri,px,py,R}=G, ang=biAng, P=(a,rad)=>[px+Math.cos(a)*rad,py+Math.sin(a)*rad];
  // ---- base: bezel, face, lamp, scale, numbers, legend, unlit peak light ----
  let gr=g.createLinearGradient(0,0,0,Ht); gr.addColorStop(0,D.bezel[0]); gr.addColorStop(1,D.bezel[1]);
  g.fillStyle=gr; biRR(g,0,0,Wt,Ht,G.r); g.fill();
  g.strokeStyle="rgba(255,255,255,0.18)"; g.lineWidth=1; biRR(g,0.5,0.5,Wt-1,Ht-1,G.r); g.stroke();
  g.save(); biRR(g,x,y,w,h,ri); g.clip();
  gr=g.createLinearGradient(0,y,0,y+h); gr.addColorStop(0,D.face[0]); gr.addColorStop(1,D.face[1]); g.fillStyle=gr; g.fillRect(x,y,w,h);
  gr=g.createRadialGradient(px,y+h*0.70,h*0.05,px,y+h*0.70,w*0.55); gr.addColorStop(0,D.lamp); gr.addColorStop(0.6,D.lamp.replace(/[\d.]+\)$/,"0.08)")); gr.addColorStop(1,"rgba(0,0,0,0)");
  g.fillStyle=gr; g.fillRect(x,y,w,h);
  const lw=Math.max(1.2,h*0.0055);
  g.lineCap="butt"; g.strokeStyle=D.scale; g.lineWidth=lw; g.beginPath(); g.arc(px,py,R,ang(0),ang(vuFrac(0))); g.stroke();
  g.strokeStyle=D.red; g.lineWidth=lw; g.beginPath(); g.arc(px,py,R,ang(vuFrac(0)),ang(1)); g.stroke();
  g.lineWidth=h*0.026; g.beginPath(); g.arc(px,py,R-h*0.013,ang(vuFrac(0)),ang(1)); g.stroke();
  [-0.035,1.035].forEach(f=>{ const [sx,sy]=P(ang(f),R-h*0.013); g.fillStyle=D.minor; g.beginPath(); g.arc(sx,sy,h*0.011,0,Math.PI*2); g.fill();
    g.strokeStyle="rgba(0,0,0,0.35)"; g.lineWidth=1; g.stroke(); });                                   // stop pins
  const fs=Math.round(h*0.068), LR=R+h*0.115;
  const along=(txt,tx,ty,a)=>{ g.save(); g.translate(tx,ty); g.rotate(a+Math.PI/2); g.fillText(txt,0,0); g.restore(); };
  g.textAlign="center"; g.textBaseline="middle"; g.font=`600 ${fs}px ${BI_NUM}`;
  const tick=(v,len,wid,col)=>{ const a=ang(vuFrac(v)), [x1,y1]=P(a,R), [x2,y2]=P(a,R+len); g.strokeStyle=col; g.lineWidth=wid;
    g.beginPath(); g.moveTo(x1,y1); g.lineTo(x2,y2); g.stroke(); return a; };
  [-15,-6,-4].forEach(v=>tick(v,h*0.030,lw,D.minor));
  [-20,-10,-7,-5,-3,-2,-1,0,1,2,3].forEach(v=>{ const c=v>0?D.red:D.scale, a=tick(v,h*0.055,lw*1.4,c);
    const [tx,ty]=P(a,LR); g.fillStyle=c; along(String(Math.abs(v)),tx,ty,a); });
  g.font=`600 ${Math.round(fs*1.05)}px ${BI_NUM}`;
  let [mx,my]=P(ang(-0.006),LR); g.fillStyle=D.scale; along("\u2212",mx,my,ang(-0.006));
  [mx,my]=P(ang(0.965),LR); g.fillStyle=D.red; g.fillText("+",mx,my);
  const R2=R*0.86; g.strokeStyle=D.minor; g.lineWidth=lw*0.8; g.beginPath(); g.arc(px,py,R2,ang(0),ang(vuFrac(0))); g.stroke();
  g.font=`500 ${Math.round(h*0.044)}px ${BI_NUM}`; g.fillStyle=D.minor;
  [0,20,40,50,60,80,100].forEach(p=>{ const f=p===0?0:vuFrac(20*Math.log10(p/100)), a=ang(f), lab=p===0||p===50||p===100,
    [x1,y1]=P(a,R2), [x2,y2]=P(a,R2-h*(lab?0.03:0.018)); g.beginPath(); g.moveTo(x1,y1); g.lineTo(x2,y2); g.stroke();
    if(lab){ const [tx,ty]=P(a,R2-h*0.06); along(p===0?"0":p+"%",tx,ty,a); } });
  g.fillStyle=D.legend; g.font=`600 ${Math.round(h*0.12)}px ${BI_NUM}`; g.fillText("VU",px,y+h*0.70);
  g.font=`500 ${Math.round(h*0.036)}px ${BI_NUM}`; g.save(); if(g.letterSpacing!==undefined) g.letterSpacing=`${Math.round(h*0.012)}px`;
  g.globalAlpha=0.7; g.fillText("CADENCE",px,y+h*0.785); g.restore();
  const lx=x+w-h*0.12, ly=y+h*0.12, lr=h*0.022;
  g.fillStyle="rgba(0,0,0,0.45)"; g.beginPath(); g.arc(lx,ly,lr,0,Math.PI*2); g.fill(); g.strokeStyle="rgba(255,255,255,0.25)"; g.lineWidth=1; g.stroke();
  g.fillStyle=D.minor; g.font=`500 ${Math.round(h*0.034)}px ${BI_NUM}`; g.textAlign="right"; g.fillText("PEAK",lx-lr*2.2,ly+1);
  g.restore();
  // ---- overlay: pivot hood, channel letter, inner shadow, glass ----
  o.save(); biRR(o,x,y,w,h,ri); o.clip();
  // (no pivot hood or channel letter: the needle runs off the bottom edge to a pivot just out of sight)
  gr=o.createLinearGradient(0,y,0,y+h*0.10); gr.addColorStop(0,"rgba(0,0,0,0.35)"); gr.addColorStop(1,"rgba(0,0,0,0)"); o.fillStyle=gr; o.fillRect(x,y,w,h*0.10);
  gr=o.createLinearGradient(x,y,x+w*0.6,y+h*0.6); gr.addColorStop(0,"rgba(255,255,255,0.07)"); gr.addColorStop(0.5,"rgba(255,255,255,0.02)"); gr.addColorStop(0.51,"rgba(255,255,255,0)");
  o.fillStyle=gr; o.fillRect(x,y,w,h);
  o.restore();
  return {base,over,G,lx,ly,lr};
}

/* one meter: cached base, live peak light, needle, cached overlay */
function biMeter(D,X,Y,Wt,Ht,ch,pos,lit){
  const key=D.id+'|'+Math.round(Wt)+'x'+Math.round(Ht)+'|'+ch+'|'+DPR;
  const L=BIC[key]||(BIC[key]=biBuild(D,Wt,Ht,ch)), {x,y,w,h,ri,px,py,R}=L.G;
  cx.drawImage(L.base,X,Y,Wt,Ht);
  cx.save(); cx.translate(X,Y);
  if(lit){ const gr=cx.createRadialGradient(L.lx,L.ly,0,L.lx,L.ly,L.lr*4); gr.addColorStop(0,D.led); gr.addColorStop(1,"rgba(0,0,0,0)");
    cx.fillStyle=gr; cx.fillRect(L.lx-L.lr*4,L.ly-L.lr*4,L.lr*8,L.lr*8); cx.fillStyle=D.led; cx.beginPath(); cx.arc(L.lx,L.ly,L.lr,0,Math.PI*2); cx.fill(); }
  biRR(cx,x,y,w,h,ri); cx.clip();
  const a=biAng(Math.max(0,Math.min(1,pos))), tip=R*1.07, n=[Math.cos(a+Math.PI/2),Math.sin(a+Math.PI/2)];
  const W2=Math.max(1.1,h*0.0078), tw=0.95;                                       // bold shaft, fine pointer
  const tx=px+Math.cos(a)*tip, ty=py+Math.sin(a)*tip, mx=px+Math.cos(a)*tip*0.82, my=py+Math.sin(a)*tip*0.82;
  const needle=(dx,dy,col)=>{ cx.fillStyle=col; cx.beginPath();
    cx.moveTo(px+n[0]*W2+dx,py+n[1]*W2+dy); cx.lineTo(mx+n[0]*W2+dx,my+n[1]*W2+dy); cx.lineTo(tx+n[0]*tw+dx,ty+n[1]*tw+dy);
    cx.lineTo(tx-n[0]*tw+dx,ty-n[1]*tw+dy); cx.lineTo(mx-n[0]*W2+dx,my-n[1]*W2+dy); cx.lineTo(px-n[0]*W2+dx,py-n[1]*W2+dy); cx.closePath(); cx.fill(); };
  needle(h*0.009,h*0.012,"rgba(0,0,0,0.26)"); needle(0,0,D.needle);
  cx.restore();
  cx.drawImage(L.over,X,Y,Wt,Ht);
}

/* the pair, laid out for the full view or the Mini Meters box */
function drawBuiltin(id){
  const D=BI[id]; if(!D) return;
  const now=performance.now(), dt=Math.min(0.1,(now-biT)/1000); biT=now;
  [0,1].forEach(c=>{ if(M.cap[c]>=vuFrac(1)) biLed[c]=0.3; else biLed[c]=Math.max(0,biLed[c]-dt); });   // peak light: past +1, brief hold
  const AR=548/310, gap=OUT?Math.max(28,W*0.05):Math.max(12,W*0.025);
  const mw=Math.min((W-gap-(OUT?2*gap:0))/2,(H-RES)*AR), mh=mw/AR, x0=(W-(2*mw+gap))/2, y0=(H-RES-mh)/2+(OUT?8:0);
  biMeter(D,x0,y0,mw,mh,'L',M.cap[0],biLed[0]>0); biMeter(D,x0+mw+gap,y0,mw,mh,'R',M.cap[1],biLed[1]>0);
}

let last=performance.now();
function frame(now){
  const dt=Math.min(.05,(now-last)/1000); last=now;
  if(metersOn()) useCanvas(V()==='mini'?'mini':'full');
  if(metersOn()&&W>0){
    takeFrame(now); step(dt); cx.clearRect(0,0,W,H);
    if(S.style==='vu'){ const gap=Math.max(OUT?20:12,W*.03);
      const mw=Math.min((W-gap*(OUT?3:1))/2,(H-RES)*1.5), mh=mw/1.5, y=(H-RES-mh)/2+(OUT?8:0), x=(W-(mw*2+gap))/2;
      drawVU(x,y,mw,mh,'L',M.cap[0],M.led[0]); drawVU(x+mw+gap,y,mw,mh,'R',M.cap[1],M.led[1]); }
    else if(S.style.startsWith('bi:')) drawBuiltin(S.style.slice(3));
    else if(S.style==='skin') drawSkin();
    else if(S.style.startsWith('kv:')){ KV.levels(M.cap[0],M.cap[1],M.jp[0],M.jp[1]); KV.draw(S.style.slice(3),cx,W,H,OUT); }
    else if(S.style==='bars') drawBars(); else drawSpec();
  }
  requestAnimationFrame(frame);
}
requestAnimationFrame(frame);
if(document.fonts) document.fonts.ready.then(()=>{ face=null; BIC={}; fit(); });   // redraw cached faces in the real typeface

/* ---------------- open / close ---------------- */
async function openFull(){
  if(PLAYER==='-'||!hasTrack||S.open) return;
  S.open=true; document.body.classList.add('nf-open'); root.hidden=false; root.classList.remove('idle'); setMode(S.mode,true); setStyle(store.get('style','vu'));
  S.lastTrack=null; S.shown=null; avail=null; frames=[]; loadPacks();
  fetch('/np/output',{cache:'no-store'}).then(r=>r.json()).then(o=>{ S.out=o; paintMeta(); showMsg(); }).catch(()=>{});
  await nfPoll(); paintDeck(); wake(); fit();
  clearInterval(S.pollT); S.pollT=setInterval(nfPoll,1500); clearInterval(S.deckT); S.deckT=setInterval(paintDeck,250);
}
function closeFull(){
  if(!S.open) return; S.open=false; document.body.classList.remove('nf-open'); closeQ(true); root.hidden=true; root.classList.remove('idle');
  clearInterval(S.pollT); clearInterval(S.deckT); clearTimeout(S.idleT); syncFeed();
}
window.nfOpen=openFull; window.nfClose=closeFull;
$('nf-back').onclick=closeFull;
document.addEventListener('keydown',e=>{ if(e.key!=='Escape'||!S.open) return; if(S.qOpen) closeQ(); else closeFull(); });
// the album page's cover opens full screen when that album is the one playing
document.addEventListener('click',e=>{ if(S.open) return; const c=e.target.closest('.avd.playing .d-cover .cover');
  if(c&&!e.target.closest('#ripview,#setview')) openFull(); });
setStyle(store.get('style','vu'));
})();
</script></body></html>'''


COVER_SIZES = (120, 360, 720, 1000)          # thumbnails, grid tiles, an album's page, full-screen now playing


def sized_cover(cid, size):
    """LMS resizes and caches covers itself (mode m: fit, never enlarge), so the Pi only fetches what it shows."""
    return f"{BASE}/music/{cid}/cover_{size}x{size}_m.jpg" if size in COVER_SIZES else f"{BASE}/music/{cid}/cover.jpg"


def sized_proxy(url, size):
    """The same for LMS's image proxy (stream artwork, picons): the size goes in the image's name."""
    if size not in COVER_SIZES:
        return url
    m = re.match(r"^(.*/music/[^/]+)/cover(?:_[^./]*)?(\.(?:jpe?g|png|gif))?$", url, re.I)
    if m:                                                   # a library cover given as a path
        return f"{m.group(1)}/cover_{size}x{size}_m{m.group(2) or '.jpg'}"
    if "/imageproxy/" not in url:
        return url
    m = re.match(r"^(.*/imageproxy/[^/]+)/image(\.(?:jpe?g|png|gif))?$", url, re.I)
    return f"{m.group(1)}/image_{size}x{size}_m{m.group(2) or '.jpg'}" if m else url


def art_target(u):
    """A stream's picture (a TVHeadend picon, Bandcamp art...): always fetched through LMS's own image proxy,
    so the Pi only ever talks to LMS. Accepts LMS paths (/imageproxy/..., /music/..., and the apps' own
    logos under /plugins/...) and plain web addresses."""
    if not u or len(u) > 2000 or ".." in u or any(ord(c) < 32 or c == " " for c in u):
        return None
    if u.startswith("/imageproxy/"):
        return BASE + u                                   # the image proxy's own address is percent-encoded by design
    if u.startswith("/music/") or u.startswith("/plugins/") or u.startswith("/html/"):
        return None if "%" in u or "\\" in u else BASE + u   # plain paths only: no encoded dots, no backslashes
    if re.match(r"https?://", u, re.I):
        return BASE + "/imageproxy/" + quote(u, safe="") + "/image.png"
    return None


class Handler(http.server.BaseHTTPRequestHandler):
    def _send(self, code, body, ctype, cache=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        if cache:
            self.send_header("Cache-Control", cache)
        self.end_headers()
        self.wfile.write(body)

    def _proxy_image(self, url, drop_tiny=False, quiet=False):
        """Pass a picture on from LMS. quiet: on failure send nothing and return False, so the caller can try another way."""
        try:
            with urllib.request.urlopen(url, timeout=15) as r:
                data = r.read()
                ctype = r.headers.get_content_type() or "image/jpeg"
            if not ctype.startswith("image/") or len(data) < 64 or (drop_tiny and len(data) < 900):
                raise ValueError("not a picture")
            self._send(200, data, ctype, cache="max-age=86400")
            return True
        except Exception:
            if not quiet:
                self.send_error(404)
            return False

    def _rip(self, method, path, body=None):
        """Pass a request through to the cadence-ripper service."""
        try:
            req = urllib.request.Request(
                RIP_URL + path, data=body, method=method,
                headers={"Content-Type": "application/json"} if body is not None else {})
            with urllib.request.urlopen(req, timeout=6) as r:
                self._send(r.status, r.read(), r.headers.get("Content-Type", "application/json"),
                           cache=r.headers.get("Cache-Control") or "no-store")
        except urllib.error.HTTPError as e:
            self._send(e.code, e.read(), e.headers.get("Content-Type", "application/json"), cache="no-store")
        except Exception:
            self._send(503, b'{"error":"ripper unavailable"}', "application/json", cache="no-store")

    def do_GET(self):
        p = urlparse(self.path)
        if p.path in ("/", "/index.html"):
            body = PAGE.replace("__PLAYER_MAC__", PLAYER_MAC).replace("__IS_LOCAL__", "1" if self._is_local() else "0").replace("__METER_LOWLAT__", "1" if METER_LOW_LATENCY else "0").encode("utf-8")
            self._send(200, body, "text/html; charset=utf-8")
        elif p.path in ("/favicon.svg", "/favicon.ico"):
            if p.path == "/favicon.ico":                          # older browsers ask for this by name
                self._send(200, ICON_PNG["/icon-192.png"], "image/png", cache="max-age=604800")
            else:
                self._send(200, ICON_SVG, "image/svg+xml", cache="max-age=604800")
        elif p.path in ICON_PNG:
            self._send(200, ICON_PNG[p.path], "image/png", cache="max-age=604800")
        elif p.path == "/bp/stream":
            self._bp_stream(parse_qs(p.query))
        elif p.path == "/saved":
            room = (parse_qs(p.query).get("room") or [""])[0].lower()
            with SAVED_LOCK:
                d = saved_read().get(room) or {}
            self._send(200, json.dumps({"stations": d.get("stations", []), "shows": d.get("shows", [])}).encode(), "application/json", cache="no-store")
        elif p.path == "/time":
            self._send(200, json.dumps({"t": time.time() * 1000}).encode(), "application/json", cache="no-store")
        elif p.path == "/fonts.css":
            self._send(200, fonts_css().encode(), "text/css; charset=utf-8", cache="no-cache")
        elif p.path.startswith("/fonts/"):
            name = p.path[len("/fonts/"):]
            path = os.path.join(FONT_DIR, name)
            if name not in FONTS or not os.path.exists(path):
                self.send_error(404); return
            with open(path, "rb") as fh:
                self._send(200, fh.read(), "font/ttf", cache="max-age=31536000")
        elif p.path == "/img":
            aid = (parse_qs(p.query).get("artist") or [""])[0]
            if not aid.isdigit():
                self.send_error(404); return
            self._proxy_image(f"{BASE}/imageproxy/mai/artist/{aid}/image_360x360_m.png", drop_tiny=True)   # wall tile size
        elif p.path == "/cover":
            cid = (parse_qs(p.query).get("id") or [""])[0]
            if not cid or not set(cid) <= HEXSET:
                self.send_error(404); return
            try:
                size = int((parse_qs(p.query).get("s") or ["0"])[0])
            except ValueError:
                size = 0
            self._proxy_image(sized_cover(cid, size))
        elif p.path == "/art":
            q = parse_qs(p.query)
            target = art_target((q.get("u") or [""])[0])
            if not target:
                self.send_error(404); return
            try:
                size = int((q.get("s") or ["0"])[0])
            except ValueError:
                size = 0
            sized = sized_proxy(target, size)
            if sized != target and self._proxy_image(sized, quiet=True):
                return
            self._proxy_image(target)                      # LMS couldn't make the sized copy: the picture as it is
        elif p.path == "/meters":
            self._send(200, json.dumps({"packs": meter_packs(), "dir": METERS_DIR}).encode(), "application/json", cache="no-store")
        elif p.path.startswith("/meters/"):
            self._meter_file(unquote(p.path[len("/meters/"):]))
        elif p.path == "/np/output":
            self._send(200, json.dumps(output_info()).encode(), "application/json", cache="no-store")
        elif p.path == "/levels":
            self._levels(pcm="pcm=1" in (p.query or ""))
        elif p.path == "/bt":
            st = bt_status() if bt_installed() else {"installed": False}
            st.setdefault("installed", True)
            self._send(200, json.dumps(st).encode(), "application/json", cache="no-store")
        elif p.path == "/sys/info":
            info = system_info()
            info["local"] = self._is_local()
            self._send(200, json.dumps(info).encode(), "application/json", cache="no-store")
        elif p.path.startswith("/rip/") and p.path[4:] in RIP_GET:
            self._rip("GET", p.path[4:] + ("?" + p.query if p.query else ""))
        else:
            self.send_error(404)

    def _meter_file(self, rel):
        root = os.path.realpath(METERS_DIR)
        fp = os.path.realpath(os.path.join(root, rel))
        ctype = METER_TYPES.get(os.path.splitext(fp)[1].lower())
        if not ctype or not fp.startswith(root + os.sep) or not os.path.isfile(fp):
            return self.send_error(404)
        with open(fp, "rb") as f:
            self._send(200, f.read(), ctype, cache="max-age=86400")

    def _levels(self, pcm=False):
        """Server-sent events: ~60 level frames a second while someone is watching the meters."""
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "keep-alive")
        self.end_headers()
        try:                                             # send every reading at once; don't let TCP bundle them up
            self.connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except OSError:
            pass
        vis = VisReader()
        try:
            while True:
                t0 = time.time()
                f = vis.frame(pcm=pcm) if PLAYER_MAC else {"avail": False}
                self.wfile.write(("data: " + json.dumps(f) + "\n\n").encode())
                self.wfile.flush()
                time.sleep(max(0.004, (1 / 60 if f.get("run") else 0.1) - (time.time() - t0)))    # 60 a second while playing, 10 while silent
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass
        finally:
            vis.close()

    def _bp_stream(self, q):
        """This browser as an LMS player: frames [u32 kind][u32 rate][u32 bytes][f64 heard-at ms, Pi clock] + data.
        kind 1 audio 16-bit, 5 audio 24-bit, 2 flush, 3 volume (gain in the time field), 4 status text, 0 keep-alive."""
        mac = (q.get("mac", [""])[0] or "").lower()
        name = re.sub(r"[\x00-\x1f]", "", (q.get("name", ["Browser"])[0] or "Browser"))[:40] or "Browser"
        if not BP_MAC_RE.fullmatch(mac):
            return self.send_error(400)
        with BP_LOCK:
            pl = BP.get(mac)
            if pl and (not pl.alive or pl.name != name):     # renamed (or gone): reconnect so LMS learns the new name
                pl.alive = False; pl.join(3); pl = None
            if not pl:
                pl = BrowserPlayer(LMS_HOST, mac, name); pl.start(); BP[mac] = pl
            pl.gen += 1; gen = pl.gen; pl.detached_at = None
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        try:
            self.connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except OSError:
            pass
        time.sleep(0.3); pl.attach()
        try:
            while pl.gen == gen and pl.alive:
                try:
                    kind, rate, t, data = pl.out.get(timeout=1.0)
                except queue.Empty:
                    kind, rate, t, data = 0, 0, 0.0, b""
                self.wfile.write(struct.pack("<IIId", kind, rate, len(data), t) + data)
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass
        finally:
            if pl.gen == gen:
                pl.detached_at = time.time()

    def _is_local(self):
        return self.client_address[0] in ("127.0.0.1", "::1", "::ffff:127.0.0.1")

    def _json(self, code, obj):
        self._send(code, json.dumps(obj).encode(), "application/json", cache="no-store")

    def _power(self):
        n = int(self.headers.get("Content-Length", 0))
        try:
            body = json.loads(self.rfile.read(n) or b"{}")
        except ValueError:
            body = {}
        action = body.get("action")
        if action not in POWER_CMDS:
            return self._json(400, {"error": "unknown action"})
        if not self._is_local():
            return self._json(403, {"error": "remote", "message": "Power controls only work on the player\u2019s own screen."})
        cmd = POWER_CMDS[action]
        # is the permission rule in place? (sudo -l checks without running anything)
        if subprocess.run(["sudo", "-n", "-l"] + cmd, capture_output=True).returncode != 0:
            return self._json(500, {"error": "permission",
                                    "message": "Power controls aren\u2019t enabled yet. Re-run cadence-kiosk.sh to enable them."})
        if action != "restart-app":
            rs = _rip_call("/status")
            if rs and rs.get("state") == "ripping":
                if not body.get("force"):
                    return self._json(409, {"error": "rip", "message": "A CD is being ripped."})
                _rip_call("/cancel", b"{}")
            if PLAYER_MAC:
                try:
                    _lms_call(["pause", "1"], PLAYER_MAC)     # stop cleanly, not mid-note
                except Exception:
                    pass
        # answer first, then act, so the screen can show what's happening
        threading.Timer(1.0, lambda: subprocess.Popen(
            ["sudo", "-n"] + cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL, start_new_session=True)).start()
        return self._json(202, {"ok": True})

    def do_POST(self):
        if self.path == "/sys/power":
            return self._power()
        if self.path == "/bt":
            n = int(self.headers.get("Content-Length", 0) or 0)
            try:
                r = json.loads(self.rfile.read(min(n, 4096)) or b"{}")
            except ValueError:
                r = {}
            ok = bt_installed() and bt_start(str(r.get("op", "")), str(r.get("mac", "") or ""))
            return self._json(202 if ok else 409, {"ok": bool(ok)})
        if self.path.startswith("/rip/") and self.path[4:] in RIP_POST:
            n = int(self.headers.get("Content-Length", 0))
            self._rip("POST", self.path[4:], self.rfile.read(n) if n else b"{}")
            return
        if self.path == "/bp/report":                        # a browser player says how closely it keeps to time
            n = int(self.headers.get("Content-Length", 0) or 0)
            try:
                r = json.loads(self.rfile.read(min(n, 4096)) or b"{}")
            except ValueError:
                r = {}
            pl = BP.get(str(r.get("mac", "")).lower())
            if pl:
                pl.on_report(r)
            self._send(200 if pl else 404, b"{}", "application/json", cache="no-store")
            return
        if self.path == "/saved":
            n = int(self.headers.get("Content-Length", 0) or 0)
            try:
                r = json.loads(self.rfile.read(min(n, 16384)) or b"{}")
            except ValueError:
                r = {}
            out = saved_change(str(r.get("room", "")).lower(), r.get("op"), r.get("item") or {})
            self._send(200 if out is not None else 400, json.dumps(out or {}).encode(), "application/json", cache="no-store")
            return
        if self.path != "/lms":
            self.send_error(404); return
        length = int(self.headers.get("Content-Length", 0))
        payload = self.rfile.read(length)
        try:
            req = urllib.request.Request(
                LMS, data=payload, headers={"Content-Type": "application/json"})
            with urllib.request.urlopen(req, timeout=10) as r:
                data = r.read()
            data = sc_filter(payload, data)
            self._send(200, data, "application/json")
        except Exception as e:
            self.send_error(502, str(e))

    def log_message(self, *a):
        pass


if __name__ == "__main__":
    if not fonts_local():
        threading.Thread(target=fetch_fonts, daemon=True).start()
    print(f"Cadence server on http://0.0.0.0:{PORT}  (LMS: {LMS}, player: {PLAYER_MAC or 'none'}, ripper: {RIP_URL})")
    try:
        http.server.ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
    except KeyboardInterrupt:
        print("\nstopped")
PY

chmod +x "$USER_HOME/cadence/artist_grid_server.py"

# Save the fonts on the Pi, so the screen never waits on the internet for them
# (if this can't reach the internet, Cadence saves them itself the first time it can)
mkdir -p "$USER_HOME/cadence/fonts"
GF=https://raw.githubusercontent.com/google/fonts/main/ofl
for pair in "SpaceGrotesk.ttf spacegrotesk/SpaceGrotesk%5Bwght%5D.ttf" "Manrope.ttf manrope/Manrope%5Bwght%5D.ttf" \
            "IBMPlexMono-Regular.ttf ibmplexmono/IBMPlexMono-Regular.ttf" "IBMPlexMono-Medium.ttf ibmplexmono/IBMPlexMono-Medium.ttf" \
            "BarlowCondensed-Medium.ttf barlowcondensed/BarlowCondensed-Medium.ttf" "BarlowCondensed-SemiBold.ttf barlowcondensed/BarlowCondensed-SemiBold.ttf"; do
  set -- $pair
  [ -s "$USER_HOME/cadence/fonts/$1" ] || curl -fsSL --max-time 60 -o "$USER_HOME/cadence/fonts/$1" "$GF/$2" || rm -f "$USER_HOME/cadence/fonts/$1"
done

# Run it as a service, enabled at boot
sudo bash -c "cat > /etc/systemd/system/cadence-kiosk.service <<EOF
[Unit]
Description=Cadence kiosk server (artist grid + LMS proxy)
After=network.target
[Service]
Type=simple
User=$USER
EnvironmentFile=/etc/cadence-kiosk.conf
ExecStart=/usr/bin/python3 $USER_HOME/cadence/artist_grid_server.py
Restart=on-failure
RestartSec=5
[Install]
WantedBy=multi-user.target
EOF"

sudo systemctl daemon-reload
sudo systemctl enable cadence-kiosk
sudo systemctl restart cadence-kiosk

# Settings -> Power: let Cadence run exactly these three commands as root, nothing else.
# Checked with visudo first, so a bad rule can never break sudo.
SUDOERS_TMP="$(mktemp)"
cat > "$SUDOERS_TMP" <<EOF
# Cadence Settings -> Power (installed by cadence-kiosk.sh)
$USER ALL=(root) NOPASSWD: /usr/bin/systemctl poweroff, /usr/bin/systemctl reboot, /usr/bin/systemctl --no-block restart cadence-kiosk
EOF
if sudo visudo -cf "$SUDOERS_TMP" >/dev/null; then
  sudo install -m 0440 -o root -g root "$SUDOERS_TMP" /etc/sudoers.d/cadence-power
  echo "✔ Power controls enabled (Settings → Power)"
else
  echo "⚠️  Power controls not enabled: the permission rule failed its check."
fi
rm -f "$SUDOERS_TMP"

###############################################
# CHROMIUM KIOSK (full screen, points at the local server)
###############################################

# keep a display scale set by hand on an earlier install
SCALE="$(grep -oE 'force-device-scale-factor=[0-9.]+' "$USER_HOME/start-kiosk.sh" 2>/dev/null | head -1 | cut -d= -f2 || true)"
SCALE="${SCALE:-1.0}"

cat <<'EOF' > "$USER_HOME/start-kiosk.sh"
#!/bin/bash
# Wait for the local kiosk server to come up before launching the browser
for i in $(seq 1 30); do
  (echo > /dev/tcp/127.0.0.1/__WEBPORT__) >/dev/null 2>&1 && break
  sleep 1
done
# The browser keeps its data in your home folder, so Cadence's settings (meter, accent colour,
# cover size, screensaver) survive a reboot. /tmp is emptied every time the Pi starts.
PROFILE="$HOME/.config/cadence-kiosk"
mkdir -p "$PROFILE"
# After a power cut: clear Chromium's "already running" locks and mark the last run as a clean exit
rm -f "$PROFILE"/Singleton* 2>/dev/null
sed -i 's/"exited_cleanly":false/"exited_cleanly":true/; s/"exit_type":"[A-Za-z]*"/"exit_type":"Normal"/' "$PROFILE/Default/Preferences" 2>/dev/null
chromium \
  --noerrdialogs \
  --disable-infobars \
  --kiosk "http://localhost:__WEBPORT__" \
  --force-device-scale-factor=__SCALE__ \
  --ozone-platform=wayland \
  --user-data-dir="$PROFILE" \
  --no-first-run \
  --no-default-browser-check \
  --disable-session-crashed-bubble \
  --disable-features=AutofillServerCommunication,TranslateUI \
  --password-store=basic \
  --enable-gpu-rasterization \
  --ignore-gpu-blocklist \
  --enable-zero-copy \
  --autoplay-policy=no-user-gesture-required
EOF

sed -i "s/__WEBPORT__/$WEB_PORT/g; s/__SCALE__/$SCALE/" "$USER_HOME/start-kiosk.sh"
chmod +x "$USER_HOME/start-kiosk.sh"

###############################################
# AUTOLOGIN + LABWC AUTOSTART (full kiosk mode)
###############################################

mkdir -p "$USER_HOME/.config/labwc"
AUTOSTART_FILE="$USER_HOME/.config/labwc/autostart"
touch "$AUTOSTART_FILE"
grep -qxF "$USER_HOME/start-kiosk.sh &" "$AUTOSTART_FILE" || echo "$USER_HOME/start-kiosk.sh &" >> "$AUTOSTART_FILE"

sudo mkdir -p /usr/share/xsessions
sudo bash -c 'cat > /usr/share/xsessions/labwc.desktop <<EOF
[Desktop Entry]
Name=Labwc
Exec=labwc
Type=Application
EOF'

sudo mkdir -p /etc/systemd/system/getty@tty1.service.d
sudo bash -c "cat > /etc/systemd/system/getty@tty1.service.d/autologin.conf <<EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin $USER --noclear %I \$TERM
EOF"

BASH_PROFILE="$USER_HOME/.bash_profile"
if ! grep -qxF '[[ -z $DISPLAY && $XDG_VTNR -eq 1 ]] && exec labwc' "$BASH_PROFILE" 2>/dev/null; then
  echo '[[ -z $DISPLAY && $XDG_VTNR -eq 1 ]] && exec labwc' >> "$BASH_PROFILE"
fi

sudo chown -R "$USER:$USER" \
  "$USER_HOME/.config" \
  "$USER_HOME/cadence" \
  "$USER_HOME/start-kiosk.sh" \
  "$BASH_PROFILE"

echo ""
echo "✅ Installation complete."
echo "  - Kiosk server running on http://localhost:$WEB_PORT (service: cadence-kiosk)"
echo "  - Talking to LMS at http://$SERVER_HOST:$SERVER_PORT"
echo "  - Chromium will boot full-screen into the artist wall"
echo "  - Auto-login enabled for '$USER'; Labwc starts automatically"
echo ""
echo "  To change the server later:  edit /etc/cadence-kiosk.conf then"
echo "                               sudo systemctl restart cadence-kiosk"
echo "  To change display scaling:   edit --force-device-scale-factor in ~/start-kiosk.sh"
echo ""

if [ -n "${CADENCE_NO_REBOOT:-}" ]; then
  REBOOT=n                                 # the all-in-one installer reboots once, at the very end
else
  read -p "Reboot now to apply changes? (y/n): " REBOOT
fi
if [[ "$REBOOT" =~ ^[Yy]$ ]]; then
  sudo reboot
elif [ -z "${CADENCE_NO_REBOOT:-}" ]; then
  echo "Reboot later to start the kiosk. To preview the page now without rebooting,"
  echo "open http://localhost:$WEB_PORT in a browser, or http://<pi-ip>:$WEB_PORT from your PC."
fi
CADENCE_KIOSK_SH_END
cat > "$WORK/cadence-audio.sh" <<'CADENCE_AUDIO_SH_END'
#!/bin/bash
set -eo pipefail

# ============================================================================
# Cadence — audio add-on
# Adds a local Squeezelite player to a Cadence appliance so it plays out of its
# own DAC. Run AFTER cadence-kiosk.sh (reads the LMS address from its config).
#   bash cadence-audio.sh
# Additive: adds cadence-player.service + one config line, touches nothing else.
# ============================================================================

USER_HOME=$(eval echo "~$USER")
CONF="/etc/cadence-kiosk.conf"

echo ""
echo "🔊 Cadence audio add-on"
echo "-----------------------"

sudo apt update
sudo apt install -y squeezelite alsa-utils

# The Debian squeezelite package auto-starts its OWN player via an init.d
# service, named after the hostname (e.g. "Test"), which shows up in LMS as a
# duplicate and fights our instance for the DAC. Retire it — we run our own
# named service below. (Your kiosk installer did the same.)
sudo systemctl stop squeezelite 2>/dev/null || true
sudo systemctl disable squeezelite 2>/dev/null || true
sudo rm -f /etc/init.d/squeezelite 2>/dev/null || true
sudo systemctl daemon-reload
# On a re-run, free the DAC so the tests below can use it (restarted at the end)
sudo systemctl stop cadence-player 2>/dev/null || true

# --- LMS address (reuse the base install's config) --------------------------
HOST=""
if [ -f "$CONF" ]; then
  URL="$(grep -oE 'http://[^"]+/jsonrpc\.js' "$CONF" | head -1)"
  HOST="${URL#http://}"; HOST="${HOST%%/*}"; HOST="${HOST%%:*}"
fi
[ -n "${CADENCE_LMS_HOST:-}" ] && HOST="$CADENCE_LMS_HOST"
if [ -z "$HOST" ]; then
  read -p "LMS server address (IP or hostname): " HOST
fi
echo "Using LMS server: $HOST  (player connects on the SlimProto port 3483)"

# --- Enumerate outputs with their real names --------------------------------
DEVICES=(); LABELS=(); ISUSB=()
current=""
while IFS= read -r line; do
  if [[ "$line" =~ ^plughw:CARD= ]]; then
    if [ -n "$current" ]; then
      c="$(echo "$current" | sed -n 's/^plughw:CARD=\([^,]*\).*/\1/p')"
      DEVICES+=("$current"); LABELS+=("$c"); ISUSB+=("0")
    fi
    current="$line"
  elif [ -n "$current" ] && [[ "$line" =~ ^[[:space:]]+ ]]; then
    desc="$(echo "$line" | sed 's/^[[:space:]]*//')"
    DEVICES+=("$current"); LABELS+=("$desc")
    if echo "$desc $current" | grep -qi usb; then ISUSB+=("1"); else ISUSB+=("0"); fi
    current=""
  fi
done < <(aplay -L 2>/dev/null | grep -A1 '^plughw:CARD=' || true)
if [ -n "$current" ]; then
  c="$(echo "$current" | sed -n 's/^plughw:CARD=\([^,]*\).*/\1/p')"
  DEVICES+=("$current"); LABELS+=("$c"); ISUSB+=("0")
fi

COUNT=${#DEVICES[@]}
TESTDEV="${CADENCE_AUDIO_DEVICE:-}"        # chosen (and tested) already by cadence-install.sh

# auto-pick a lone USB DAC, or the only device present
usb=()
for i in "${!ISUSB[@]}"; do [ "${ISUSB[$i]}" = "1" ] && usb+=("$i"); done
sel=-1
if [ -n "$TESTDEV" ]; then
  echo "Output: $TESTDEV"
elif [ "${#usb[@]}" -eq 1 ]; then
  sel=${usb[0]}
  echo ""
  echo "Found USB DAC: ${LABELS[$sel]}"
  read -p "Use this output? [Y/n]: " ok
  case "${ok:-Y}" in [nN]*) sel=-1 ;; esac
elif [ "$COUNT" -eq 1 ]; then
  sel=0
  echo "Only one output found: ${LABELS[0]}"
fi

if [ -n "$TESTDEV" ]; then
  :
elif [ "$sel" -lt 0 ]; then
  echo ""
  if [ "$COUNT" -eq 0 ]; then
    echo "No plughw outputs detected."
    read -p "Enter an ALSA device manually (e.g. plughw:0,0): " TESTDEV
  else
    echo "Available outputs:"
    for i in "${!DEVICES[@]}"; do printf "  %d. %s\n" "$((i+1))" "${LABELS[$i]}"; done
    read -p "Choose (1-$COUNT) or type a device name: " inp
    if [[ "$inp" =~ ^[0-9]+$ ]] && [ "$inp" -ge 1 ] && [ "$inp" -le "$COUNT" ]; then
      TESTDEV="${DEVICES[$((inp-1))]}"
    else
      TESTDEV="$inp"
    fi
  fi
else
  TESTDEV="${DEVICES[$sel]}"
fi

if [ -z "$TESTDEV" ]; then echo "❌ No output selected."; exit 1; fi

# --- Test tone (safe plughw path) -------------------------------------------
if [ -z "${CADENCE_SKIP_TONE:-}" ]; then
  echo ""
  echo "🔊 Playing a test tone on: $TESTDEV"
  speaker-test -t sine -f 440 -c 2 -l 1 -D "$TESTDEV" || echo "⚠️  Test tone didn't play — check connections, continuing anyway."
fi

# --- Quality: Standard (plughw) vs Best (bit-perfect hw) --------------------
TESTED_DEVICE="$TESTDEV"
# mmap lets Squeezelite apply the volume to a copy of the audio, so the meters
# read the full-level signal whatever the volume (the piCorePlayer behaviour).
# Sound is identical either way. Use it only if this DAC accepts it.
mmap_ok() {
  local f
  for f in S32_LE S24_3LE S24_LE S16_LE; do
    if timeout 5 aplay -q -M -D "$1" -t raw -f "$f" -r 44100 -c 2 -d 1 /dev/zero >/dev/null 2>&1; then return 0; fi
  done
  return 1
}

if [ -n "${CADENCE_AUDIO_QUALITY:-}" ]; then
  Q="$CADENCE_AUDIO_QUALITY"
else
  echo ""
  echo "🎚️  Playback quality:"
  echo "  1. Standard          - safe conversion via ALSA (plughw). Always works."
  echo "  2. Best (bit-perfect) - feed the DAC directly (hw), native rate, no resampling."
  read -p "Enter your choice (1-2) [2]: " Q
fi
case "${Q:-2}" in
  1)
    AUDIO_DEVICE="$TESTED_DEVICE"
    if mmap_ok "$AUDIO_DEVICE"; then MMAP=1; else MMAP=0; fi
    AUDIO_OPTS="-a 80:4::$MMAP -p 45"
    echo "✅ Standard: safe conversion via $AUDIO_DEVICE."
    ;;
  *)
    AUDIO_DEVICE="${TESTED_DEVICE/plughw:/hw:}"
    if mmap_ok "$AUDIO_DEVICE"; then MMAP=1; else MMAP=0; fi
    SL_HELP="$(squeezelite -? 2>&1 || true)"
    if printf '%s' "$SL_HELP" | grep -qi 'resample'; then
      AUDIO_OPTS="-a 80:4::$MMAP -R -u hLE -p 45"
      echo "✅ Best: bit-perfect to $AUDIO_DEVICE (SoXR fallback only if a rate is unsupported)."
    else
      AUDIO_OPTS="-a 80:4::$MMAP -p 45"
      echo "⚠️  This squeezelite build has no SoXR resampler."
      echo "✅ Best: pure bit-perfect to $AUDIO_DEVICE (unsupported rates skipped)."
    fi
    ;;
esac
if [ "$MMAP" = 1 ]; then
  echo "✅ Meters will read full level, whatever the volume (mmap output)."
else
  echo "ℹ️  This DAC doesn't accept mmap output, so the meters will follow the volume."
fi

# --- Player name + stable MAC ------------------------------------------------
if [ -n "${CADENCE_PLAYER_NAME:-}" ]; then
  PLAYER_NAME="$CADENCE_PLAYER_NAME"
else
  read -p "Player name [Cadence]: " PLAYER_NAME
fi
PLAYER_NAME="${PLAYER_NAME:-Cadence}"
PLAYER_NAME="$(printf '%s' "$PLAYER_NAME" | tr -d '"\\$`')"    # spaces are fine ("Living Room"); quotes aren't

MAC_FILE="$USER_HOME/.cadence-mac"
if [ -f "$MAC_FILE" ]; then
  RAND_MAC="$(cat "$MAC_FILE")"
else
  RAND_MAC="$(printf '02:00:00:%02x:%02x:%02x' $((RANDOM%256)) $((RANDOM%256)) $((RANDOM%256)))"
  echo "$RAND_MAC" > "$MAC_FILE"
fi

# Keep the meter feed if cadence-meters.sh switched it on earlier
if [ -f /etc/cadence-player.conf ] && grep -qE '^SQUEEZELITE_OPTS=.*(^|[" ])-v([ "]|$)' /etc/cadence-player.conf; then
  AUDIO_OPTS="$AUDIO_OPTS -v"
fi

# --- Squeezelite service (its own config) -----------------------------------
# the name has its own line, so a name with spaces reaches Squeezelite as one word
printf 'SQUEEZELITE_NAME="%s"\nSQUEEZELITE_OPTS="-m %s -s %s -o %s %s"\n' "$PLAYER_NAME" "$RAND_MAC" "$HOST" "$AUDIO_DEVICE" "$AUDIO_OPTS" \
  | sudo tee /etc/cadence-player.conf >/dev/null

sudo tee /etc/systemd/system/cadence-player.service >/dev/null <<'EOF'
[Unit]
Description=Cadence player (Squeezelite -> local DAC)
After=sound.target network.target
[Service]
Type=simple
LimitRTPRIO=99
LimitMEMLOCK=infinity
EnvironmentFile=/etc/cadence-player.conf
ExecStartPre=/bin/sleep 5
ExecStart=/usr/bin/squeezelite -n "${SQUEEZELITE_NAME}" $SQUEEZELITE_OPTS
Restart=on-failure
RestartSec=5
[Install]
WantedBy=multi-user.target
EOF

# --- Register the player MAC so the app can control it ----------------------
if [ -f "$CONF" ]; then
  sudo sed -i '/^PLAYER_MAC=/d' "$CONF" || true
  echo "PLAYER_MAC=\"$RAND_MAC\"" | sudo tee -a "$CONF" >/dev/null
else
  echo "⚠️  $CONF not found — run cadence-kiosk.sh first. Writing a minimal one."
  echo "PLAYER_MAC=\"$RAND_MAC\"" | sudo tee "$CONF" >/dev/null
fi

sudo systemctl daemon-reload
sudo systemctl enable cadence-player
sudo systemctl restart cadence-player
# restart the app service so it picks up PLAYER_MAC (ignore if not installed yet)
sudo systemctl restart cadence-kiosk 2>/dev/null || true

echo ""
echo "✅ Audio add-on installed."
echo "  - Player  : '$PLAYER_NAME'  (MAC $RAND_MAC)"
echo "  - Output  : $AUDIO_DEVICE $AUDIO_OPTS"
echo "  - Server  : $HOST"
echo "  - Service : cadence-player  (systemctl status cadence-player)"
echo ""
echo "It should appear as a player in LMS now. Reload the Cadence screen and the"
echo "play buttons + bottom bar will drive it. Change output later by editing"
echo "/etc/cadence-player.conf then: sudo systemctl restart cadence-player"
echo ""
CADENCE_AUDIO_SH_END
cat > "$WORK/cadence-meters.sh" <<'CADENCE_METERS_SH_END'
#!/bin/bash
set -eo pipefail

# ============================================================================
# Cadence — meters add-on
# Turns on Squeezelite's visualiser feed (-v) so the Meters view in full-screen
# now playing shows the real audio. Output stays untouched and bit-perfect:
# the meters only read a copy of what's being played.
#   bash cadence-meters.sh
# Safe to re-run. Keeps a backup of the player config the first time.
# ============================================================================

CONF=/etc/cadence-player.conf
echo ""
echo "📈 Cadence meters add-on"
echo "------------------------"

if [ ! -f "$CONF" ]; then
  echo "❌ No local player set up ($CONF missing). Run cadence-audio.sh first."
  exit 1
fi

# Capture first, then test (piping into grep -q under pipefail gives false results)
HELP="$(squeezelite -? 2>&1 || true)"
if ! printf '%s' "$HELP" | grep -qi "visuali[sz]er support"; then
  echo "❌ This Squeezelite build doesn't include the visualiser feed, so the"
  echo "   meters can't read the audio. Nothing has been changed."
  echo "   Everything else in full-screen now playing still works."
  exit 1
fi
echo "✔ Squeezelite supports the visualiser feed"

if grep -qE '^SQUEEZELITE_OPTS=.*(^|[" ])-v([ "]|$)' "$CONF"; then
  echo "✔ Already switched on"
else
  [ -f "$CONF.pre-meters" ] || sudo cp "$CONF" "$CONF.pre-meters"
  sudo sed -i -E 's/^(SQUEEZELITE_OPTS=".*)"[[:space:]]*$/\1 -v"/' "$CONF"
  if grep -qE '^SQUEEZELITE_OPTS=.*[ "]-v"' "$CONF"; then
    echo "✔ Added -v to the player options (backup: $CONF.pre-meters)"
  else
    echo "❌ Couldn't update $CONF automatically. Add  -v  inside the quotes of"
    echo "   SQUEEZELITE_OPTS by hand, then: sudo systemctl restart cadence-player"
    exit 1
  fi
fi

MAC="$(grep -oE -- '-m [0-9a-fA-F:]{17}' "$CONF" | awk '{print tolower($2)}' | head -1 || true)"
echo "→ Restarting the player…"
sudo systemctl restart cadence-player
FEED="/dev/shm/squeezelite-$MAC"
for _ in $(seq 1 20); do [ -e "$FEED" ] && break; sleep 1; done

echo ""
if [ -n "$MAC" ] && [ -e "$FEED" ]; then
  echo "✅ Meters feed is live ($FEED)"
  echo "   Open full-screen now playing (tap the cover in the mini bar) → Meters."
else
  echo "⚠️  The player restarted but the meters feed hasn't appeared yet."
  echo "   Check:  journalctl -u cadence-player -n 20"
fi
CADENCE_METERS_SH_END
cat > "$WORK/cadence-ripper.sh" <<'CADENCE_RIPPER_SH_END'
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
CADENCE_RIPPER_SH_END
cat > "$WORK/cadence-bluetooth.sh" <<'CADENCE_BLUETOOTH_SH_END'
#!/bin/bash
set -eo pipefail

# ============================================================================
# Cadence — Bluetooth add-on (2026.11.05)
# Lets this Cadence player send its sound to a Bluetooth speaker, headphones or
# a radio (e.g. a Pure in Bluetooth mode), switched from Settings > Bluetooth.
# It stays the same player in LMS: same name, queue, Rooms and linking.
#   bash cadence-bluetooth.sh            install / update
#   bash cadence-bluetooth.sh --remove   back to the DAC and take it out
# Like the kiosk's bluetooth-helper: on the DAC the player opens it directly
# (bit-perfect, PipeWire out of the path); on Bluetooth it plays through
# PipeWire, which does the Bluetooth side (send-only, 1024 buffer against crackle).
# One Bluetooth device at a time: Cadence's own sound, or one room of its own in LMS
# (the room pauses while Cadence plays on Bluetooth, and carries on afterwards).
# ============================================================================

PCONF=/etc/cadence-player.conf
BCONF=/etc/cadence-bt.conf
HELPER=/usr/local/bin/cadence-bt
USER_HOME=$(eval echo "~$USER")
WP_DIR="$USER_HOME/.config/wireplumber"

echo ""
echo "🔵 Cadence Bluetooth add-on"
echo "---------------------------"

if [ "${1:-}" = "--remove" ]; then
  [ -x "$HELPER" ] && sudo "$HELPER" output dac >/dev/null 2>&1 || true
  sudo systemctl disable --now cadence-bt-reconnect.timer cadence-bt-guard cadence-bt-watch 2>/dev/null || true
  sudo rm -f /etc/systemd/system/cadence-bt-guard.service /etc/systemd/system/cadence-bt-watch.service
  for f in /etc/cadence-bt-rooms/*.conf; do [ -e "$f" ] || continue
    u="cadence-btroom@$(basename "$f" .conf).service"; sudo systemctl disable --now "$u" 2>/dev/null || true; done
  sudo rm -f /etc/systemd/system/cadence-btroom@.service /usr/local/bin/cadence-btroom-run; sudo rm -rf /etc/cadence-bt-rooms
  sudo rm -f /etc/systemd/system/cadence-bt-reconnect.service /etc/systemd/system/cadence-bt-reconnect.timer
  sudo rm -f "$HELPER" /etc/sudoers.d/cadence-bt
  rm -f "$WP_DIR/wireplumber.conf.d/90-cadence-no-bluez.conf" "$WP_DIR/bluetooth.lua.d/90-cadence-no-bluez.lua"
  rm -f "$USER_HOME/.config/pipewire/pipewire.conf.d/90-cadence-silence.conf"
  if [ -f /etc/bluetooth/main.conf ]; then
    sudo sed -i '/# Cadence: faster connecting$/d; /^FastConnectable = true$/d; /^ReconnectIntervals = 1,2,3,5,8,13$/d' /etc/bluetooth/main.conf
    sudo systemctl restart bluetooth 2>/dev/null || true
  fi
  sudo rm -f /etc/wireplumber/wireplumber.conf.d/80-cadence-bt-roles.conf /etc/wireplumber/wireplumber.conf.d/81-cadence-bt-quantum.conf
  sudo rm -f /etc/systemd/system/cadence-player.service.d/50-cadence-bt.conf
  sudo rm -f /dev/shm/squeezelite-* 2>/dev/null || true
  sudo systemctl daemon-reload
  sudo systemctl restart cadence-player 2>/dev/null || true
  sudo systemctl restart cadence-kiosk 2>/dev/null || true
  echo "✅ Removed. Sound is back on the DAC; Settings no longer shows Bluetooth."
  echo "   (The Bluetooth packages stay installed; paired devices are kept by the Pi.)"
  exit 0
fi

if [ ! -f "$PCONF" ]; then
  echo "❌ No local player set up ($PCONF missing). Run cadence-audio.sh first."
  exit 1
fi

sudo apt update
sudo apt install -y bluez pipewire wireplumber pipewire-alsa pipewire-bin libspa-0.2-bluetooth rfkill
echo "✔ Bluetooth and PipeWire installed"

sudo rfkill unblock bluetooth 2>/dev/null || true
sudo systemctl enable --now bluetooth

# the earlier BlueALSA test builds: switch them off (BlueALSA would fight PipeWire for the speaker)
UNITS="$(systemctl list-unit-files 2>/dev/null || true)"
for u in bluealsa bluealsad; do
  if printf '%s\n' "$UNITS" | grep -q "^$u\.service"; then
    sudo systemctl disable --now "$u" 2>/dev/null || true
    sudo rm -f "/etc/systemd/system/$u.service.d/50-cadence-bt.conf"
    echo "✔ BlueALSA (earlier test build) switched off"
  fi
done
sudo systemctl disable --now cadence-bt-guard cadence-bt-watch 2>/dev/null || true
sudo rm -f /etc/systemd/system/cadence-bt-guard.service /etc/systemd/system/cadence-bt-watch.service
MC=/etc/bluetooth/main.conf
if [ -f "$MC" ] && grep -q '^ReconnectAttempts=0$' "$MC"; then
  sudo sed -i '/^ReconnectAttempts=0$/d' "$MC"; sudo systemctl restart bluetooth
fi

# --- faster connecting ---
# FastConnectable: the Pi answers a device calling in (a speaker switched on) much sooner.
# ReconnectIntervals: after a dropout, BlueZ tries again after 1, 2, 3, 5... s instead of 1, 2, 4, 8, 16...
if [ -f "$MC" ]; then
  [ -f "$MC.pre-cadence" ] || sudo cp "$MC" "$MC.pre-cadence"
  sudo sed -i '/# Cadence: faster connecting$/d; /^FastConnectable = true$/d; /^ReconnectIntervals = 1,2,3,5,8,13$/d' "$MC"
  sudo sed -i '/^[[:space:]]*FastConnectable[[:space:]]*=/d; /^[[:space:]]*ReconnectIntervals[[:space:]]*=/d' "$MC"
  if grep -q '^\[General\]' "$MC"; then sudo sed -i '/^\[General\]/a FastConnectable = true' "$MC"
  else printf '\n[General]\nFastConnectable = true\n' | sudo tee -a "$MC" >/dev/null; fi
  if grep -q '^\[Policy\]' "$MC"; then sudo sed -i '/^\[Policy\]/a ReconnectIntervals = 1,2,3,5,8,13' "$MC"
  else printf '\n[Policy]\nReconnectIntervals = 1,2,3,5,8,13\n' | sudo tee -a "$MC" >/dev/null; fi
  sudo systemctl restart bluetooth
  echo "✔ Bluetooth set to connect faster"
fi
rm -f "$WP_DIR/wireplumber.conf.d/90-cadence-no-bluez.conf" "$WP_DIR/bluetooth.lua.d/90-cadence-no-bluez.lua"
# if the player was left on a BlueALSA speaker, put it back on the DAC first
if grep -q 'bluealsa:' "$PCONF" && [ -f "$BCONF" ] && grep -q '^DAC_OPTS=' "$BCONF"; then
  sudo sed -i '/^SQUEEZELITE_OPTS=/d' "$PCONF"
  grep '^DAC_OPTS=' "$BCONF" | sed 's/^DAC_OPTS=/SQUEEZELITE_OPTS=/' | sudo tee -a "$PCONF" >/dev/null
  echo "✔ Player back on the DAC"
fi

# --- PipeWire's Bluetooth side, as on the kiosk ---
sudo mkdir -p /etc/wireplumber/wireplumber.conf.d
# send-only: phones / Echo Dots can't connect backwards and stream into the Pi
sudo tee /etc/wireplumber/wireplumber.conf.d/80-cadence-bt-roles.conf >/dev/null <<'WPEOF'
monitor.bluez.properties = {
  bluez5.roles = [ a2dp_source ]
}
WPEOF
# a bigger Bluetooth buffer (1024/48000, ~21 ms): swallows radio jitter that's heard as crackle
sudo tee /etc/wireplumber/wireplumber.conf.d/81-cadence-bt-quantum.conf >/dev/null <<'WPEOF'
monitor.bluez.rules = [
  {
    matches = [
      { node.name = "~bluez_output.*" }
    ]
    actions = {
      update-props = {
        node.latency = "1024/48000"
        node.force-quantum = 1024
      }
    }
  }
]
WPEOF
# a silent fallback output: if the Bluetooth device vanishes mid-song, PipeWire sends the sound here
# (nowhere) for the few seconds until Cadence switches itself back to the DAC - never to the Pi's
# headphone socket or HDMI, and it leaves the DAC free for Cadence to open directly (bit-perfect)
mkdir -p "$USER_HOME/.config/pipewire/pipewire.conf.d"
cat > "$USER_HOME/.config/pipewire/pipewire.conf.d/90-cadence-silence.conf" <<'PWEOF'
# Cadence Bluetooth add-on: a silent output that's always there, and first in line when the
# chosen Bluetooth device goes away (remove this file to take it out).
context.objects = [
  { factory = adapter
    args = {
      factory.name     = support.null-audio-sink
      node.name        = "cadence-silence"
      node.description = "Silence (Cadence fallback)"
      media.class      = "Audio/Sink"
      audio.position   = [ FL FR ]
      priority.session = 3000
      priority.driver  = 3000
      monitor.channel-volumes = true
    }
  }
]
PWEOF
sudo loginctl enable-linger "$USER" 2>/dev/null || true      # PipeWire runs from boot, not just after login
systemctl --user restart wireplumber pipewire 2>/dev/null || true
echo "✔ PipeWire Bluetooth: send-only, crackle buffer, silent fallback"

# --- the player runs as you (so it can reach PipeWire); the start-up wait only at boot ---
KUID="$(id -u "$USER")"
sudo mkdir -p /etc/systemd/system/cadence-player.service.d
sudo tee /etc/systemd/system/cadence-player.service.d/50-cadence-bt.conf >/dev/null <<DROPEOF
# Cadence Bluetooth add-on
[Service]
User=$USER
SupplementaryGroups=audio
Environment=XDG_RUNTIME_DIR=/run/user/$KUID
TimeoutStopSec=5
ExecStartPre=
ExecStartPre=/bin/sh -c 'u=\$(cut -d. -f1 /proc/uptime); [ "\$u" -lt 120 ] && sleep 5; exit 0'
DROPEOF
sudo rm -f /dev/shm/squeezelite-* 2>/dev/null || true     # the meters feed is re-made by the player as you
echo "✔ Player set to run as $USER"

# --- the helper Settings uses (root, and only this one program) ---
sudo tee "$HELPER" >/dev/null <<'PYHELPER'
#!/usr/bin/env python3
# Cadence Bluetooth helper (installed by cadence-bluetooth.sh as /usr/local/bin/cadence-bt).
# Runs as root via sudo; Cadence's Settings asks it to look, pair and switch the player's output.
# PipeWire edition, one Bluetooth device at a time: on the DAC the player opens it directly
# (bit-perfect); on Bluetooth it plays to PipeWire's default sink ("-o default"), and switching
# between Bluetooth devices only moves that default - the player keeps running. One device can
# instead be a room of its own in LMS; it pauses while Cadence itself plays on Bluetooth.
#   cadence-bt status | scan | pair MAC | connect MAC | disconnect MAC | forget MAC
#   cadence-bt power-on | power-off | output dac|MAC | reconnect | room-on MAC | room-off MAC | link MAC
import json, os, re, subprocess, sys, threading, time

PLAYER_CONF = os.environ.get("CADENCE_PLAYER_CONF", "/etc/cadence-player.conf")
BT_CONF = os.environ.get("CADENCE_BT_CONF", "/etc/cadence-bt.conf")
BTCTL = os.environ.get("BLUETOOTHCTL", "bluetoothctl")
MAC_RE = re.compile(r"^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$")
BT_OUT_RE = re.compile(r"bluealsa:[^\s\"]*DEV=([0-9A-Fa-f:]{17})")    # the earlier BlueALSA test builds
TEST = bool(os.environ.get("CADENCE_BT_TEST"))
ROOMS_DIR = os.environ.get("CADENCE_BT_ROOMS_DIR", "/etc/cadence-bt-rooms")


def ctl(*args, timeout=15):
    try:
        r = subprocess.run([BTCTL] + list(args), capture_output=True, text=True, timeout=timeout)
        return r.returncode, re.sub(r"\x1b\[[0-9;]*[A-Za-z]|\x01|\x02", "", r.stdout + r.stderr)
    except subprocess.TimeoutExpired:
        return 1, "timed out"
    except FileNotFoundError:
        return 1, "bluetoothctl isn't installed"


def connect(mac, timeout=20, wait_busy=True):
    """Connect, but don't fail just because another attempt is already under way (the device calling in
    by itself, BlueZ's own reconnect or the 30 s timer): 'InProgress / br-connection-busy'. Wait for that
    attempt to finish, then try once more if it didn't get there."""
    code, out = ctl("connect", mac, timeout=timeout)
    for attempt in range(2):
        if "Connection successful" in out or not re.search(r"InProgress|busy|Already", out, re.I) or not wait_busy:
            return code, out
        for _ in range(15):                          # the other attempt usually finishes within seconds
            time.sleep(1)
            if info(mac)["connected"]:
                return 0, "Connection successful"
        if attempt == 0:
            code, out = ctl("connect", mac, timeout=timeout)
    return code, out


def conf_get(path, key):
    try:
        for line in open(path, encoding="utf-8"):
            m = re.match(r'^\s*%s="(.*)"\s*$' % re.escape(key), line)
            if m:
                return m.group(1)
    except OSError:
        pass
    return ""


def conf_set(path, key, value):
    lines = []
    try:
        lines = open(path, encoding="utf-8").read().splitlines()
    except OSError:
        pass
    new = '%s="%s"' % (key, value)
    for i, line in enumerate(lines):
        if re.match(r"^\s*%s=" % re.escape(key), line):
            lines[i] = new
            break
    else:
        lines.append(new)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    os.replace(tmp, path)


def current_output():
    opts = conf_get(PLAYER_CONF, "SQUEEZELITE_OPTS")
    m = BT_OUT_RE.search(opts)
    if m:
        return m.group(1).upper()
    if re.search(r"-o\s+default(\s|$)", opts) and conf_get(BT_CONF, "BT_DEVICE"):
        return conf_get(BT_CONF, "BT_DEVICE").upper()
    return "dac"


def on_dac_now(opts):
    """True when the player is opening a wired device itself (not PipeWire, not BlueALSA)."""
    return not BT_OUT_RE.search(opts) and not re.search(r"-o\s+default(\s|$)", opts)


# ---- PipeWire (the desktop user's session) ----
def pw(args, timeout=8):
    """Run a PipeWire tool inside the kiosk user's session."""
    user = conf_get(BT_CONF, "KIOSK_USER")
    cmd = list(args)
    if not TEST and user:
        uid = conf_get(BT_CONF, "KIOSK_UID") or "1000"
        try:
            import pwd
            gid = str(pwd.getpwnam(user).pw_gid)
            # setpriv: become the user without a login session, so the system log isn't filled with
            # "session opened / closed" lines every 10 seconds
            cmd = ["setpriv", "--reuid=" + uid, "--regid=" + gid, "--init-groups",
                   "env", "XDG_RUNTIME_DIR=/run/user/" + uid] + cmd
        except Exception:
            cmd = ["runuser", "-u", user, "--", "env", "XDG_RUNTIME_DIR=/run/user/" + uid] + cmd
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout
    except Exception as e:
        return 1, str(e)


def find_sink(mac):
    """PipeWire's node id for this Bluetooth device's speaker side, or None."""
    nid, _ = find_sink_node(mac)
    return nid


def find_sink_node(mac):
    """(id, exact node name) of this device's speaker side in PipeWire, or (None, None)."""
    code, out = pw(["pw-dump"], 10)
    try:
        objs = json.loads(out)
    except ValueError:
        return None, None
    key = "bluez_output." + mac.upper().replace(":", "_")
    for o in objs:
        props = ((o.get("info") or {}).get("props") or {})
        if o.get("type", "").endswith(":Node") and str(props.get("node.name", "")).upper().startswith(key.upper()):
            return o.get("id"), props.get("node.name")
    return None, None


def vol_once(mac, nid):
    done = conf_get(BT_CONF, "VOL_DONE").split()
    if mac.upper() not in done:                  # new sinks start quiet: 100% once, then leave it to you
        pw(["wpctl", "set-volume", str(nid), "1.0"])
        conf_set(BT_CONF, "VOL_DONE", " ".join(done + [mac.upper()]))


def wait_sink(mac, wait=10):
    end = time.time() + wait
    while True:
        nid = find_sink(mac)
        if nid is not None or time.time() >= end:
            return nid
        time.sleep(0.5)


def route_to(mac, wait=10):
    """Make this device PipeWire's default output (waits for it to appear after connecting)."""
    nid = wait_sink(mac, wait)
    if nid is None:
        return False
    pw(["wpctl", "set-default", str(nid)])
    vol_once(mac, nid)
    return True


# ---- Bluetooth rooms: a device with a player of its own in LMS ----
def rooms():
    return [m.upper() for m in conf_get(BT_CONF, "ROOMS").split() if MAC_RE.match(m)]


def room_unit(mac):
    return "cadence-btroom@%s.service" % mac.upper().replace(":", "")


def room_player_id(mac):
    return "02:b7:" + ":".join(mac.lower().split(":")[2:])


def pause_file(mac):
    return os.path.join(ROOMS_DIR, mac.upper().replace(":", "") + ".paused")


def pause_rooms():
    """Cadence is going to play on a Bluetooth device: the room waits (its device let go, its player off)."""
    for r in rooms():
        os.makedirs(ROOMS_DIR, exist_ok=True)
        open(pause_file(r), "w").close()             # the room's runner keeps its player off
        ctl("disconnect", r)


def resume_rooms():
    for r in rooms():
        try:
            os.remove(pause_file(r))
        except OSError:
            pass
        if not info(r)["connected"]:
            connect(r, timeout=20)


def svc(action, unit):
    if action == "enable" and not TEST:
        return subprocess.run(["systemctl", "enable", unit], capture_output=True, timeout=30).returncode
    if TEST:
        with open(os.environ.get("CADENCE_BT_SVC_LOG", "/tmp/btsvc.log"), "a") as f:
            f.write("%s %s\n" % (action, unit))
        return 0
    return subprocess.run(["systemctl", action, unit], capture_output=True, timeout=30).returncode


def room_tick(mac):
    """A room's own player (cadence-btroom-run) starts and stops itself with the device;
    here we only greet a newly arrived device at a sensible volume."""
    if info(mac)["connected"]:
        nid = wait_sink(mac, 6)
        if nid is not None:
            vol_once(mac, nid)
            return True
    return False


def room_on(mac):
    if current_output() != "dac":
        print("Cadence is playing on Bluetooth: switch Cadence's sound to the DAC first")
        return 1
    for r in rooms():
        if r != mac:
            room_off(r)                              # one Bluetooth device at a time: this one takes over
    d = info(mac)
    name = re.sub(r'["\\$`\n]', "", d["name"] or "Bluetooth room")[:40]
    server = ""
    m = re.search(r"-s\s+(\S+)", conf_get(BT_CONF, "DAC_OPTS") or conf_get(PLAYER_CONF, "SQUEEZELITE_OPTS"))
    if m:
        server = m.group(1)
    os.makedirs(ROOMS_DIR, exist_ok=True)
    with open(os.path.join(ROOMS_DIR, mac.replace(":", "") + ".conf"), "w", encoding="utf-8") as f:
        f.write('ROOM_NAME="%s"\nROOM_ID="%s"\nSERVER="%s"\nROOM_DEV="%s"\n' % (name, room_player_id(mac), server or "127.0.0.1", mac))
    conf_set(BT_CONF, "ROOMS", " ".join(sorted(set(rooms() + [mac]))))
    ctl("trust", mac)
    if not d["connected"]:
        connect(mac, timeout=20)
    svc("enable", room_unit(mac))
    svc("restart", room_unit(mac))
    ok = room_tick(mac)
    print("Room ready" if ok else "Room set up: it starts when the device is switched on")
    return 0


def room_off(mac):
    svc("stop", room_unit(mac))
    try:
        os.remove(pause_file(mac))
    except OSError:
        pass
    svc("disable", room_unit(mac))
    try:
        os.remove(os.path.join(ROOMS_DIR, mac.replace(":", "") + ".conf"))
    except OSError:
        pass
    conf_set(BT_CONF, "ROOMS", " ".join(m for m in rooms() if m != mac))
    if current_output() != mac:
        ctl("disconnect", mac)
    print("Room stopped")
    return 0


def friendly(name):
    """Linux's names for the Pi's own outputs mean little to anyone: say what they are."""
    n = name.lower()
    if "bcm2835 headphones" in n or n in ("headphones", "bcm2835"):
        return "Pi headphone socket"
    if "hdmi" in n:
        return "HDMI"
    return name


def dac_name():
    return friendly(_dac_name())


def _dac_name():
    opts = conf_get(BT_CONF, "DAC_OPTS") or conf_get(PLAYER_CONF, "SQUEEZELITE_OPTS")
    m = re.search(r"-o\s+(\S+)", opts)
    dev = m.group(1) if m else ""
    card = re.search(r"CARD=([^,\s]+)", dev)
    if card:
        try:
            for line in open("/proc/asound/cards", encoding="utf-8"):
                mm = re.match(r"\s*\d+\s+\[(\S+)\s*\]:\s*.*? - (.+)$", line)
                if mm and mm.group(1) == card.group(1):
                    return mm.group(2).strip()
        except OSError:
            pass
        return card.group(1)
    return "This player's DAC" if not dev else dev


def info(mac):
    _, out = ctl("info", mac)
    d = {"mac": mac.upper()}
    for key, field in (("Name", "name"), ("Alias", "alias"), ("Icon", "icon")):
        m = re.search(r"^\s*%s:\s*(.+)$" % key, out, re.M)
        if m:
            d[field] = m.group(1).strip()
    for key, field in (("Paired", "paired"), ("Connected", "connected"), ("Trusted", "trusted")):
        m = re.search(r"^\s*%s:\s*(yes|no)" % key, out, re.M)
        d[field] = bool(m and m.group(1) == "yes")
    d["name"] = d.pop("alias", None) or d.get("name") or ""
    uuids = re.findall(r"UUID:\s*([^\(\n]+)", out)
    d["audio"] = (not uuids) or any(re.search(r"audio sink|advanced audio|a2dp|headset|handsfree", u, re.I) for u in uuids)
    return d


def status():
    _, show = ctl("show")
    if "No default controller" in show or not re.search(r"^Controller ", show, re.M):
        return {"error": "No Bluetooth adapter found on this player.", "output": current_output(), "dac_name": dac_name()}
    powered = bool(re.search(r"^\s*Powered:\s*yes", show, re.M))
    discovering = bool(re.search(r"^\s*Discovering:\s*yes", show, re.M))
    _, devs = ctl("devices")
    macs = []
    for line in devs.splitlines():
        m = re.match(r"^\s*Device\s+([0-9A-Fa-f:]{17})\b", line)
        if m and m.group(1).upper() not in macs:
            macs.append(m.group(1).upper())
    devices = [info(m) for m in macs[:40]]
    # unnamed devices (just an address) are noise in a search; keep paired ones whatever their name
    devices = [d for d in devices if d["paired"] or (d["name"] and not MAC_RE.match(d["name"].replace("-", ":")))]
    devices.sort(key=lambda d: (not d["paired"], d["name"].lower()))   # a steady order: buttons don't jump about
    rs = rooms()
    out_now = current_output()
    for d in devices:
        if d["mac"] in rs:
            d["room"] = True
            d["room_name"] = conf_get(os.path.join(ROOMS_DIR, d["mac"].replace(":", "") + ".conf"), "ROOM_NAME") or d["name"]
            d["paused"] = out_now != "dac" or os.path.exists(pause_file(d["mac"]))
    return {"powered": powered, "discovering": discovering, "output": out_now,
            "dac_name": dac_name(), "devices": devices, "multi": False}


def interactive(steps, total=45):
    """Drive one bluetoothctl session (needed for an agent while pairing). steps: [(cmd, wait_for_regex, seconds)]"""
    p = subprocess.Popen([BTCTL], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1)
    buf = []
    threading.Thread(target=lambda: [buf.append(l) for l in p.stdout], daemon=True).start()
    ok = True
    t_end = time.time() + total
    try:
        for cmd, want, secs in steps:
            mark = len(buf)
            p.stdin.write(cmd + "\n"); p.stdin.flush()
            if not want:
                time.sleep(secs)
                continue
            t0 = time.time()
            hit = None
            while time.time() - t0 < secs and time.time() < t_end:
                text = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", "".join(buf[mark:]))
                hit = re.search(want, text)
                if hit:
                    break
                time.sleep(0.3)
            if not hit or re.search(r"fail|error|not available", hit.group(0), re.I):
                ok = False
                break
    finally:
        try:
            p.stdin.write("quit\n"); p.stdin.flush()
        except Exception:
            pass
        try:
            p.wait(5)
        except Exception:
            p.kill()
    return ok, re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", "".join(buf))


def last_reason(text):
    for line in reversed(text.splitlines()):
        if re.search(r"fail|error|not available|refused", line, re.I):
            return re.sub(r"^\[[^\]]*\]#?\s*", "", line).strip()[:160]
    return ""


def connected_macs():
    _, out = ctl("devices", "Connected")
    macs = [m.upper() for m in re.findall(r"Device\s+([0-9A-Fa-f:]{17})", out)]
    if not macs and "Connected" not in out:          # older bluetoothctl: no filter, ask each one
        _, out = ctl("devices")
        macs = [m.upper() for m in re.findall(r"Device\s+([0-9A-Fa-f:]{17})", out) if info(m)["connected"]]
    return macs


def only_one(keep=None, pause_rooms=False):
    """One Bluetooth device in use at a time: this adapter has one audio socket (SBC) to share.
    A room stays connected unless Cadence's own sound is moving to another Bluetooth device."""
    stay = ({(keep or "").upper()} if pause_rooms else set(rooms()) | {(keep or "").upper()})
    for m in connected_macs():
        if m not in stay:
            ctl("disconnect", m)


def restart_player():
    if os.environ.get("CADENCE_BT_TEST"):
        return
    subprocess.run(["systemctl", "restart", "cadence-player"], timeout=30)


def set_output(target):
    opts = conf_get(PLAYER_CONF, "SQUEEZELITE_OPTS")
    if not opts:
        print("No local player set up (/etc/cadence-player.conf)")
        return 1
    if on_dac_now(opts):
        conf_set(BT_CONF, "DAC_OPTS", opts)          # remember the DAC settings as they are now (cadence-audio.sh may have changed them)
    dac_opts = conf_get(BT_CONF, "DAC_OPTS") or opts
    if target == "dac":
        conf_set(PLAYER_CONF, "SQUEEZELITE_OPTS", re.sub(r"\s+", " ", dac_opts).strip())
        restart_player()
        # only now let go of the Bluetooth device: disconnecting it while the player still played to it
        # left the player stuck on a dead stream, and the switch took a minute or more
        only_one(None)
        resume_rooms()                               # Cadence is back on the DAC: the room carries on
        print("Sound now goes to the DAC")
        return 0
    if not MAC_RE.match(target):
        print("Not a device address")
        return 1
    mac = target.upper()
    if mac in rooms():
        room_off(mac)                                # it can't be its own room and play Cadence too
    pause_rooms()                                    # one device at a time: the room waits
    only_one(mac, pause_rooms=True)
    if not info(mac)["connected"]:
        connect(mac, timeout=20)
    routed = route_to(mac)
    conf_set(BT_CONF, "BT_DEVICE", mac)
    # "seen": once it has played here, switching it off sends Cadence's sound back to the DAC
    conf_set(BT_CONF, "BT_SEEN", mac if info(mac)["connected"] else "")
    if re.search(r"-o\s+default(\s|$)", opts) and not BT_OUT_RE.search(opts):
        # already playing through PipeWire: moving the default is enough, no restart
        print("Sound moved to " + (info(mac)["name"] or mac) + ("" if routed else " (when it connects)"))
        return 0
    keep = " ".join(m.group(0) for m in re.finditer(r"-(?:m|s)\s+\S+", dac_opts))   # same player (MAC) and server
    extra = conf_get(BT_CONF, "BT_OPTS") or "-a 200:4 -p 45"
    if re.search(r"(^|\s)-v(\s|$)", dac_opts):
        extra += " -v"                               # keep the meters feed
    new = "%s -o default %s" % (keep, extra)
    conf_set(PLAYER_CONF, "SQUEEZELITE_OPTS", re.sub(r"\s+", " ", new).strip())
    restart_player()
    print("Sound now goes to " + (info(mac)["name"] or mac))
    return 0


# ---- LMS: carry on playing after Cadence's player is switched back to the DAC ----
def lms(pid, cmd, timeout=4):
    import urllib.request
    m = re.search(r"-s\s+([^\s:]+)", conf_get(BT_CONF, "DAC_OPTS") or conf_get(PLAYER_CONF, "SQUEEZELITE_OPTS"))
    url = os.environ.get("CADENCE_LMS", "http://%s:9000/jsonrpc.js" % (m.group(1) if m else "127.0.0.1"))
    body = json.dumps({"id": 1, "method": "slim.request", "params": [pid, cmd]}).encode()
    req = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read()).get("result") or {}


def player_id():
    m = re.search(r"-m\s+(\S+)", conf_get(BT_CONF, "DAC_OPTS") or conf_get(PLAYER_CONF, "SQUEEZELITE_OPTS"))
    return m.group(1).lower() if m else ""


def back_to_dac(name):
    """Cadence's Bluetooth device has gone: play on the DAC again (bit-perfect), from the same place."""
    pid, was = player_id(), None
    try:
        st = lms(pid, ["status", "-", 1]) if pid else {}
        if st.get("mode") == "play":
            was = float(st.get("time") or 0)
    except Exception:
        pass
    print("%s went off: Cadence's sound is back on the DAC" % name, flush=True)
    conf_set(BT_CONF, "BT_SEEN", "")
    set_output("dac")
    if was is None or not pid:
        return
    for _ in range(20):                              # wait for the player to rejoin LMS
        time.sleep(1)
        try:
            if int(lms(pid, ["connected", "?"]).get("_connected", 0)):
                break
        except Exception:
            pass
    for _ in range(8):                               # LMS usually carries on by itself; only step in if not
        time.sleep(0.5)
        try:
            st = lms(pid, ["status", "-", 1])
            if st.get("mode") == "play" and float(st.get("time") or 0) >= was - 1:
                return
        except Exception:
            pass
    try:
        lms(pid, ["time", str(round(was, 1))] if was > 3 else ["play"])
    except Exception:
        pass


def main(argv):
    op = argv[1] if len(argv) > 1 else "status"
    mac = argv[2].upper() if len(argv) > 2 else ""
    if op in ("pair", "connect", "disconnect", "forget", "room-on", "room-off", "link") and not MAC_RE.match(mac):
        print("Not a device address")
        return 1
    if op == "status":
        print(json.dumps(status()))
        return 0
    if op == "power-on":
        subprocess.run(["rfkill", "unblock", "bluetooth"], capture_output=True)
        code, out = ctl("power", "on")
        print("Bluetooth on" if code == 0 else last_reason(out) or "Couldn't turn Bluetooth on")
        return code
    if op == "power-off":
        if current_output() != "dac":
            set_output("dac")
        code, out = ctl("power", "off")
        print("Bluetooth off")
        return code
    if op == "scan":
        ctl("power", "on")
        ctl("--timeout", "15", "scan", "on", timeout=25)
        print("Search finished")
        return 0
    if op == "pair":
        ok, out = interactive([
            ("agent NoInputNoOutput", None, 0.5), ("default-agent", None, 0.5),
            ("pair " + mac, r"Pairing successful|Failed to pair[^\n]*|AlreadyExists", 30),
            ("trust " + mac, r"trust succeeded|Changing [0-9A-F:]+ trust", 5),
            ("connect " + mac, r"Connection successful|Failed to connect[^\n]*", 20)])
        if ok or re.search(r"Pairing successful|AlreadyExists", out):
            if current_output() != mac:
                ctl("disconnect", mac)                   # only the device the sound goes to stays connected
            print("Paired")
            return 0
        print(last_reason(out) or "Pairing didn't finish. Is it in pairing mode?")
        return 1
    if op == "connect":                              # connecting a device = sending the sound to it
        if mac in rooms():
            room_off(mac)                            # it can't be its own room and play Cadence too
        ctl("trust", mac)
        return set_output(mac)
    if op == "disconnect":                           # and letting go of it = back to wired
        if current_output() == mac:
            return set_output("dac")
        if mac in rooms():
            return room_off(mac)
        ctl("disconnect", mac)
        print("Disconnected")
        return 0
    if op == "link":                                 # Settings > Reconnect: call this device now
        ctl("power", "on")
        ctl("trust", mac)
        code, out = connect(mac, timeout=20)
        ok = "Connection successful" in out or info(mac)["connected"]
        if ok and current_output() == mac:
            route_to(mac, wait=5)
        print("Connected" if ok else last_reason(out) or "Couldn't connect. Is it switched on, on its Bluetooth input?")
        return 0 if ok else 1
    if op == "room-on":
        return room_on(mac)
    if op == "room-off":
        return room_off(mac)
    if op == "forget":
        if mac in rooms():
            room_off(mac)
        if current_output() == mac:
            set_output("dac")
        code, out = ctl("remove", mac)
        print("Forgotten" if code == 0 else last_reason(out) or "Couldn't remove it")
        return code
    if op == "output":
        return set_output(argv[2] if len(argv) > 2 else "dac")
    if op == "reconnect":                            # the timer (every 5 s): keep the device in use connected
        out = current_output()
        if out != "dac":
            d = info(out)
            if d["connected"]:
                if conf_get(BT_CONF, "BT_SEEN") != out:
                    conf_set(BT_CONF, "BT_SEEN", out)
                return 0
            if conf_get(BT_CONF, "BT_SEEN") == out:  # it was playing here and has been switched off
                back_to_dac(d["name"] or out)
                return 0
            # not connected yet since it was picked: keep calling it (below)
        want = [out] if out != "dac" else [r for r in rooms() if not os.path.exists(pause_file(r))]
        for m in want:                               # (a room waits while Cadence plays on a Bluetooth device)
            if info(m)["connected"]:
                continue
            name = info(m)["name"] or m
            mark = "/run/cadence-bt-calling-" + m.replace(":", "")
            if TEST:
                mark = os.path.join(ROOMS_DIR, "calling-" + m.replace(":", ""))
            try:
                started, last = (open(mark).read().split("\n", 1) + [""])[:2]
            except OSError:
                started, last = "", ""
            if not started:                          # say so once, not every 5 seconds
                print("%s isn't connected: calling it every 5 s" % name, flush=True)
                started = str(time.time())
            ctl("power", "on")
            if m == out:
                only_one(out)
            # a quick call: if it's switched off this fails within seconds, and if something else (the
            # device itself, or BlueZ) is already connecting it, leave that to finish rather than wait here
            code, res = connect(m, timeout=8, wait_busy=False)
            if info(m)["connected"]:
                try:
                    os.remove(mark)
                except OSError:
                    pass
                print("%s is back (after %.0f s)" % (name, time.time() - float(started)), flush=True)
                if m == out:
                    route_to(m, wait=5)              # make it PipeWire's output again
                else:
                    room_tick(m)
                continue
            why = last_reason(res) or "no answer"
            why = re.sub(r"^Failed to connect:\s*", "", why)
            if why != last:
                print("  %s: %s" % (name, why), flush=True)   # only when the reason changes
            try:
                os.makedirs(os.path.dirname(mark), exist_ok=True)
                open(mark, "w").write(started + "\n" + why)
            except OSError:
                pass
        return 0
    print("Unknown command")
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
PYHELPER
sudo chmod 0755 "$HELPER"; sudo chown root:root "$HELPER"
echo "✔ Helper installed ($HELPER)"

sudo touch "$BCONF"
sudo sed -i '/^KIOSK_USER=/d; /^KIOSK_UID=/d' "$BCONF"
printf 'KIOSK_USER="%s"\nKIOSK_UID="%s"\n' "$USER" "$KUID" | sudo tee -a "$BCONF" >/dev/null

# remember the DAC settings (the way back from Bluetooth), unless already on Bluetooth
if ! grep -qE 'bluealsa:|-o default( |")' "$PCONF"; then
  OPTS="$(sed -n 's/^SQUEEZELITE_OPTS="\(.*\)"\s*$/\1/p' "$PCONF")"
  if [ -n "$OPTS" ]; then
    sudo touch "$BCONF"
    sudo sed -i '/^DAC_OPTS=/d' "$BCONF"
    echo "DAC_OPTS=\"$OPTS\"" | sudo tee -a "$BCONF" >/dev/null
    echo "✔ DAC settings kept for the way back ($BCONF)"
  fi
fi

SUDOERS_TMP="$(mktemp)"
echo "# Cadence Settings -> Bluetooth (installed by cadence-bluetooth.sh)
$USER ALL=(root) NOPASSWD: $HELPER" > "$SUDOERS_TMP"
if sudo visudo -cf "$SUDOERS_TMP" >/dev/null; then
  sudo install -m 0440 -o root -g root "$SUDOERS_TMP" /etc/sudoers.d/cadence-bt
  echo "✔ Settings may use the helper"
else
  echo "⚠️  Permission rule failed its check; Settings › Bluetooth won't be able to act."
fi
rm -f "$SUDOERS_TMP"

# --- keep the chosen speaker connected (every 5 s while it's the output) ---
sudo tee /etc/systemd/system/cadence-bt-reconnect.service >/dev/null <<EOF
[Unit]
Description=Cadence Bluetooth: reconnect the chosen speaker
After=bluetooth.service
[Service]
Type=oneshot
ExecStart=$HELPER reconnect
EOF
sudo tee /etc/systemd/system/cadence-bt-reconnect.timer >/dev/null <<'EOF'
[Unit]
Description=Cadence Bluetooth: reconnect the chosen speaker every 5 s
[Timer]
OnBootSec=40
OnUnitActiveSec=5
AccuracySec=1
[Install]
WantedBy=timers.target
EOF
# --- Bluetooth rooms: a small player of its own per device, run only while that device is connected ---
sudo mkdir -p /etc/cadence-bt-rooms
sudo tee /usr/local/bin/cadence-btroom-run >/dev/null <<'RUNEOF'
#!/bin/bash
# Cadence Bluetooth room: one device's own player in LMS (installed by cadence-bluetooth.sh).
# Runs as the desktop user (it needs PipeWire). The player only exists while its device does:
# when the speaker goes, the player goes with it - it never plays through another output.
# While Cadence itself plays on Bluetooth the room is paused (one device at a time).
# Settings come from /etc/cadence-bt-rooms/<device>.conf: ROOM_NAME ROOM_ID SERVER ROOM_DEV
KEY="${ROOM_DEV//:/_}"
PAUSE="/etc/cadence-bt-rooms/$(echo "$ROOM_DEV" | tr -d ':' | tr 'a-f' 'A-F').paused"
PID=""; CUR=""
stop_player() {   # a player stuck on a vanished speaker may ignore a polite stop: give it 3 s, then make it
  [ -n "$PID" ] || return 0
  kill "$PID" 2>/dev/null
  for _ in 1 2 3 4 5 6; do kill -0 "$PID" 2>/dev/null || break; sleep 0.5; done
  kill -9 "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; PID=""; CUR=""
}
trap 'stop_player; exit 0' TERM INT

node_now() {   # PipeWire's exact name for this device's speaker side, or nothing (or nothing while paused)
  [ -e "$PAUSE" ] && return 0
  pw-dump 2>/dev/null | grep -oE "\"node\.name\": *\"bluez_output\.${KEY}[^\"]*\"" | head -1 | sed -E 's/.*: *"(.*)"/\1/'
}

while true; do
  N="$(node_now)"
  if [ -n "$PID" ] && { [ -z "$N" ] || [ "$N" != "$CUR" ] || ! kill -0 "$PID" 2>/dev/null; }; then
    if [ -e "$PAUSE" ]; then echo "$ROOM_NAME paused: Cadence is playing on Bluetooth"
    elif [ -z "$N" ]; then echo "$ROOM_NAME has gone: player stopped until it's back"; fi
    stop_player
  fi
  if [ -n "$N" ] && [ -z "$PID" ]; then
    echo "$ROOM_NAME is here ($N): player starting"
    # pinned to this one device; if it disappears mid-song, stay silent rather than move elsewhere
    PIPEWIRE_ALSA="{ node.dont-reconnect = true node.dont-fallback = true }" \
      /usr/bin/squeezelite -n "$ROOM_NAME" -m "$ROOM_ID" -s "$SERVER" -o "pipewire:NODE=$N" -a 200:4 -C 5 &
    PID=$!; CUR="$N"
  fi
  sleep 2
done
RUNEOF
sudo chmod 0755 /usr/local/bin/cadence-btroom-run
sudo tee /etc/systemd/system/cadence-btroom@.service >/dev/null <<ROOMEOF
[Unit]
Description=Cadence Bluetooth room %i
After=network-online.target bluetooth.service
StartLimitIntervalSec=0
[Service]
Type=simple
User=$USER
Environment=XDG_RUNTIME_DIR=/run/user/$KUID
EnvironmentFile=/etc/cadence-bt-rooms/%i.conf
ExecStart=/usr/local/bin/cadence-btroom-run
TimeoutStopSec=5
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
ROOMEOF
# one room at a time: if earlier test builds left several, keep the first
sudo systemctl daemon-reload
sudo rm -f /etc/cadence-bt-rooms/*.paused
KEEP=""
for f in /etc/cadence-bt-rooms/*.conf; do [ -e "$f" ] || continue
  u="cadence-btroom@$(basename "$f" .conf).service"
  if [ -z "$KEEP" ]; then KEEP="$(sed -n 's/^ROOM_DEV="\(.*\)"/\1/p' "$f")"
    sudo systemctl enable "$u" >/dev/null 2>&1 || true; sudo systemctl restart "$u" || true
  else sudo systemctl disable --now "$u" 2>/dev/null || true; sudo rm -f "$f"; fi
done
[ -f "$BCONF" ] && { sudo sed -i '/^ROOMS=/d' "$BCONF"; [ -n "$KEEP" ] && echo "ROOMS=\"$KEEP\"" | sudo tee -a "$BCONF" >/dev/null; }
echo "✔ Bluetooth rooms ready (Settings › Bluetooth › Make a room)"

sudo systemctl daemon-reload
sudo systemctl enable --now cadence-bt-reconnect.timer
echo "✔ Auto-reconnect on"

sudo systemctl daemon-reload
sudo systemctl restart cadence-player 2>/dev/null || true
sudo systemctl restart cadence-kiosk 2>/dev/null || true

echo ""
BT_ST="$(sudo "$HELPER" status 2>/dev/null || true)"
if [ -z "$BT_ST" ] || printf '%s' "$BT_ST" | grep -q '"error"'; then
  echo "⚠️  Installed, but no Bluetooth adapter answered yet. Restart the Pi, then"
  echo "   open Settings › Bluetooth."
else
  echo "✅ Bluetooth add-on installed."
fi
echo "   Open Cadence › Settings › Bluetooth (refresh the screen first):"
echo "   Search → Pair your speaker/radio (put it in pairing mode) → tap it under"
echo "   'Sound goes to'. Tap the DAC there to come back."
echo "   Restart the Pi once now, so PipeWire starts with the new Bluetooth settings."
echo "   Remove:  bash cadence-bluetooth.sh --remove"
CADENCE_BLUETOOTH_SH_END
}

# ---------------------------------------------------------------- what's here already
conf_get() { [ -f "$1" ] && sed -n "s/^$2=//p" "$1" | head -1 | sed 's/^"//; s/"$//' || true; }
INSTALLED=0; [ -f "$KCONF" ] && [ -f "$USER_HOME/cadence/artist_grid_server.py" ] && INSTALLED=1
HAS_AUDIO=0; [ -f "$PCONF" ] && HAS_AUDIO=1
HAS_RIPPER=0; [ -f "$RCONF" ] && HAS_RIPPER=1
HAS_BT=0; [ -x /usr/local/bin/cadence-bt ] && HAS_BT=1
OLD_URL="$(conf_get "$KCONF" LMS_URL)"; OLD_HP="${OLD_URL#http://}"; OLD_HP="${OLD_HP%%/*}"
OLD_HOST="${OLD_HP%%:*}"; OLD_PORT="${OLD_HP##*:}"; [ "$OLD_PORT" = "$OLD_HP" ] && OLD_PORT=9000
OLD_OPTS="$(conf_get "$PCONF" SQUEEZELITE_OPTS)"
OLD_NAME="$(conf_get "$PCONF" SQUEEZELITE_NAME)"                                   # its own line (from 2026.10.09)
[ -z "$OLD_NAME" ] && OLD_NAME="$(printf '%s' "$OLD_OPTS" | sed -n 's/.*-n \(.*\) -m .*/\1/p')"   # older installs: inside the options
OLD_DEV="$(printf '%s' "$OLD_OPTS" | grep -oE -- '-o [^ ]+' | cut -c4- || true)"
OLD_METERS=0; printf '%s' "$OLD_OPTS" | grep -qE '(^| )-v( |$)' && OLD_METERS=1
OLD_RDEV="$(conf_get "$RCONF" RIP_DEVICE)"; OLD_RDIR="$(conf_get "$RCONF" RIP_DIR)"; OLD_ROFF="$(conf_get "$RCONF" RIP_OFFSET)"
OLD_VER="$(grep -oE '^CADENCE_VERSION = "[^"]+"' "$USER_HOME/cadence/artist_grid_server.py" 2>/dev/null | cut -d'"' -f2 || true)"

# ---------------------------------------------------------------- questions
find_lms() {   # LMS answers a UDP broadcast on 3483 with its name, address and web port
  python3 - <<'PYDISC' 2>/dev/null || true
import socket, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1); s.settimeout(0.4)
try:
    for _ in range(3):
        s.sendto(b"eNAME\0JSON\0", ("255.255.255.255", 3483))
except OSError:
    pass
seen, end = set(), time.time() + 2.0
while time.time() < end:
    try:
        d, (ip, _) = s.recvfrom(1500)
    except socket.timeout:
        continue
    except OSError:
        break
    if not d.startswith(b"E") or ip in seen:
        continue
    seen.add(ip); i, tags = 1, {}
    while i + 5 <= len(d):
        t, n = d[i:i + 4].decode(errors="replace"), d[i + 4]; tags[t] = d[i + 5:i + 5 + n].decode(errors="replace"); i += 5 + n
    print("%s|%s|%s" % (ip, tags.get("JSON", "9000") or "9000", tags.get("NAME", "LMS")))
PYDISC
}

ask_lms() {
  hr; say "1. Your LMS server"
  local found=() line i n
  say "Looking for LMS on your network…"
  while IFS= read -r line; do [ -n "$line" ] && found+=("$line"); done < <(find_lms)
  if [ "${#found[@]}" -eq 1 ]; then
    IFS='|' read -r LMS_HOST LMS_PORT n <<<"${found[0]}"
    yes_no "Found \"$n\" at $LMS_HOST:$LMS_PORT. Use it? [Y/n]: " Y && return
  elif [ "${#found[@]}" -gt 1 ]; then
    for i in "${!found[@]}"; do IFS='|' read -r LMS_HOST LMS_PORT n <<<"${found[$i]}"; say "  $((i+1)). \"$n\" at $LMS_HOST:$LMS_PORT"; done
    i="$(ask "Use which? [1, or 0 to type an address]: " 1)"
    if [[ "$i" =~ ^[0-9]+$ ]] && [ "$i" -ge 1 ] && [ "$i" -le "${#found[@]}" ]; then
      IFS='|' read -r LMS_HOST LMS_PORT n <<<"${found[$((i-1))]}"; return
    fi
  else
    say "None found (it may be on another network, or switched off)."
  fi
  while :; do
    LMS_HOST="$(ask "LMS server address (IP or hostname)${OLD_HOST:+ [$OLD_HOST]}: " "$OLD_HOST")"
    [ -n "$LMS_HOST" ] && break
  done
  LMS_PORT="$(ask "LMS web port [${OLD_PORT:-9000}]: " "${OLD_PORT:-9000}")"
}

ask_audio() {
  hr; say "2. Sound: the player built into this Pi"
  if ! command -v aplay >/dev/null; then
    say "Getting the sound tools…"; sudo apt-get install -y alsa-utils >>"$LOG" 2>&1 || true
  fi
  sudo systemctl stop cadence-player 2>/dev/null || true          # free the DAC for the test tone
  local devs=() labels=() usb=() cur="" line c d i
  while IFS= read -r line; do
    if [[ "$line" =~ ^plughw:CARD= ]]; then
      [ -n "$cur" ] && { c="${cur#plughw:CARD=}"; devs+=("$cur"); labels+=("${c%%,*}"); usb+=(0); }
      cur="$line"
    elif [ -n "$cur" ] && [[ "$line" =~ ^[[:space:]]+ ]]; then
      d="$(echo "$line" | sed 's/^[[:space:]]*//')"; devs+=("$cur"); labels+=("$d")
      if echo "$d $cur" | grep -qi usb; then usb+=(1); else usb+=(0); fi; cur=""
    fi
  done < <(aplay -L 2>/dev/null | grep -A1 '^plughw:CARD=' || true)
  [ -n "$cur" ] && { c="${cur#plughw:CARD=}"; devs+=("$cur"); labels+=("${c%%,*}"); usb+=(0); }
  local nusb=0 lone=-1 def=1
  for i in "${!usb[@]}"; do [ "${usb[$i]}" = 1 ] && { nusb=$((nusb+1)); lone=$i; }; done
  for i in "${!devs[@]}"; do [ -n "$OLD_DEV" ] && [ "${devs[$i]/plughw:/hw:}" = "${OLD_DEV/plughw:/hw:}" ] && def=$((i+1)); done
  [ "$def" = 1 ] && [ "$nusb" = 1 ] && def=$((lone+1))
  if [ "${#devs[@]}" -eq 0 ]; then
    say "No audio outputs found. Is the DAC plugged in?"
    AUDIO_DEV="$(ask "Type an ALSA device (e.g. plughw:0,0), or leave empty to skip the player: " "")"
  else
    say "Outputs:"
    for i in "${!devs[@]}"; do say "  $((i+1)). ${labels[$i]}$([ "${usb[$i]}" = 1 ] && echo '   (USB DAC)')"; done
    i="$(ask "Play through which? [$def]: " "$def")"
    if [[ "$i" =~ ^[0-9]+$ ]] && [ "$i" -ge 1 ] && [ "$i" -le "${#devs[@]}" ]; then AUDIO_DEV="${devs[$((i-1))]}"; else AUDIO_DEV="$i"; fi
  fi
  [ -z "$AUDIO_DEV" ] && return
  if yes_no "Play a short test tone on it now? [Y/n]: " Y; then
    speaker-test -t sine -f 440 -c 2 -l 1 -D "$AUDIO_DEV" >/dev/null 2>&1 && say "  (if you heard a tone, that's the one)" || say "⚠️  The tone didn't play. Check the DAC; the install will carry on."
  fi
  say ""; say "Playback quality:"
  say "  1. Standard           safe conversion, always works"
  say "  2. Best (bit-perfect) the DAC gets the music untouched, at its own rate"
  AUDIO_Q="$(ask "Choose [2]: " 2)"; [ "$AUDIO_Q" = 1 ] || AUDIO_Q=2
  PLAYER_NAME="$(ask "Player name, as LMS shows it [${OLD_NAME:-Cadence}]: " "${OLD_NAME:-Cadence}")"
  local m=Y; [ "$INSTALLED" = 1 ] && [ "$OLD_METERS" = 0 ] && m=N
  if yes_no "Meters (VU, bars, spectrum in full-screen now playing)? [$([ $m = Y ] && echo Y/n || echo y/N)]: " $m; then WANT_METERS=1; else WANT_METERS=0; fi
}

ask_ripper() {
  hr; say "3. CD ripper (optional)"
  shopt -s nullglob; local drives=( /dev/sr* ) i; shopt -u nullglob
  local def=N; { [ "${#drives[@]}" -gt 0 ] || [ "$HAS_RIPPER" = 1 ]; } && def=Y
  if [ "${#drives[@]}" -eq 0 ] && [ "$HAS_RIPPER" = 0 ]; then say "No CD drive found right now (plug it in first to add the ripper)."; fi
  if ! yes_no "Add the CD ripper? [$([ $def = Y ] && echo Y/n || echo y/N)]: " $def; then WANT_RIPPER=0; return; fi
  WANT_RIPPER=1
  if [ "${#drives[@]}" -gt 1 ]; then
    for i in "${!drives[@]}"; do say "  $((i+1)). ${drives[$i]}"; done
    i="$(ask "Which drive? [1]: " 1)"; RIP_DEV="${drives[$(( ${i:-1} - 1 ))]:-${drives[0]}}"
  elif [ "${#drives[@]}" -eq 1 ]; then RIP_DEV="${drives[0]}"
  else RIP_DEV="${OLD_RDEV:-/dev/sr0}"; say "Using $RIP_DEV (not connected right now)."
  fi
  RIP_DIR="$(ask "Save rips to [${OLD_RDIR:-$USER_HOME/cadence-rips}]: " "${OLD_RDIR:-$USER_HOME/cadence-rips}")"
  if [ -n "$OLD_ROFF" ]; then
    say "Drive offset already measured: $OLD_ROFF"
    if yes_no "Keep it? [Y/n]: " Y; then RIP_OFF="$OLD_ROFF"; return; fi
  fi
  say "Every drive reads a few samples early or late; bit-perfect rips need that number (the drive offset)."
  say "  1. Measure it at the end of the install (needs a well-known commercial CD)"
  say "  2. I know it (e.g. from accuraterip.com/driveoffsets.htm)"
  say "  3. Later"
  case "$(ask "Choose [1]: " 1)" in
    2) RIP_OFF="$(ask "Drive offset (e.g. +6): " "")"; [[ "$RIP_OFF" =~ ^[+-]?[0-9]+$ ]] || RIP_OFF=later ;;
    3) RIP_OFF=later ;;
    *) RIP_OFF=measure ;;
  esac
}

ask_bluetooth() {
  hr; say "4. Bluetooth (optional)"
  if [ -z "${AUDIO_DEV:-}" ] && [ "$HAS_AUDIO" = 0 ]; then say "Needs the player built into this Pi (question 2), so skipped."; WANT_BT=0; return; fi
  shopt -s nullglob; local hci=( /sys/class/bluetooth/hci* ); shopt -u nullglob
  [ "${#hci[@]}" -eq 0 ] && [ "$HAS_BT" = 0 ] && say "No Bluetooth adapter found right now (the Pi's own, or a USB one plugged in first)."
  say "Play Cadence on a Bluetooth speaker, headphones or radio, or give one its own room in LMS"
  say "(Settings > Bluetooth; one Bluetooth device at a time; the DAC stays bit-perfect)."
  local def=N; [ "$HAS_BT" = 1 ] && def=Y
  if yes_no "Add Bluetooth? [$([ $def = Y ] && echo Y/n || echo y/N)]: " $def; then WANT_BT=1; else WANT_BT=0; fi
}

# ---------------------------------------------------------------- running the parts
STEP_OK=(); STEP_BAD=()
run_part() {   # run_part "Title" script.sh   (answers come in through the CADENCE_* variables)
  local title="$1" script="$2" rc
  printf '%s' "→ $title… "
  { echo; echo "======== $title  ($(date '+%F %T')) ========"; } >>"$LOG"
  ( cd "$WORK" && bash "$script" ) </dev/null >>"$LOG" 2>&1; rc=$?
  if [ "$rc" -eq 0 ]; then say "done"; STEP_OK+=("$title"); else say "didn't finish (see the log)"; STEP_BAD+=("$title"); fi
  return $rc
}

measure_offset() {
  hr; say "Last step: the CD drive's offset"
  sudo systemctl stop cadence-ripper 2>/dev/null || true
  local go guess off
  go="$(ask "Insert a well-known commercial CD and press Enter (or type s to skip): " "")"
  if [ "$go" = s ]; then say "Skipped. Run this installer again → Change settings → CD ripper when you have one."
  else
    sleep 5; say "Measuring (a few minutes)…"
    sudo -H -u "$USER" -g cdrom cyanrip -d "$RIP_DEV" -f 2>&1 | tee "$WORK/offset.txt" >>"$LOG" || true
    guess="$(grep -oiE 'offset[^0-9+-]*[+-]?[0-9]+' "$WORK/offset.txt" | tail -1 | grep -oE '[+-]?[0-9]+$' || true)"
    sudo eject "$RIP_DEV" 2>/dev/null || true
    [ -n "$guess" ] && say "Measured: $guess" || say "Couldn't read an offset (the disc may not be in the AccurateRip database)."
    off="$(ask "Drive offset [${guess:-none}]: " "$guess")"
    if [[ "$off" =~ ^[+-]?[0-9]+$ ]]; then
      sudo sed -i "s/^RIP_OFFSET=.*/RIP_OFFSET=$off/" "$RCONF"; RIP_OFF="$off"
      say "✔ Offset $off saved"
    else say "No offset saved. Rips wait until it's set (run this installer again → Change settings → CD ripper)."; fi
  fi
  sudo systemctl restart cadence-ripper 2>/dev/null || true
}

export_answers() {
  export CADENCE_NO_REBOOT=1 CADENCE_SKIP_TONE=1 DEBIAN_FRONTEND=noninteractive
  export CADENCE_LMS_HOST="$LMS_HOST" CADENCE_LMS_PORT="$LMS_PORT"
  export CADENCE_AUDIO_DEVICE="${AUDIO_DEV:-}" CADENCE_AUDIO_QUALITY="${AUDIO_Q:-2}" CADENCE_PLAYER_NAME="${PLAYER_NAME:-Cadence}"
  export CADENCE_RIP_DRIVE="${RIP_DEV:-}" CADENCE_RIP_DIR="${RIP_DIR:-}"
  case "${RIP_OFF:-later}" in measure|later) export CADENCE_RIP_OFFSET=later ;; *) export CADENCE_RIP_OFFSET="$RIP_OFF" ;; esac
}

finish() {
  hr
  if [ "${#STEP_BAD[@]}" -eq 0 ]; then say "✅ All done: ${STEP_OK[*]}"
  else say "⚠️  Finished, but these didn't complete: ${STEP_BAD[*]}"; say "   The log says why: $LOG"; fi
  say "   Cadence $(grep -oE '^CADENCE_VERSION = "[^"]+"' "$USER_HOME/cadence/artist_grid_server.py" 2>/dev/null | cut -d'"' -f2) · LMS ${LMS_HOST}:${LMS_PORT}"
  [ -n "${PLAYER_NAME:-}" ] && say "   Player \"$PLAYER_NAME\" on ${AUDIO_DEV/plughw:/hw:}"
  [ "${WANT_BT:-0}" = 1 ] && say "   Bluetooth: Settings > Bluetooth (pair a device there)"
  if [ "${WANT_RIPPER:-0}" = 1 ]; then
    case "${RIP_OFF:-later}" in measure|later) say "   Rips go to ${RIP_DIR} (drive offset not set yet: run this installer again → Change settings → CD ripper)" ;;
      *) say "   Rips go to ${RIP_DIR} (drive offset ${RIP_OFF})" ;; esac
  fi
  say ""
  if yes_no "Restart now to start everything? [Y/n]: " Y; then sudo reboot
  else say "Restart when you're ready:  sudo reboot"; fi
}

# ================================================================ start
clear 2>/dev/null || true
say "🎛️  Cadence installer  (version 2026.11.10)"
hr
if [ "$(id -u)" = 0 ]; then say "Run this as your normal user (it uses sudo when it needs to):  bash cadence-install.sh"; exit 1; fi
say "This needs your password once, for the system changes."
sudo -v || exit 1
( while true; do sudo -n true; sleep 50; done ) 2>/dev/null & SUDO_KEEP=$!
: >"$LOG"; echo "Cadence installer 2026.11.10 — $(date)" >>"$LOG"
unpack

MODE=fresh
if [ "$INSTALLED" = 1 ]; then
  say "Cadence ${OLD_VER:-} is already installed here (LMS ${OLD_HOST}:${OLD_PORT}$([ "$HAS_AUDIO" = 1 ] && echo ", player \"${OLD_NAME}\"")$([ "$HAS_RIPPER" = 1 ] && echo ", CD ripper")$([ "$HAS_BT" = 1 ] && echo ", Bluetooth"))."
  say "  1. Update Cadence to 2026.11.10, keeping all your settings"
  say "  2. Change settings (LMS server, sound, meters, CD ripper, Bluetooth)"
  say "  3. Reinstall everything (asks every question again)"
  case "$(ask "Choose [1]: " 1)" in 2) MODE=change ;; 3) MODE=fresh ;; *) MODE=update ;; esac
fi

case "$MODE" in
update)
  LMS_HOST="$OLD_HOST"; LMS_PORT="$OLD_PORT"
  RIP_DEV="$OLD_RDEV"; RIP_DIR="$OLD_RDIR"; RIP_OFF="${OLD_ROFF:-later}"; WANT_RIPPER="$HAS_RIPPER"
  PLAYER_NAME="$OLD_NAME"; AUDIO_DEV="$OLD_DEV"; WANT_BT="$HAS_BT"
  export_answers
  hr; say "Updating — this takes a few minutes. Details: $LOG"
  run_part "Cadence app and kiosk" cadence-kiosk.sh
  [ "$HAS_RIPPER" = 1 ] && run_part "CD ripper" cadence-ripper.sh
  [ "$HAS_BT" = 1 ] && run_part "Bluetooth" cadence-bluetooth.sh
  finish ;;
change)
  LMS_HOST="$OLD_HOST"; LMS_PORT="$OLD_PORT"; WANT_RIPPER="$HAS_RIPPER"
  RIP_DEV="$OLD_RDEV"; RIP_DIR="$OLD_RDIR"; RIP_OFF="${OLD_ROFF:-later}"; PLAYER_NAME="$OLD_NAME"; AUDIO_DEV="$OLD_DEV"; WANT_BT="$HAS_BT"
  hr; say "What would you like to change?"
  say "  1. LMS server   2. Sound (output, quality, name, meters)   3. CD ripper   4. Bluetooth"
  WHAT="$(ask "Choose (one or more, e.g. 2 3): " "")"
  [[ "$WHAT" == *1* ]] && ask_lms
  [[ "$WHAT" == *2* ]] && ask_audio
  [[ "$WHAT" == *3* ]] && ask_ripper
  [[ "$WHAT" == *4* ]] && ask_bluetooth
  export_answers
  hr; say "Applying — details: $LOG"
  [[ "$WHAT" == *1* ]] && run_part "LMS server" cadence-kiosk.sh
  if [[ "$WHAT" == *2* ]] && [ -n "${AUDIO_DEV:-}" ]; then
    run_part "Player (Squeezelite)" cadence-audio.sh
    if [ "$WANT_METERS" = 1 ]; then run_part "Meters" cadence-meters.sh
    elif [ "$OLD_METERS" = 1 ] && [ -f "$PCONF" ]; then             # switched off: take -v back out
      sudo sed -i -E 's/ -v"/"/; s/ -v / /' "$PCONF" && sudo systemctl restart cadence-player && STEP_OK+=("Meters off")
    fi
  fi
  if [[ "$WHAT" == *3* ]] && [ "${WANT_RIPPER:-0}" = 1 ]; then
    run_part "CD ripper" cadence-ripper.sh && [ "$RIP_OFF" = measure ] && measure_offset
  fi
  if [ "${WANT_BT:-0}" = 1 ] && { [[ "$WHAT" == *4* ]] || [[ "$WHAT" == *2* ]]; }; then
    run_part "Bluetooth" cadence-bluetooth.sh                     # (again after a sound change: it learns the new DAC settings)
  elif [[ "$WHAT" == *4* ]] && [ "$HAS_BT" = 1 ]; then
    printf '%s' "→ Bluetooth off… "; ( cd "$WORK" && bash cadence-bluetooth.sh --remove ) </dev/null >>"$LOG" 2>&1 && { say "done"; STEP_OK+=("Bluetooth removed"); } || { say "didn't finish (see the log)"; STEP_BAD+=("Bluetooth removal"); }
  fi
  finish ;;
fresh)
  say ""; say "A few questions first, then it installs everything on its own."
  ask_lms; ask_audio; ask_ripper; ask_bluetooth
  hr; say "That's everything:"
  say "  LMS server   $LMS_HOST:$LMS_PORT"
  [ -n "${AUDIO_DEV:-}" ] && say "  Player       \"$PLAYER_NAME\" on $([ "$AUDIO_Q" = 1 ] && echo "$AUDIO_DEV (Standard)" || echo "${AUDIO_DEV/plughw:/hw:} (bit-perfect)")$([ "$WANT_METERS" = 1 ] && echo ', with meters')" || say "  Player       none"
  [ "$WANT_RIPPER" = 1 ] && say "  CD ripper    $RIP_DEV → $RIP_DIR (offset: $RIP_OFF)" || say "  CD ripper    no"
  [ "${WANT_BT:-0}" = 1 ] && say "  Bluetooth    yes (pair devices in Settings > Bluetooth)" || say "  Bluetooth    no"
  yes_no "Start the install? [Y/n]: " Y || { say "Nothing changed."; exit 0; }
  export_answers
  hr; say "Installing — about 10 minutes; you can leave it. Details: $LOG"
  run_part "Kiosk and Cadence app" cadence-kiosk.sh || { say "The kiosk part is needed for everything else, so stopping here."; finish; exit 1; }
  if [ -n "${AUDIO_DEV:-}" ]; then
    run_part "Player (Squeezelite)" cadence-audio.sh && [ "$WANT_METERS" = 1 ] && run_part "Meters" cadence-meters.sh
    [ "${WANT_BT:-0}" = 1 ] && run_part "Bluetooth" cadence-bluetooth.sh
  fi
  [ "$WANT_RIPPER" = 1 ] && run_part "CD ripper" cadence-ripper.sh && [ "$RIP_OFF" = measure ] && measure_offset
  finish ;;
esac
