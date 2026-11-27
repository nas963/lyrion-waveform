# Waveform for Lyrion Music Server

Computes the waveform of every track in the local library, the way Roon does, so a screen can draw it as soon as a track starts.

- **Background scan.** The plugin goes through the whole library one track at a time, at low priority (`nice`, `ionice`). PCM files go first and DSD goes last, because DSD is much slower to decode. On a large library the first pass can take days. After that, only new and changed tracks are computed.
- **Playing tracks go first.** When a track starts, its waveform and the next track's waveform are computed before anything else, even with the scan turned off. A 16/44.1 FLAC takes about a second, and a 24/192 track takes a few seconds.
- **Storage.** Waveforms are kept in `<cachedir>/waveform.db` (SQLite, about 1.6 KB per track). Each one is stored with the file's mtime and size, so a changed file is computed again.
- **Formats.** Decoding uses the `sox` that ships with LMS. ALAC/AAC, APE and WavPack are first decoded with the `faad`, `mac` and `wvunpack` that also ship with LMS. Supported formats are FLAC, ALAC, APE, WavPack, WAV, AIFF, MP3, AAC, Ogg, Opus, DSF and DFF, including tracks from cue sheets. DSD WavPack is not supported. Streamed tracks (Qobuz, TIDAL...) get a waveform from the [VU Meter](https://github.com/nas963/lyrion-vumeter) plugin, which records it while the track plays from start to end.

Settings (Settings > Plugins > Waveform) let you turn the scan on or off, show how many tracks are done, and delete all waveforms so they are computed again.

## Using it

[Cast Now Playing](https://github.com/nas963/lyrion-cast-nowplaying) 0.5+ draws the waveform in place of the progress bar on the TV.

In Material Skin, the progress bar on the Now Playing page becomes the waveform (also for streamed tracks with a recorded waveform). The played part is in the theme color, and clicking or dragging still seeks. The plugin adds a small marked block to `<prefs>/material-skin/custom.js` that loads `/plugins/Waveform/material/waveform-material.js`. Blocks added by other plugins are left untouched. The thin bar at the bottom of the screen stays as it is.

JSON-RPC:

```
["waveform", "get", "url:file:///music/..."]   -> points, peak[], rms[] (0..1000)  or  error: not_ready
["waveform", "get", "track_id:123"]
["waveform", "status"]                         -> done, failed, total, scan, scan_done, running
["waveform", "put", "url:qobuz://...", "peak:1,2,...", "rms:1,2,..."]
                                               stores the waveform of a track that is not a local file
                                               (50..2000 points, 0..1000); sent by the VU Meter service
```

`get` on a track without a waveform puts it at the front of the queue. When a waveform is stored, the plugin sends the notification `waveform ready <url>`.

## Install

In LMS, go to Settings > Plugins and add this repository URL at the bottom of the page:

```
https://nas963.github.io/lyrion-waveform/repo.xml
```

Then enable **Waveform** and restart LMS.

## Development

- `tools/run-tests.sh` runs the tests. Run it on the server: DBD::SQLite and sox are taken from LMS.
- `tools/deploy-dev.sh` copies the plugin to the dev server.
- `tools/build-release.py <version>` builds the release zip and `repo.xml`.

License: GPL-2.0.
