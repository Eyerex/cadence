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
