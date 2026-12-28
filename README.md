# Perch

A Dynamic Island style notch companion for macOS 13+ that turns your desktop into a room built around the music you are playing.

Perch is one self-contained shell script. It writes the Swift source, compiles it with `swiftc -O`, installs `~/Applications/Perch.app`, signs it locally and opens it. There is no Xcode project and no dependencies to install.

## Install

Requirements: macOS 13 or newer and the Command Line Tools (`xcode-select --install`).

```bash
bash build-perch.sh
```

The script rebuilds and replaces `~/Applications/Perch.app` each time you run it.

## What it does

**Dynamic Island**
- Compact pill at the top of the screen showing the current track, artwork, timer or battery alert.
- Expands on hover, click or Control+Option+I into the player: artwork, title, artist, transport controls, progress, sleep timer, pin.

**Desktop**
- An immersive backdrop built from the playing album: the artwork pushed far out of focus and dissolved into deep charcoal, three slow light bodies in the album's palette, a drifting band of light, vignette and film grain.
- The cover sits on that stage as a lit object: specular sweep, reflection, colored glow, gentle float.
- Desktop clock, now playing caption, album reflection, and cinematic crossfades between tracks.
- Two backdrops: **Poster** (the staged room) and **Drift** (slowly turning soft focus).
- Static and animated wallpaper modes that follow the music, with optional restore of your old wallpaper.
- A file shelf under the open island: drop files, links or text onto it, optionally catch new AirDrops and downloads automatically, then drag them out, AirDrop, copy, open or reveal them in Finder.
- An optional player card under the cover.

**Environment**
- Rain on the island glass and on the album cover with real droplet physics: beads fall, collide, merge, leave trails and drip off the cover edge.
- Snow with depth and drifts along the bottom edge, fog, aurora, ambient particles.
- Storm lightning that flashes the cover, the glow and the whole room; sun rays and sunset glow presets; Night Storm, Cozy Snow and Focus presets.
- Interactive: droplets and snow react to the pointer and to button presses.
- Rendered with Metal (one instanced quad per drop) and falling back to SwiftUI Canvas when no Metal device is available.

**Music**
- Spotify and Apple Music playback, transport and progress.
- Lyrics Mode synced to playback position (lyrics looked up from [lrclib.net](https://lrclib.net)).
- Word-by-word glow on the current lyric line, paced to the line's timing.
- Immersive theme: controls and accents take their colors from the artwork.

**System**
- Battery and charging alerts in the island.
- CPU and RAM monitoring, optional on-screen widgets (Music, Album art, Clock, System, CPU and RAM).
- Battery Saver and an automatic saver at 20% battery.
- Mic and camera indicator dots when an app is using either device, and a popup when the audio output device changes.
- A "Keep awake" button that stops the display from going to sleep.

## Controls

- Hover the top edge of the screen to reveal the island, click to expand.
- Control+Option+Space: play/pause. Control+Option+Left/Right: previous/next track. Control+Option+I: island. Control+Option+E: effects.
- Everything is a setting in the island's gear button, grouped into Appearance, Island, Lyrics, Desktop, Weather, Album Cover, Island Effects, Interaction and Widgets. Each toggle is independent.

## Permissions and privacy

- **Automation (Apple Events)** is used to talk to Spotify or Music and to System Events for media keys. macOS asks the first time Perch controls a player.
- **Login item** is registered through `SMAppService` only if you turn on "Launch at login".
- **Network**: the only request Perch makes is to `https://lrclib.net/api/search` when Lyrics Mode is on, sending the track title and artist name. Nothing else leaves your Mac.
- Settings are stored in your user defaults under `local.perch`.

## Uninstall

Quit Perch from the settings sidebar (the "Quit Perch" button). If wallpaper matching is on, turn "Match desktop wallpaper to music" off first so your original wallpaper comes back (the "Restore old wallpaper when off" toggle). Then:

```bash
rm -rf ~/Applications/Perch.app
defaults delete local.perch
```

## Status

Beta. Built and signed locally on macOS; the interface and motion are tuned by hand and still changing.

## License

No license has been chosen yet. All rights reserved for now.
