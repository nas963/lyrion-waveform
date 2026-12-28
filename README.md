# Waveform for Lyrion Music Server

Computes the waveform and the dynamic range (DR) of every track in the local library, the way Roon does, so a screen can show them as soon as a track starts.

**Discussion and support:** [Lyrion forum thread](https://forums.lyrion.org/forum/user-forums/3rd-party-software/1844521-announce-waveform-waveforms-and-dynamic-range-dr-in-material-skin) · Bug reports: [GitHub issues](https://github.com/nas963/lyrion-waveform/issues)

![Material Skin Now Playing: the waveform replaces the progress bar, DR6 at the end of the format line](docs/material-needles.jpg)

*Material Skin with Waveform: the waveform in place of the progress bar, the DR value at the end of the format line. The meters come from the [VU Meter](https://github.com/nas963/lyrion-vumeter) plugin. Album: Nine Inch Nails - Ghosts I-IV ([CC BY-NC-SA 3.0](https://creativecommons.org/licenses/by-nc-sa/3.0/us/)).*

- **Background scan.** The plugin goes through the whole library at low priority (`nice`, `ionice`). PCM files go first and DSD goes last, because DSD is much slower to decode. On a large library the first pass can take days. After that, only new and changed tracks are computed, after each library scan of LMS.
- **Tracks at the same time.** The settings choose how many tracks are computed at the same time, one per processor core (automatic: half of the cores). More is faster, as long as the disk keeps up.
- **Dynamic range.** The same decoding pass measures the DR value with the algorithm of the DR Meter (Pleasurize Music Foundation), as Roon shows it: each channel is cut into 3-second blocks, and DR is the difference in dB between the second highest block peak and the RMS of the loudest 20% of blocks, averaged over the channels. The album DR is the rounded average of the rounded track values, once every track of the album is measured. DSD is measured after conversion to 88.2 kHz PCM with a 24 kHz low-pass. With `python3-numpy` installed the measurement is done in numpy (about 25% more time than a waveform alone); without it, in Perl (about twice the time). Waveforms from version 0.5 stay in place and get their DR in the next pass.
- **Playing tracks go first.** When a track starts, its waveform and the next track's waveform are computed before anything else, even with the scan turned off. A 16/44.1 FLAC takes about a second, and a 24/192 track takes a few seconds.
- **Storage.** Waveforms are kept in `<cachedir>/waveform.db` (SQLite, about 1.6 KB per track). Each one is stored with the file's mtime and size, so a changed file is computed again.
- **Formats.** Decoding uses the `sox` that ships with LMS. ALAC/AAC, APE and WavPack are first decoded with the `faad`, `mac` and `wvunpack` that also ship with LMS. Supported formats are FLAC, ALAC, APE, WavPack, WAV, AIFF, MP3, AAC, Ogg, Opus, DSF and DFF, including tracks from cue sheets. DSD WavPack is not supported. 32-bit FLAC needs the system `flac` 1.4 or newer (`apt install flac`), because the sox in LMS cannot read it. Streamed tracks (Qobuz, TIDAL...) get a waveform from the [VU Meter](https://github.com/nas963/lyrion-vumeter) plugin, which records it while the track plays from start to end.

Settings (Settings > Plugins > Waveform) let you turn the scan on or off, choose how many tracks are computed at the same time, show how many tracks have a waveform and a DR value, and delete all waveforms so they are computed again.

<img src="docs/waveform-settings.png" alt="Waveform settings page" width="550">

## Using it

[Cast Now Playing](https://github.com/nas963/lyrion-cast-nowplaying) 0.5+ draws the waveform in place of the progress bar on the TV; 0.7.2+ adds the DR value to the format line ("… flc • DR12").

In Material Skin, the progress bar on the Now Playing page becomes the waveform (also for streamed tracks with a recorded waveform). The played part is in the theme color, and clicking or dragging still seeks. Material Skin 6.5.1 and newer loads the script from the plugin. For an older version the plugin adds a small marked block to `<prefs>/material-skin/custom.js`; the rest of that file is left untouched. The thin bar at the bottom of the screen stays as it is. The DR value is added to the end of the format line ("FLAC … • DR12"), on the Now Playing page and in the bottom bar; hovering over it shows the album DR and the peak in dBFS.

JSON-RPC:

```
["waveform", "get", "url:file:///music/..."]   -> points, peak[], rms[] (0..1000), dr, dr_peak (dBFS),
                                                  album_dr (when every track of the album is measured)
                                                  or  error: not_ready
["waveform", "get", "track_id:123"]
["waveform", "status"]                         -> done, failed, total, dr, dr_done, scan, scan_done, running, jobs, halted
["waveform", "put", "url:qobuz://...", "peak:1,2,...", "rms:1,2,..."]
                                               stores the waveform of a track that is not a local file
                                               (50..2000 points, 0..1000); sent by the VU Meter service
```

`get` on a track without a waveform puts it at the front of the queue. When a waveform is stored, the plugin sends the notification `waveform ready <url>`.

When a track cannot be read, the reason (the error from sox or the decoder) is stored and shown on the settings page under **Failed tracks** (the newest 100), where a tick box tries them all again. A failed track is otherwise tried again after a week, or when its file changes. A track whose file was deleted is not kept as failed, even while the library still lists it. The reason also goes to the server log at the ERROR level: the first 5 failures after a start, then every 100th. If 20 tracks in a row fail, the background scan pauses (the settings page and `halted` in the status say so). It continues when a track succeeds, after the next library rescan, or when the scan is switched off and on in the settings.

## Install

Waveform runs on Linux, piCorePlayer included. It does not run on Windows yet: it computes each track in a separate process (fork and `/bin/sh`), which Windows does not have, so there it stays idle and says so in its settings page and in the server log.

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

## Credits

Reading `alcx` and `mp4x` files, MP3 inside a `.wav` and tracks at 20 kHz or less comes from Tigo's WaveformTigo, a fork of this plugin.
