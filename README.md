<p align="center">
  <img src="docs/banner.svg" alt="Perch — your Mac's notch, alive with the music you play" width="100%">
</p>

<p align="center">
  <a href="https://github.com/pearchdymincisland/perch/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/pearchdymincisland/perch?style=flat-square&label=release&color=ff9d5c"></a>
  <img alt="macOS 13+" src="https://img.shields.io/badge/macOS-13%2B-12141c?style=flat-square&logo=apple&logoColor=white">
  <img alt="SwiftUI + Metal" src="https://img.shields.io/badge/SwiftUI%20%2B%20Metal-ff9d5c?style=flat-square">
</p>

<p align="center"><a href="https://pearchdymincisland.github.io/perch/"><b>Website</b></a> · <a href="https://github.com/pearchdymincisland/perch/releases/latest">Download</a> · <a href="https://github.com/pearchdymincisland/perch/blob/main/LICENSE">MIT License</a></p>

# Perch

**Your Mac's notch, alive with the music you play.**

Perch is a Dynamic Island–style notch companion for macOS 13+ that turns your desktop into a room built around your music: a living island at the top of the screen, a backdrop made from the album cover, rain and weather that react to you, lyrics timed word by word — and every effect is a toggle you own.

It is a single self-contained shell script. It writes the Swift source, compiles it with `swiftc -O` on your Mac, installs `~/Applications/Perch.app`, signs it locally and opens it. No Xcode project, no dependencies to install, no account, nothing to trust but the code in front of you.

## Screenshots

<p align="center">
  <img src="docs/desktop.jpg" alt="The Perch desktop layout: clock, album cover and player" width="80%">
</p>
<p align="center">
  <img src="docs/island.jpg" alt="The open Perch island with playback controls" width="40%">
  <img src="docs/settings.jpg" alt="The Perch settings window" width="40%">
</p>

**Watch the demo:** [Perch in action](docs/tour.mp4) · Figures use made-up songs and artwork.

## Install

**Requirements:** macOS 13 or newer, and the Command Line Tools. If you don't have them:

```bash
xcode-select --install
```

**Then install Perch** (takes about a minute):

```bash
curl -fsSL https://github.com/pearchdymincisland/perch/releases/latest/download/build-perch.sh -o build-perch.sh
bash build-perch.sh
```

Prefer to look before you run? Grab [`build-perch.sh`](https://github.com/pearchdymincisland/perch/releases/latest) from the Releases page, poke through it, then run `bash build-perch.sh`. Running the script again rebuilds and replaces `~/Applications/Perch.app` — that's also how you update.

## Why Perch

- **It's a room, not a widget.** The album art you're playing becomes the light in the room: a blurred, deep-charcoal stage, slowly moving color, the cover floating as a lit object with a specular sweep, reflected on the desktop clock.
- **Weather that behaves like weather.** Rain beads fall, collide, merge, leave trails and drip off the cover edge. Lightning flashes the cover, the glow and the whole room. Sun rays and sunset presets change the light. The droplets react to your pointer.
- **Your settings stay yours.** Every toggle works independently — island, lyrics, desktop, weather, cover, interaction, widgets — and they're all in one gear button. Battery Saver, automatic saver at 20%, and effects that pause when you're in another app's fullscreen game or video.
- **Nothing is sent anywhere.** No account, no telemetry, no analytics. The only network request Perch ever makes is the lyric lookup when Lyrics Mode is on.

## What it does

### Dynamic Island
- Compact pill at the top of the screen showing the current track, artwork, timer or battery alert.
- Expands on hover, click or Control+Option+I into the player: artwork, title, artist, transport controls, progress, sleep timer, pin.

### Desktop
- An immersive backdrop built from the playing album: the artwork pushed far out of focus and dissolved into deep charcoal, three slow light bodies in the album's palette, a drifting band of light, vignette and film grain.
- The cover sits on the stage as a lit object: specular sweep, reflection, colored glow, gentle float.
- Desktop clock, now playing caption, album reflection, and cinematic crossfades between tracks.
- Two backdrops: **Poster** (the staged room) and **Drift** (slowly turning soft focus).
- Static and animated wallpaper modes that follow the music, with optional restore of your old wallpaper.
- A file shelf under the open island: drop files, links or text onto it, optionally catch new AirDrops and downloads automatically, then drag them out, AirDrop, copy, open or reveal them in Finder.
- An optional player card under the cover.

### Environment
- Rain on the island glass and on the album cover with real droplet physics: beads fall, collide, merge, leave trails and drip off the cover edge.
- Snow with depth and drifts along the bottom edge, fog, aurora, ambient particles.
- Storm lightning that flashes the cover, the glow and the whole room; sun rays and sunset glow presets; Night Storm, Cozy Snow and Focus presets.
- Interactive: droplets and snow react to the pointer and to button presses.
- Rendered with Metal (one instanced quad per drop), falling back to SwiftUI Canvas when no Metal device is available.

### Music
- Spotify and Apple Music playback, transport and progress.
- Lyrics Mode synced to playback position (lyrics looked up from [lrclib.net](https://lrclib.net)).
- Word-by-word glow on the current lyric line, paced to the line's timing.
- Immersive theme: controls and accents take their colors from the artwork.

### System
- Battery and charging alerts in the island.
- CPU and RAM monitoring, optional on-screen widgets (Music, Album art, Clock, System, CPU and RAM).
- Battery Saver and an automatic saver at 20% battery.
- Mic and camera indicator dots when an app is using either device, and a popup when the audio output device changes.
- A "Keep awake" button that stops the display from going to sleep.

## Controls

- Hover the top edge of the screen to reveal the island, click to expand.
- `Control+Option+Space` play/pause. `Control+Option+←/→` previous/next track. `Control+Option+I` island. `Control+Option+E` effects.
- Everything is a setting in the island's gear button, grouped into Appearance, Island, Lyrics, Desktop, Weather, Album Cover, Island Effects, Interaction and Widgets. Each toggle is independent.

## Permissions and privacy

- **Automation (Apple Events)** is used to talk to Spotify or Music and to System Events for media keys. macOS asks the first time Perch controls a player.
- **Login item** is registered through `SMAppService` only if you turn on "Launch at login".
- **Network**: the only request Perch makes is to `https://lrclib.net/api/search` when Lyrics Mode is on, sending the track title and artist name. Nothing else leaves your Mac.
- Settings are stored in your user defaults under `local.perch`.

## Questions

**Will it slow down my Mac?**
Rain, snow and the animated wallpaper are drawn on the GPU with Metal, and heavy effects pause when Perch is covered by a fullscreen app. If you want it quieter still, turn on Battery Saver (or let the automatic saver kick in at 20%) or switch off any individual effect — most are one toggle.

**Do I need Spotify and Apple Music at the same time?**
No. Perch follows whichever player is active; you can control both, or just one.

**Do I need an internet connection?**
Only for Lyrics Mode (the lyric search). Everything else is local.

**How do I update?**
Download the latest `build-perch.sh` again and run it — the script replaces `~/Applications/Perch.app` in place. Your settings are kept.

**How do I uninstall?**

Quit Perch from the settings sidebar (the "Quit Perch" button). If wallpaper matching is on, turn "Match desktop wallpaper to music" off first so your original wallpaper comes back (the "Restore old wallpaper when off" toggle). Then:

```bash
rm -rf ~/Applications/Perch.app
defaults delete local.perch
```

**Why is it a script instead of a `.dmg`?**
Because every release is the whole app: one readable file that compiles the Swift source on your own Mac with your own toolchain, so there is nothing to notarize and no binary to trust. The full Swift source is right there in the file.

## Status

1.0.3. Built and signed locally on macOS; the interface and motion are tuned by hand.

## License

[MIT](LICENSE) — Perch is free and open source: use it, read it, change it, share it. No account, no subscription, no ads.
