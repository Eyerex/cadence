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
