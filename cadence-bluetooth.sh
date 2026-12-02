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
