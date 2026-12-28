# Blood Media AirPlay output for OBS on macOS

This optional host registers the raw program output `blood_media_airplay` with
[libobs](https://docs.obsproject.com/reference-outputs). It runs in OBS. Its
only inputs are the OBS video mix and, if enabled, the stereo program mix.
The Blood workspace, CLI and library have no OBS build or runtime dependency.

## Build and check

Use macOS 14 or newer, Xcode Command Line Tools, and OBS public headers
matching the host ABI. The include path must contain `obs-module.h`,
`obs-frontend-api.h`, the generated `obsconfig.h` and the SDK's SIMD headers.

```sh
make -C apps/blood-media/obs test
make -C apps/blood-media/obs render-test
make -C apps/blood-media/obs OBS_CPPFLAGS="-I$OBS_SDK/include/obs -I$OBS_SDK/include" host-test program-test
```

The first target tests audio and video packing offline using Apple frameworks.
The optional `render-test` feeds an offscreen AVFoundation layer at 60 Hz for
ten seconds per signal. It tries 600 NV12 SDR and 600 P010 PQ frames at
3840 × 2160. The first PQ callback arrives 49 ms late, followed by two
more frames in quick succession. The test checks renderer state, clock
progress and queue stalls. It requires at least 99% acceptance on an idle
Mac. A separate clock test starts with audio at a stream-relative time of zero.

The `host-test` target builds and ad hoc signs a development bundle in
`build/obs/blood-media-airplay.plugin`, starts a headless instance of the
installed OBS frameworks, registers the module and checks that an unselected
output cannot start. Pass `OBS_FRAMEWORKS=/path/to/OBS.app/Contents/Frameworks`
to use another copy. `make all` builds just the bundle.

The optional `program-test` runs a generated 3840 × 2160, 60 Hz program
through libobs and the same video callback as the output. Run on an idle
Mac capable of 4K60. The three runs cover NV12 SDR, P010 PQ and conversion
from planar I010 PQ. Each delays the first callback by 49 ms, checks the
changing luma range and stereo PCM timing and counts drops at startup
and after tick 30. The renderer stays offscreen and the audio samples
are checked in memory. No target opens a capture device, installs the
plug-in, changes a profile or starts a network stream. Neither timed test
measures display scanout or wireless playback.

## Use

1. Install the bundle in the macOS OBS plug-in directory and restart OBS.
   Distribution builds require a signing identity accepted by the host.
2. Pair the AirPlay receiver in macOS and use it as a **separate display**.
   If sending sound, select the AirPlay audio output in Sound settings.
3. In OBS, select **Tools → Blood Media AirPlay…**. Select the program display,
   optionally enable the AirPlay audio route and click **Start output**.
   The menu accepts extended external displays, including wired sinks. Check
   the screen name before starting. Built-in, main and mirrored screens are
   excluded.
4. Choose the same Tools command to stop. A display topology change ends the
   output. Select the receiver again to resume.

## Signal and limits

The output accepts even dimensions through 4096 × 2160 and up to 60 fps,
including 60000/1001. It requests limited-range NV12 for SDR or P010 for
Rec. 2100 PQ. It attaches the corresponding primaries, matrix and transfer
function and refuses HLG and PQ on a display without HDR headroom. It
preserves PQ samples without inventing mastering or content-light metadata.
OBS owns the raw planes until the callback returns, so the adapter copies
them to a bounded Core Video pool. Stereo PCM uses 48 kHz float. Audio and
video use OBS timestamps and a common AVFoundation render synchronizer.
The first accepted sample sets a 1/30 second lead for both tracks, equal
to two 60 Hz ticks. The adapter uses a recent OBS host timestamp to keep
a late first callback from delaying the entire program. A stream-relative
timestamp gets a fresh host anchor. When the renderer stops requesting
frames, the adapter only admits video due within the next 1/30 second.
Each frame still needs a lease from the eight-surface pool. A failed lease
counts as a dropped frame and returns immediately to OBS.

This path uses the macOS extended-display route. It relies on macOS to
negotiate the wireless connection. The receiver determines delivered
resolution, rate, sound routing and HDR presentation. The plugin cannot force
a 4K60 HDR10 link or verify how a receiver displays PQ. Verify those
properties on the target display. The destination is never selected
automatically.
