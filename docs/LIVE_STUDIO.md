# Live studio

Use `studio -live` to run a portable Blood video graph on a clock. On a Mac,
`studio -vf` runs a linear video chain and `studio -af` processes speech.
Everything in `pkg/media/filter/` is available without device access. The
optional [OBS output](../apps/blood-media/obs/README.md) runs inside OBS.

## Start with a camera feed

Build the CLI from the workspace root. The examples use POSIX shell quoting.
They expect YUV4MPEG2 (Y4M) video or signed 16-bit PCM WAV audio. Decode
compressed sources first. Supply a new path for every recording.

```sh
mkdir -p build
blood build blood_media.main -o build/blood-media
B=./build/blood-media
"$B" studio --help
"$B" studio -i camera.y4m -live '[in]temporaldenoise,clarity[out]' clean.y4m
"$B" studio -i - -live '[in]colorscope=x=4:y=6:w=16:h=10[out]' - < camera.y4m > pass.y4m
"$B" studio -i camera.y4m -i backup.y4m \
  -live '[cam][aux]autoswitch=on=dark:hold=2[out]' -delay 2 program.y4m
```

Use `-` or `pipe:0` for the first input and `-` or `pipe:1` for video output.
The CLI writes each ready frame immediately. Drain stderr separately for
scope JSON and diagnostics. A shell redirection opens its destination
before the CLI runs. Pass a destination path directly for exclusive creation
and automatic cleanup after an error. WAV output must be seekable.

External graph labels follow the resolved input order. Match rates and
provide exactly one frame per source on each tick. The CLI supports one
program output with stable dimensions, pixel format and color description.
`-delay N` queues N output frames then releases one per tick. The default
is zero and EOF releases the rest in order. Byte and queue limits still apply.
A delay changes delivery, preserving the original media clock.

## Effect guide

Use portable names with `-live` or `media.filter`. The last column lists
explicit macOS effects for `-vf`. Only single-frame portable operations can
also appear in a `-vf` chain. Processor choices vary with the OS, SDK, device,
pixel format and dimensions. A native request can return `Unsupported`.

| Operation | Portable graph or embedding | macOS host |
|---|---|---|
| Temporal denoise | `temporaldenoise=strength=0.65:threshold=24:search=4` | `vtdenoise=strength=75`, `mtltemporaldenoise=strength=0.7:threshold=48` or `visionflow=strength=0.75:threshold=32` |
| Detail and peaking | `clarity=amount=1.125:peak=22:flip=true` | `mtlclarity` with the same arguments |
| Convolution and texture | `fir15x9`, `filmgrain` | `mtlfir15x9`, `mtlfilmgrain=strength=43:seed=59` |
| Expand and compress dynamic range | `autohdr`, `tonemap` | `mtlautohdr=transfer=hlg:peak=1000:white=203`, `citonemap=transfer=pq:peak=1000` |
| Live RGB curves | `lut1d` with between-tick edits | `cigrade=file=look.cube:reload=true` |
| Portrait blur, key and heatmap | `portrait=source=green:mode=blur:radius=12` or `source=alpha` | `person=mode=cutout`, `depth=mode=heatmap` or [`mtldepth=model=local.mlpackage`](#estimate-focus-from-one-camera) |
| Track and reframe | `autoframe=size=90x160` | `saliency=size=90x160` |
| Enlarge and reorient | `edgescale=1280:720`, `orient=transpose` | `mtledgescale=percent=200`, `vtupscale=percent=150`, `vtrotate=90` |
| Scopes and program routing | `colorscope`, `autoswitch` | `cihistogram`. Pipe into `-live` for switching |
| Camera buffers | `TemporalState`, `apply_clarity`, `run_capture` | `BMediaCamera` for bi-planar, planar, packed and monochrome capture |
| Shake correction | `stabilize=zoom=1.25:smoothing=0.92:search=12` | `visionstab` with the same parameters |
| Speech isolation | `speechgate` spectral suppression | `-af voiceisolation=mix=100:hq=true` |
| Speech EQ and dynamics | `broadcast=presence=3:deess=6` | `-af broadcast` with a BNNS activation on supported Macs |

### Choose a temporal filter

Use the co-sited Metal filter for a short causal path with one filtered frame
of history. A 16×16 block rejects history when the mean sampled luma change
reaches `threshold`. Within each accepted block, each Y, U or V sample gives
less weight to larger changes. The first frame primes history. `strength`
runs from 0 to 1 and `threshold` runs from 1 to 255 in eight-bit code units.
The defaults are 0.65 and 24. A larger threshold admits more motion into the
average and can leave trails.

```sh
"$B" studio -i camera.y4m -vf 'mtltemporaldenoise=strength=0.7:threshold=48,mtlclarity=amount=0.125:flip=true' preview.y4m
```

This chain keeps the intermediate Y and UV planes on an IOSurface. Use
`temporaldenoise` with `search=0` for the scalar reference. For moving
subjects try `search=4` in the portable graph or `visionflow` in the host.
`vtdenoise` uses VideoToolbox's own filter and a 0–100 strength scale.
If the device cannot run a requested effect, the host returns `Unsupported`.

### Scopes and switching

`colorscope` and `cihistogram` emit one JSON object per tick on stderr.
`rgb128` contains 128 R, 128 G and 128 B counts in that order. Each
channel sums to the number of pixels in the selected region. Supply
`x=3:y=7:w=73:h=51` to restrict the region. The API carries 384 little-endian
u32 counts as frame side data. The Y4M command consumes that attachment for
the report and leaves the image intact.

`autoswitch` pairs the primary and standby frames before choosing a source.
Use `on=dark`, `frozen`, `flash`, `cut`, `hud` or `any`. The HUD detector
looks for a local change in the selected region. Set `idle` for the
inactivity window, `change` for the change threshold, `dark` for the black
level and `hold` for the minimum time on standby in ticks. The primary clock
continues across switches. Match size, pixel format, sample aspect ratio and
color at the switch. Both feeds must declare the same scan type and field
order. Switching between mixed-interlace streams is unsupported. Equivalent
aspect ratios such as 8:9 and 16:18 share the primary's header. Both sources
must deliver frames while on standby.
These rules detect visual events. Silence detection is a separate audio job.

### Follow a subject or supply a matte

```sh
"$B" studio -i camera.y4m -vf 'saliency=size=540x960,person=mode=blur:radius=12' speaker.y4m
"$B" studio -i camera.y4m -depth focus.y4m -vf 'depth=mode=cutout' subject.y4m
"$B" studio -i camera.y4m -vf 'visionstab=zoom=1.25:smoothing=0.92:search=12' steady.y4m
```

`saliency` uses a Vision attention region. `visionstab` estimates translation
from a Vision flow field. Both use a causal crop, with `zoom` reserving space
for camera motion and `smoothing` retaining past corrections. There is no
look-ahead. A change of scene can reset the trajectory. Rolling-shutter
correction and gyroscope input are outside the translation model.

`person` obtains a foreground confidence mask from Vision. `-depth` takes a
synchronized 8-bit `Cmono` Y4M focus mask with matching dimensions, frame
rate, scan declaration and frame count. Use progressive sources and provide
0 for background and 255 for sharp foreground.
Normalize physical distance or disparity to this convention before use.
Neither the confidence map nor the heatmap measures distance.

For a direct Metal blur, use `mtldepth=radius=12` in place of
`depth=mode=blur:radius=12` with a focus stream, or use
`mtlperson=radius=12` to get the mask from Vision. The shader works directly
on the two 4:2:0 surfaces. It protects a chroma pair if any of its four
luma samples is in focus. The mask upload borrows no input memory after
the call. `depth` and `person` use the portable RGB compositor, which
also supports cutouts and heatmaps. It uses 16 background-weighted
samples in blur mode. `cutout` writes `444alpha`
and `heatmap` writes `444`. Portable `portrait` can generate a soft matte
from green dominance or a source alpha channel.

### Estimate focus from one camera

For a single video feed, point `depth` or `mtldepth` at a trusted local Core ML
model. The [Apple conversion of Depth Anything V2 Small](https://huggingface.co/apple/coreml-depth-anything-v2-small)
can focus on objects as well as people. Place the complete
[`DepthAnythingV2SmallF16.mlpackage` directory](https://huggingface.co/apple/coreml-depth-anything-v2-small/tree/cfef6f6f2a70783dedc0bfae40cecbc2052285d3/DepthAnythingV2SmallF16.mlpackage)
in your working directory. The program never fetches weights. Core ML
[compiles the package](https://developer.apple.com/documentation/coreml/mlmodel/compilemodel(at:))
once when the stage opens. For frequent restarts, pass an existing
`.mlmodelc` directory instead. Use one model per chain.

```sh
M=DepthAnythingV2SmallF16.mlpackage
"$B" studio -i camera.y4m -vf "mtldepth=model=${M}:far=34:near=67:radius=14" lens.y4m
"$B" studio -i camera.y4m -vf "depth=model=${M}:mode=heatmap" heat.y4m
"$B" studio -i camera.y4m -vf "depth=model=${M}:far=34:near=67:mode=map" focus.y4m
"$B" studio -i camera.y4m -depth focus.y4m -vf 'mtldepth=radius=14' replay.y4m
```

Use limited-range BT.709 8-bit 4:2:0 video. The host scales the frame to
the model's `image` input (BGRA) and scales its `depth` output (one channel
of half or single precision floats) back to the frame size. Each feature is
limited to 2048 pixels per axis. Larger predictions represent closer objects.
Each frame maps its lowest prediction to 0% and its highest to 100%. The
focus mask rises linearly from 0 at `far` to 255 at `near`. The defaults
are 0 and 100. Keep `0 <= far < near <= 100`. The same ramp drives
`depth=mode=cutout` and `depth=mode=blur` when a model is set.

Use `mode=map` as the last stage to save full-range monochrome Y4M for reuse
with `-depth`. Choose one focus source for the effect. Flat or nonfinite
predictions fail the operation. Focus can shift as the range in the scene
changes. The values describe relative proximity in each frame and carry
no physical units or temporal smoothing.

To check the reference model offline, set `M` as above and run this from
the repository root after building the CLI. The test moves a sphere across
a tiled floor, checks focus direction and alpha, and compares direct Metal
blur against playback of the saved map.

```sh
make -C apps/blood-media/tests depth MODEL="$PWD/$M"
```

### Detail, orientation and grading

```sh
"$B" studio -i camera.y4m -vf 'mtlclarity=amount=1.125:peak=22:flip=true' peaking.y4m
"$B" studio -i camera.y4m -vf 'vtrotate=90,cigrade=file=look.cube:reload=true' graded.y4m
"$B" studio -i sdr.y4m -vf 'mtlautohdr=transfer=pq:peak=1000:white=203' pq.y4m
"$B" studio -i pq.y4m -vf 'citonemap=transfer=pq:peak=1000' preview.y4m
```

- `peak` is a focus threshold in 8-bit luma units. Set it to zero to turn
  off highlighting. `fir15x9` and `mtlfir15x9` take `taps='…'` with 135
  space-separated signed Q4.12 integers in row order. An identity kernel
  has 4096 at zero-based index 67 and zero elsewhere. There is no implicit
  normalization.
- `mtlfilmgrain` synthesizes seeded AV1 luma grain with constant strength.
  Use the stateful portable `filmgrain` for coded AV1 or AFGS1 instructions.
- `orient` and `vtrotate` accept `identity`, `mirror`, `flip`, `180`, `90`,
  `270`, `transpose` and `transverse`. `edgescale` uses nonnegative
  interpolation weights along a low-gradient diagonal. Try `vtupscale` for
  super-resolution at a supported ratio. `percent` specifies the linear ratio
  in percent. The input and output dimensions must work on the selected device.
- `cigrade` accepts a 1D RGB `.cube` file with 2 through 65,536 rows per
  channel, including 705. Write a complete new file and rename it over the
  old one when `reload=true`. After loading the first valid table, a failed
  edit leaves the last complete table active. The reader checks the file
  every frame in this mode. The embedded graph also accepts hot edits.
- The native grade and RGB histogram use limited-range BT.709. Missing
  primaries, transfer and matrix tags default to BT.709. Explicitly different
  components are rejected. The grade writes limited range and `XBMCICP=1:1:1`
  while the histogram leaves the video unchanged.
- Native video effects start with even progressive limited-range 8-bit
  4:2:0 Y4M, apart from `citonemap` which takes limited-range 10-bit 4:2:0.
  `mtlautohdr` expands BT.709 sources to 10-bit PQ or HLG. `citonemap` uses
  Core Image headroom mapping to return to 8-bit BT.709. The explicit
  transfer must agree with any source tag. Tagged HDR inputs also need
  BT.2020 primaries and a BT.2020 nonconstant-luminance matrix. The peak
  and white levels use nits. Choose the source's actual peak when mapping to SDR.
- The Y4M extension `XBMCICP=p:t:m` carries H.273 primaries, transfer and
  matrix codes. `9:16:9` signals BT.2020 PQ and `9:18:9` signals BT.2020 HLG.
  Readers that ignore custom X tags may need an explicit color override.
  These codes do not carry mastering metadata, dynamic tone maps or a
  receiver's display capabilities.

### Sound and stills on macOS

```sh
"$B" studio -i mic.wav -af 'voiceisolation=mix=100:hq=true,broadcast=presence=3:deess=6' voice.wav
"$B" studio -i camera.y4m -vf 'null' -snapshots 30 shot
```

For a portable isolation pass use the spectral floor estimator in
`speechgate`. For example, with 16-bit PCM input, this keeps the original
channel layout and applies an 80 percent wet mix.

```sh
"$B" convert -i mic.wav -af 'speechgate=suppress=12:mix=0.8' -c:a pcm_s16le portable.wav
```

The macOS WAV chain accepts mono or stereo signed 16-bit PCM. Use either effect
alone or put isolation first. The host creates a sound isolation Audio Unit
per channel and compensates for the reported delay. `broadcast` processes
512-point overlapping windows, links the channels and flushes the last
partial window. Tune `warmth`, `presence`, `deess`, `threshold`, `suppress`
and `mix`. Its spectral gains are analytic. There are no downloaded model
weights or measured suppression guarantees.

`-snapshots N prefix` writes `prefix-0.jpg`, `prefix-N.jpg` and so on. Each
of two VideoToolbox hardware JPEG sessions holds at most one outstanding
image. The CLI finishes them in submission order. Previously completed
JPEGs survive a failure. Use progressive 8-bit 4:2:0 and a positive interval.
The OS assigns engines.

## Direct integration

Use `media.filter.LiveGraph.new(spec, delay, limits)` with explicit external
pad labels for a fixed-rate program. Check `inputs()` and `outputs()` once.
Use `Executor` for variable-rate or look-ahead filters. The graph retains
filter history, so dedicate an instance to each clock.

```blood
let g = media.filter.LiveGraph.new("[cam]temporaldenoise,colorscope[out]", 2, limits)?
if g.process(tick, [ .Video(move incoming) ])? {
    if g.output(0) is .Some(.Video(v)) {
        preview(v)
        inspect_scope(v.side_data)
    }
    publish(g.take())
}
```

The snippet assumes host callbacks and an owned `incoming` frame. A tick
must be strictly greater than the previous one. `process` returns false
while filling the delay. `output_tick()` identifies the released source
tick. `output(index)` borrows a cached result, so preview and inspection
do not run the graph again. `take()` transfers ownership and clears the
current result. Call `drain()` and consume one ready batch per call until
it returns false, then `reset()` before reusing the graph. A failed
processor or a discontinuity also requires reset.

Name a grade `lut1d@cam` and initialize it with `data` containing a valid
`LUT_1D_SIZE` table. After the first successful tick, call
`g.set_lut1d("cam", text)?` between frames. Queued frames keep their old
grade. `max_interleave_packets` bounds the tick count and `max_output_bytes`
bounds the total queued frame and attachment bytes. Processing a graph once
per tick does not eliminate allocations for split branches, format changes
or a delay queue.

For asynchronous capture, run `media.filter.run_capture` on a worker with
bounded input and output channels of `CaptureTick`. A producer may use
`try_send` and handle a rejected tick immediately. Close the input to drain
or close the output to cancel delivery. Release both channels after joining.
The worker filters integer YUV planes without a BGRA intermediary where the
filter supports that layout. Chroma sample pairs stay together when mirrored.

For Mac callbacks compile [Camera.h](../apps/blood-media/native/Camera.h)
with `studio.m` and the host framework list. Supply a Core Video buffer and
a presentation timestamp. The direct path takes these IOSurface-backed
bi-planar inputs and returns the same pixel format after filtering.

| Chroma | 8-bit video / full | 10-bit video / full | 16-bit video |
|---|---|---|---|
| 4:2:0 | `420v` / `420f` | `x420` / `xf20` | — |
| 4:2:2 | `422v` / `422f` | `x422` / `xf22` | `sv22` |
| 4:4:4 | `444v` / `444f` | `x444` / `xf44` | `sv44` |

Eleven other inputs use one reusable bi-planar surface per stream. The
serial worker repacks the active rows before filtering, preserving range,
precision and chroma sampling. Grayscale inputs receive neutral chroma.
Read `outputPixelFormat` after setup to configure the downstream consumer.

| Input | Bi-planar result |
|---|---|
| Three-plane 4:2:0 `y420` / `f420` | `420v` / `420f` |
| Packed 4:2:2 `2vuy`, `yuvs` / `yuvf` | `422v` for either video-range order, `422f` for full range |
| Packed 4:2:2 `v210` / `v216` | `x422` / `sv22` |
| Packed 4:4:4 `v308` / `v410` | `444v` / `x444` |
| Monochrome `L008` / `L010` | `420f` / `xf20` |

See [Apple TN2162](https://developer.apple.com/library/archive/technotes/tn2162/_index.html)
for the packed video sample order. Capture tests check both ranges, row
padding, 10-bit word boundaries and U/V order after mirroring.

Set `denoise` to `BMediaDenoiseMetal` or `BMediaDenoiseVideoToolbox` and
`strength` to a percentage. Zero disables mixing. Metal accepts all layouts
above, with `threshold` in eight-bit codes and zero selecting the default 24.
VideoToolbox requires a supported format and frame size. Leave `threshold`
at zero for that path. Both processors discard history at a cut, a timestamp
rewind or a rendering failure.

The shader uses the actual dimensions of each plane. A flip alone preserves
headroom and footroom. Match each instance to a fixed source format. A full
queue rejects the submit without invoking completion. Accepted jobs retain
the source and complete in order. Pass `cut=YES` at a discontinuity and retain
a result if it must outlive the callback. A null result indicates a processor
failure. The adapter does not open a camera. Unsupported combinations of
temporal filtering and sample layout fail at configuration.

Native chains can pass adjacent compatible operations through Core Video
surfaces. Y4M I/O, portable filters, motion analyses and external masks have
CPU boundaries. Metal histograms transfer a small result to the host.
No API promises that each stage runs on a specific GPU, media block, matrix
coprocessor or Neural Engine.

## Build and validation

The workspace needs no additional packages. macOS builds use the installed
Apple SDK. The host checks availability at build time and at runtime.

| Capability | Requirement |
|---|---|
| Vision optical flow and foreground segmentation | macOS 11 and 12 respectively |
| Monocular focus | Core ML and a compatible local inverse-depth model |
| VideoToolbox rotation and Audio Unit sound isolation | macOS 13 or later |
| Core Image headroom mapping and high-quality isolation | macOS 15 or later |
| VideoToolbox temporal denoise and low-latency super-resolution | macOS 26 SDK and runtime with a supported device and configuration |
| Metal temporal denoise, detail, scaling, grain, histogram and HDR | Compatible Metal device and texture formats |
| OBS AirPlay | Optional macOS 14+ module, OBS SDK and a selected external screen |

The host uses the [VideoToolbox frame processor](https://developer.apple.com/documentation/videotoolbox/vtframeprocessor),
[Vision optical flow](https://developer.apple.com/documentation/vision/vngenerateopticalflowrequest),
[Core Image](https://developer.apple.com/documentation/coreimage),
[Metal Performance Shaders](https://developer.apple.com/documentation/metalperformanceshaders)
and [Audio Unit sound isolation](https://developer.apple.com/documentation/audiotoolbox/kaudiounitsubtype_ausoundisolation).
Explicit processor selection does not request a private driver or require
any system modifications.

```sh
blood check && blood test && blood lint
# macOS checks use a compiled CLI and generated media
make -C apps/blood-media/tests test
make -C apps/blood-media/tests hardware
make -C apps/blood-media/obs test
```

To time the camera adapter, run `make -C apps/blood-media/tests bench` on
a Metal Mac. The burst submits 120 ticks at 3840×2160 per configuration,
using three repeating IOSurfaces, two submissions in flight, a timeline
cut and temporal denoise followed by detail and flip. It checks order,
timestamps and sampled output and reports the median and 95th percentile
submit-to-completion time. There is no input pacing, device capture,
display, recording or network in the timing. The result measures processing
capacity on those buffers. It cannot predict end-to-end camera latency.

The temporal test uses 32 generated 1280×720 frames. Independent triangular
noise is added to three uniform patches (luma levels 128, 184 and 54). For
each of frames 4 through 15, it subtracts the input luma PSNR from the
filtered PSNR, then averages those 12 differences. Both measurements use
the clean level as the reference with a full-scale code of 255. A dry pass
must preserve every Y, U and V byte. It also checks mean luma error below
two codes on each first frame after a cut. Metal runs on every supported
Mac in this suite. The VideoToolbox cases run when available.

The hardware suite compares GPU results with portable kernels, checks
timestamp and EOF handling, verifies signal tags, decodes stills and checks
audio alignment. Device-dependent skips report `Unsupported`. The
[OBS test instructions](../apps/blood-media/obs/README.md#build-and-check)
cover a separate headless runtime. Test the selected receiver and its
negotiated format before relying on HDR or 60 fps on air. A synthetic ramp,
motion sequence or aligned WAV test cannot establish latency, visual quality
or speech suppression on a particular production feed.
