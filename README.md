# Cadence

A dedicated music appliance for [Lyrion Music Server](https://lyrion.org/) (LMS), in the spirit of the Meridian Sooloos:
a Raspberry Pi with a touch screen and a USB DAC that browses your library by cover art, plays bit-perfect,
shows real VU meters and spectrum, rips CDs, and can send sound to Bluetooth speakers.
A server edition runs the same screen on a headless Linux box for phones, tablets, PCs and TVs.

![Cadence now playing: Mini Meters view, on the player's own screen](screenshots/now-playing.png)

## What it does

- **Browse by cover:** an artist wall, album grids, album pages with formats and sample rates, search.
- **Play:** a mini bar and full-screen now playing (Cover, Mini Meters, Meters, Info), a queue, and add-to-queue for albums and single tracks.
- **Bit-perfect playback:** Squeezelite straight to the USB DAC, each track at its own sample rate.
- **Meters:** five classic VU faces, five dial meters, spectrum and bars, from Squeezelite's own level feed. piCorePlayer (JiveLite) frame meters can be added too.
- **Rooms:** every LMS player is a room; link rooms to play in sync.
- **Streams:** radio and the LMS apps, with saved stations and shows.
- **CD ripper (optional):** cyanrip with MusicBrainz, AccurateRip and cover art.
- **Bluetooth (optional):** send Cadence's sound to a Bluetooth speaker or headphones, or give one Bluetooth device a room of its own.
- **Screensaver:** a drifting clock on the player's own screen when nothing is playing.

## Screenshots

| | |
|---|---|
| ![The artist wall](screenshots/artists.png) | ![Streams: radio and the LMS apps](screenshots/streams.png) |
| **The artist wall** - every album artist, A to Z | **Streams** - TVHeadend radio, BBC Sounds and the LMS apps |
| ![Settings: Bluetooth](screenshots/bluetooth.png) | ![The CD ripper](screenshots/cd-ripper.png) |
| **Bluetooth** - send the sound to a speaker or headphones, or make a room | **CD ripper** - pick the exact pressing, then rip |

All taken on the player's own 1024 x 600 touch screen.

## Install

Download the latest `cadence-setup-*.zip` from [Releases](../../releases), copy the `cadence` folder to the Pi
(WinSCP works well), then:

```
cd ~/cadence
sed -i 's/\r//' *.sh
bash cadence-install.sh
```

On a fresh Pi it finds your LMS server, asks about the sound output, player name, meters, the CD ripper and Bluetooth,
installs everything and reboots once. On a Pi that already has Cadence it offers **Update**, **Change settings** or **Reinstall**.

**Hardware:** Raspberry Pi 4 (2 GB or more) or Pi 5, Raspberry Pi OS (Debian 13 trixie), a USB DAC, and a touch screen.

**Server edition** (no Pi needed): `bash cadence-server.sh` on the LMS machine, then open `http://<server-ip>:8080`.

The full guide, including every option and what's new in each version, is in [README.txt](README.txt).

## Files

| File | What it is |
|---|---|
| `cadence-install.sh` | The one installer: fresh install, update, change settings |
| `cadence-kiosk.sh` | Kiosk: autologin, Chromium and the Cadence app |
| `cadence-audio.sh` | Squeezelite to the USB DAC (Standard or Best quality) |
| `cadence-meters.sh` | Switches on Squeezelite's level feed for the meters |
| `cadence-ripper.sh` | The CD ripper |
| `cadence-bluetooth.sh` | The Bluetooth add-on |
| `cadence-server.sh` | The server edition |
| `artist_grid_server.py` | The Cadence app itself (also built into the installers) |

## Licence

MIT - see [LICENSE](LICENSE). Fonts (Space Grotesk, Manrope, IBM Plex Mono, Barlow Condensed) are downloaded at install time
under the SIL Open Font License.
