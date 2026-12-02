CADENCE — setup files (version 2026.11.10)
==========================================

Hardware: Raspberry Pi 4 (2 GB or more) or Raspberry Pi 5 recommended.
A Pi 3 works but feels sluggish (Chromium, meters, ripping) - better as a piCorePlayer.

EASIEST: ONE INSTALLER
  bash cadence-install.sh

  Run it as your normal user (it asks for your password once).

  Fresh Pi: it finds your LMS server on the network, asks about the sound output
  (with a test tone), quality, player name, meters, the CD ripper and Bluetooth -
  then installs everything on its own (about 10 minutes) and reboots once.
  Log: ~/cadence-install.log

  Cadence already installed: choose
    1. Update      - the latest Cadence, keeping every setting (sound, player
                     name, rip folder, drive offset, display scale, Bluetooth)
    2. Change settings - LMS server, sound (output, quality, name, meters),
                     the CD ripper (including measuring the drive offset),
                     or Bluetooth (add it, or take it out again)
    3. Reinstall   - every question again

  Settings > System shows which version a player runs.

THE SEPARATE PARTS (the same installers, if you only want one)
Install on a fresh Raspberry Pi (Pi OS / Debian 13 trixie), in this order,
as your normal user (the scripts use sudo themselves):

  1. bash cadence-kiosk.sh    Kiosk: autologin + Chromium + the Cadence app.
                              Asks for the LMS address. Contains the app itself.
  2. bash cadence-audio.sh    Local player: Squeezelite to the USB DAC,
                              Standard or Best (bit-perfect) quality.
                              Uses mmap output where the DAC allows, so the meters
                              read full level whatever the volume (as piCorePlayer).
  3. bash cadence-meters.sh   Meters (optional): switches on Squeezelite's
                              visualiser feed so the Meters view shows real levels.
  4. bash cadence-ripper.sh   CD ripper (optional): cyanrip, MusicBrainz lookup,
                              AccurateRip, cover art. Measures the drive offset
                              with a well-known commercial CD.
  5. bash cadence-bluetooth.sh  Bluetooth (optional, after 1 and 2): Bluetooth speakers,
                              headphones and radios in Settings > Bluetooth. See
                              "New in 2026.11.05" below. Restart the Pi once afterwards.
                              Remove: bash cadence-bluetooth.sh --remove
                              (cadence-install.sh asks about it too)

All of them are safe to re-run: they keep existing settings
(PLAYER_MAC, drive offset, rip folder, hand-added lines).

SERVER EDITION (no Pi needed)
  bash cadence-server.sh            install or update
  bash cadence-server.sh --remove   take it off again

  Runs Cadence as a background service on a headless Linux server (Ubuntu Server
  24.04 tested), normally the same machine as LMS - press Enter at both questions to
  use LMS on 127.0.0.1:9000. No screen, no Chromium: phones, tablets, PCs and Pi
  screens open http://<server-ip>:8080 (it asks for another port if 8080 is taken).
  Installs to ~/cadence-server (service: cadence-server, settings in
  /etc/cadence-server.conf) and leaves LMS and everything else alone. Each screen picks
  a room on its own (the one playing, or the first one on) and remembers its choice.
  Meters show on a device playing as a room (Rooms > Play here), measured from its own
  sound. No CD ripper. Meter packs go in ~/cadence-server/vumeters.

The gear icon at the top right opens Settings: Restart Cadence (app only),
Restart, Shut down, and System information. Power controls only work on
the player's own screen, and won't cut a CD rip short without asking.

Tap the cover in the mini bar (or on the playing album's page) for full-screen
now playing: Cover, Mini Meters (cover with meters beneath the title), Meters
(VU / Bars / Spectrum) and Info, plus the queue panel. In both meter views the
VU / Bars / Spectrum switch sits top right; tap the selected button again to
step through that family. VU = five built-in Cadence meters (Cadence Amber,
Ivory Classic, Midnight Blue, Graphite, Phosphor Green), your own meters
(~/cadence/vumeters), plus Gauge,
Studio Dial, Studio II, Chronometer and EV Pulse (with a soft glow); Bars = LED, Amber,
Neon Blue, VU Bar, VU Bar Ivory and VU Bar Slim; Spectrum = Blue, Fire, Sunset, Pulse,
Neon Blue, Neon Green, Neon Multi, Aurora, Horizon, Soundwave and Dot Matrix. All are fed
from Cadence's own level stream (no extra audio pipeline) and matched to piCorePlayer.

Your own Jivelite-Vis VU meters: copy the meter folders (each with its meta.json)
into ~/cadence/vumeters on the player. They appear as an extra choice in the
Meters view; tap it again to step through them. Meters move exactly as JiveLite's
(same scale, instant rise, 1-second fall back to rest).

Finding artists: the A-Z strip beside "Album Artists" jumps to any letter
(tap, or slide a finger along it); letters follow LMS's own sorting. On small
screens it becomes a single letter button that opens a Jump to picker.
Settings > Display > Cover size (Small / Medium / Large) sets one cover size for every grid:
the artist wall, an artist's albums and everything in Streams are always the same size.
Each screen remembers its own choice.

Streams: radio and streaming services (TVHeadend, Bandcamp...) show their own
picture - a station's picon, a track's album art - in the bottom bar, full-screen
now playing and the queue. Cadence fetches it through LMS's image proxy.

Streams: the Music / Streams switch in the top bar opens a page of tiles, one for each
streaming app installed in LMS (TVHeadend, Bandcamp, SoundCloud and others you add; Sounds &
Effects is hidden). TVHeadend opens your radio channels with their picons and channel numbers.
The other apps open their own menus, drawn to match your Music library: any list whose items
have pictures, or that is mostly tracks or albums, becomes a grid (albums and tracks as the library's
album tiles with the same play button; people as artist-wall tiles), text-only lists stay as rows. Albums open into their
tracks, tap a track to play it, and search boxes use an on-screen keyboard on the player's own
screen. Long lists load 50 at a time. Cover size applies here too. Tap Streams again for the tiles.

Screensaver: on the player's own screen, after a while with no music playing and no
touches (Settings > Display > Screensaver: Off, 5, 10 or 30 minutes; 10 by default),
a 12-hour clock and the date appear over a slow lava lamp whose colours drift round
the spectrum. A touch closes it without pressing anything underneath; music starting
from any device closes it too. Browsers on other devices never show it.

Accent colour: Settings > Display > Accent colour (Amber, Blue, Red or Green) changes
everything that is amber - the play/pause button, the Back arrows, Play all, the progress
and volume bars, the A-Z letter and the playing highlight. Remembered on each screen.

Pictures and fonts: Cadence asks LMS for covers at the size they're shown (small in the
bottom bar, tile size in grids, bigger on an album's page and full-screen), so the Pi
fetches and decodes far less. LMS makes and keeps the smaller copies itself and never
enlarges a small cover. The fonts are saved on the Pi in ~/cadence/fonts (by the
installer, or by Cadence the first time it's online), so the screen draws in the right
typeface straight away, even without internet.

Rooms: the speaker button in the top bar lists every player in LMS. Tap a room to
control it from that screen (each screen remembers its own choice; a new screen controls
the main player). Join plays what another room is playing, Add sends what's playing here
to another room, and Unlink / Leave splits them again - LMS's own sync, so the groups
show in Material Skin too. Meters follow the player built into the Pi, so they show for
that room or any room linked with it.

Room audio: any other screen (a PC, tablet or Fire Stick browser) can play music too.
Open Cadence on it, tap the speaker button, then "Play here" - it joins LMS as a room of its
own (name it in Settings > Display > Play on this device). LMS keeps it in sync with the
other rooms, with the main Pi as the clock. If a device sounds early or late next to
another room (a TV or soundbar adds its own delay), set its Player Audio Delay in LMS:
Settings > Player > Audio - once per device. MP3s need mpg123 (the installer adds it).
A device playing as a room shows its own meters too.

Settings after a reboot: the kiosk browser keeps its data in ~/.config/cadence-kiosk,
so the player screen remembers its meter, accent colour, cover size and screensaver
choice through reboots and power cuts.

Smooth on a Pi 4 (new in 2026.10.12): the kiosk browser now uses the Pi's graphics chip
(an old start-up setting had switched it off) and writes frames straight to the screen
(zero-copy). Meters draw without live blur: glows and the cover glow behind full screen are
drawn once and reused, the LED ladders and the newer looks are drawn from ready-made
pictures, and hidden parts (the bottom bar under full screen) stop drawing. The RTA ESD
and RTA Nippon looks are gone; Horizon replaces them. Running the installer again (Update)
puts the new browser settings on a player that's already set up.

New in 2026.10.15:
  Buttons: Back (and the other buttons that take you out of a page) now match the top
  bar's buttons - dark, outlined, with the arrow in the accent colour - and line up with them.
  Clear the queue: open the queue panel (the list button in full screen). Clear sits in its
  top bar; tap it once and it asks "Clear all?", tap again within a few seconds to stop and
  empty the queue for that room (and any room linked with it). The panel still closes with
  the list button, a tap outside it, a swipe to the right, or on its own after a while.

New in 2026.10.16:
  Cadence icon: browser tabs, bookmarks and phones/tablets (Add to Home Screen) show the
  Cadence icon - an amber square with the C, level bars and dot.
  The Frame counter (a testing aid) has gone from Settings > Display.

New in 2026.10.17:
  Radio: with the TVH plugin's EPG mod, each station on Streams > TVHeadend shows what's on
  now as a second line under its name (the plugin's "Now:" line), refreshed about once a
  minute while the page is open. Without the mod the tiles look as before.
  Mouse pointer: hidden on the player's own screen. Moving a mouse shows it; it hides again
  after 3 seconds still. Touches never bring it up. Other screens are unchanged.

New in 2026.10.18:
  Search: the magnifier in the top bar searches your library (LMS's own artist, album and
  song searches). Results appear as you type, from two letters: the best 3 artists, 3 albums
  and 5 songs, with totals. Tap an artist or album to open it, a song to play it, "+" to add a
  song to the queue. "See all results" (or Enter) shows every match.
  On-screen keyboard (player's own screen, for this search and the Streams searches): just the
  keys, floating over the page. "Hide", a swipe down or scrolling the results tucks it away;
  the keyboard button (or tapping the search box) brings it back.

New in 2026.10.19:
  Mini Meters keep one size: the meters are sized once for the screen (allowing for a two-line
  title, the track number, artist and album), so they no longer grow or shrink from track to
  track. Artist and album stay on one line each, ending in "..." when long.
  Next: the "Next:" line (Cover and Mini Meters) always stays on one line, ending in "..."
  when long; tap it to see the queue with full titles.

New in 2026.10.20:
  Info tabs: full-screen Info now has Track / Artist / Album / Lyrics (top right, where the meter
  style switch sits). Artist shows the artist's photo and biography, Album the cover and review,
  Lyrics the words of the playing track - all from LMS's Music & Artist Information plugin.
  Each is looked up only when you open the tab, kept for the session, and follows the music.
  If the plugin has nothing, the tab says so. Each screen remembers the tab you last used.

New in 2026.10.23 (2026.10.20 plus two fixes; the TuneIn additions of 2026.10.21-22 are left out):
  Bandcamp and similar streams: full screen and the Info tab show the real album and artist instead
  of the page's web address and "Album - Artist".
  Covers: a cover that doesn't load the first time (LMS still fetching it from the internet) is tried
  again a few times over the next 20 seconds, in the bottom bar and full screen, instead of staying blank
  until the next track. LMS also gets longer to fetch a picture.
  If 2026.10.21 or .22 was installed, its saved.json, stations.json and station-only.txt in ~/cadence
  (or ~/cadence-server) are no longer used and can be deleted.

New in 2026.10.24:
  TuneIn Radio: a TuneIn tile on Streams (next to TVHeadend, with the picture LMS supplies) opens LMS's own
  TuneIn sections - My Presets, Local Radio, Music, Sports, Podcasts and the rest - and TuneIn's search
  (with the on-screen keyboard on the player's own screen). What's playing shows exactly what LMS sends,
  as in Material Skin and piCorePlayer: song names and covers when a station sends them.
  Saved Stations / Saved Podcasts: tap the heart (top left of a station or podcast tile) to save it; tap
  again to remove it. They appear as the first tiles on the TuneIn page, with a count, once something is
  saved. Each room keeps its own list on the player (saved.json beside the app), not in LMS's Favourites.
  Station name: when a radio stream has no album, the album line (full screen and the bottom bar) shows the
  station's name as LMS sends it, e.g. "Gold Radio UK 1548 (Classic Hits)", as Material Skin does.
  Playing highlight: a TVHeadend station no longer also lights up a TuneIn tile with the same name.

New in 2026.10.25:
  Stream covers: Cadence asks LMS for covers at the size they're shown. When LMS can't make that copy
  (the first moments of a new song, while it's still fetching the picture from the internet), Cadence now
  fetches the picture as it is instead - the same way Material Skin gets it - so the cover shows rather
  than staying blank until the next track.

New in 2026.10.26:
  Add to queue: stream albums and tracks (Bandcamp, SoundCloud and the like) have a "+" beside the
  play button. It adds the album or track to the end of the queue without interrupting what's playing.
  Stream albums: open a Bandcamp album and it now looks like a library album - the whole screen, cover
  on the left with Play, Queue and Shuffle below, numbered tracks on the right (each with its length
  and a "+"). Only real tracks are numbered; extras like "About this album" sit below the tracks.
  SoundCloud lists of singles (each track with its own cover) stay as a grid of tiles.
  SoundCloud band names: LMS doesn't pass on who uploaded a SoundCloud track, but its lists show it.
  Cadence remembers the names from any list opened on any screen (kept in soundcloud-artists.json
  next to Cadence) and shows them on the now playing screen and the bottom bar.
  Bottom bar: a stream's web address no longer shows where the album or station name goes.

New in 2026.10.27:
  Album sort: an artist's page has a switch beside Play all - Newest (as before), Oldest, A-Z (ignoring
  "The", "A" and "An") and Added (most recently added to the library first, LMS's own order). It sorts
  within each group (Albums, EPs, Live, Appears On...). Each screen remembers the choice for every artist.

New in 2026.11.05:
  Bluetooth (optional): cadence-install.sh asks "Add Bluetooth?" (question 4; on a player that's already
  set up: Change settings > 4. Bluetooth), or run bash cadence-bluetooth.sh on its own and restart the Pi
  once. Settings > Bluetooth then gets a Bluetooth section (refresh the screen after installing):
    Off / On       Bluetooth itself.
    Add a device   Put the speaker, headphones or radio into pairing mode, tap Search, then Pair.
    Sound goes to  The DAC, or any paired device: Cadence's own sound plays there instead. It stays the
                   same player in LMS (same name, queue, Rooms and linking) and carries on from the same
                   place in the song. Tap the DAC to come back. On the DAC Cadence still plays it directly
                   (bit-perfect); on Bluetooth the sound goes through PipeWire.
    Make a room    Gives a paired device a player of its own in LMS, named after the device: pick it in
                   Rooms, or link it with another room to play in sync. Stop room takes it out again.
  One Bluetooth device at a time: either Cadence's own sound, or one room. Making another device the room
  takes over from the old one. Sending Cadence's sound to a Bluetooth device pauses the room (its device is
  let go); back on the DAC, the room carries on by itself.
  Switched off: if the Bluetooth device Cadence plays on is switched off, Cadence goes back to the DAC by
  itself within a few seconds and carries on there; pick the device again under Sound goes to when it's
  back on. For those few seconds the sound goes nowhere (never to HDMI or the Pi's headphone socket).
  A room's device, or a device you've picked that's still off, is called every 5 seconds until it answers,
  so it plays again soon after it's switched on. Reconnect does the same at once. Forget removes a device
  (tap twice).
  Quality: PipeWire uses the best codec the device and the Pi share - SBC for most speakers, aptX, aptX HD or
  LDAC on better ones - with no settings to change.
  Notes: phones can't connect to the Pi and stream into it (Bluetooth here only sends). Some radios (a Pure
  in standby, say) take up to half a minute to be noticed as gone; switching them to another input first
  is quicker. Check what's happening with:  journalctl -u cadence-bt-reconnect -f
  Remove: bash cadence-bluetooth.sh --remove (Cadence back on the DAC; paired devices are kept).

New in 2026.11.09:
  Add an album to the queue from an artist's page: each album cover has a "+" beside its play button. It adds
  the whole album to the end of the queue without opening it or stopping what's playing ("Added to queue"
  shows at the bottom). Play and tapping the cover work as before.
  Cover buttons on the player's own screen: the play and "+" buttons on covers (artist pages and Streams) now
  always show on the Pi's touch screen - a finger can't hover, so before they could stay hidden there.
  Screens with a mouse still show them when the pointer is over a cover.

New in 2026.11.10:
  Add a single song to the queue from an album: each track on an album's page has a small "+" at the end of
  its row. It adds just that song to the end of the queue, without stopping what's playing ("Added to queue"
  shows at the bottom and the "+" turns to a tick for a moment). Tapping the rest of the row still plays the
  album from that track, as before. The "+" always shows, on the Pi's screen and from a PC or phone.
