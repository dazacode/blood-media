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
make -C apps/blood-media/obs OBS_CPPFLAGS="-I$OBS_SDK/include/obs -I$OBS_SDK/include" host-test
```

The first target tests audio and video packing offline using Apple frameworks.
The optional `render-test` feeds an offscreen AVFoundation layer at 60 Hz for
ten seconds per signal. It tries 600 NV12 SDR and 600 P010 PQ frames at
3840 × 2160. It checks renderer state and media clock progress, counts
queue and pool stalls and requires at least 99% acceptance on an idle Mac.
These numbers cover local enqueueing. They cannot measure scanout or
wireless playback.

The `host-test` target builds and ad hoc signs a development bundle in
`build/obs/blood-media-airplay.plugin`, starts a headless instance of the
installed OBS frameworks, registers the module and checks that an unselected
output cannot start. Pass `OBS_FRAMEWORKS=/path/to/OBS.app/Contents/Frameworks`
to use another copy. `make all` builds just the bundle. No target installs
the plug-in, changes a profile or starts a network stream.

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
The first accepted sample sets a 1/30 second lead for both tracks. At
60 Hz this schedules two video frames ahead. A longer lead can fill the
renderer queue before it begins releasing samples. If the video renderer
or eight-surface pool is full, the output counts a drop and returns to OBS.

This path uses the macOS extended-display route. It relies on macOS to
negotiate the wireless connection. The receiver determines delivered
resolution, rate, sound routing and HDR presentation. The plugin cannot force
a 4K60 HDR10 link or verify how a receiver displays PQ. Verify those
properties on the target display. The destination is never selected
automatically.
