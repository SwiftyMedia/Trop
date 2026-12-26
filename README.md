# Trop

A free, open source YouTube Music client for iOS. Trop brings ad-free streaming, synced lyrics, offline downloads, and library sync together in a fast, native app.

<p>
	<img src=".github/assets/1.png" width="25%" alt="Homepage" />
	<img src=".github/assets/2.png" width="25%" alt="Player" />
	<img src=".github/assets/3.png" width="25%" alt="Queue" />
</p>

## Highlights

- **Ad-free playback** - stream songs and videos from YouTube Music without interruptions.
- **SponsorBlock** - automatically skips sponsor reads, intros, outros, and non-music sections.
- **Synced lyrics** -time-synced lyrics from Musixmatch, Netease, Kugou, LRCLIB, and Genius.
- **Library sync** - keep playlists, albums, artists, and podcasts in sync.
- **Offline downloads** - save music for listening without a connection.
- **Customization** — equalizer and themes.
- **Queue and history** - manage your queue and revisit your listening history.

## Installation

Requires iOS 26 or later and a YouTube Music account (sign in through the in-app web view).

### Feather / AltStore / SideStore

Add the Trop source, then install the latest stable release. Builds are unsigned, so your client re-signs them with your Apple ID:

```
https://raw.githubusercontent.com/SwiftyMedia/Trop/main/altstore.json
```

> **Note:** AltStore PAL is not supported.

Stable releases are available on the [releases page](../../releases). Nightly builds are published from the [Actions](../../actions) tab.

### Manual Installation

To build an unsigned IPA locally, run `./build_ipa.sh`; the output is `build/Trop.ipa`.

## Notable mentions

- [InnerTubeX](https://github.com/MetrolistGroup/innertubex) - eXtended InnerTube API library for Kotlin
- [zemer-cipher](https://github.com/ZemerTeam/zemer-cipher) - YouTube cipher deobfuscation and PoToken generation
- [Metrolist](https://github.com/MetrolistGroup/Metrolist) - YouTube Music client for Android
- [SongRec](https://github.com/marin-m/SongRec) - Shazam fingerprints for song recognition

## Community

Join the [Discord server](https://discord.gg/QrMwZAfU97) for support and discussion.

## License

This repo is licensed under [GPLv3](LICENSE.txt). Trop is not affiliated with, endorsed, or sponsored by Google or YouTube.
