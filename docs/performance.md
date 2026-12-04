# Performance

How fast AnyRemote is, and the VideoToolbox, ScreenCaptureKit and window
server behavior behind its settings. Every finding was measured before and
after the change. Re-measure before changing an encoder or presentation
setting; `anyremote-bench` and `ANYREMOTE_STATS_STDOUT=1` (see the README)
are the tools.

## Window mirror (M6 Mac18,5, macOS 27, 60 Hz display, network loopback)

Synthetic 940×700 pt window (1880×1400 px) scrolling dense text every
refresh, viewer and host in one app talking over UDP/TCP (127.0.0.1 and the
LAN address). Milliseconds, p50 / p95.

| Stage | |
|---|---|
| Host encode (capture → encoded) | 5.8–6.8 / 6.3–8.2 |
| Receive (capture → reassembled on viewer, clock-synced) | 6.7–7.5 / 7.4–9.7 |
| Decode | 1.2–1.4 |
| Present (decoded → on glass, 60 Hz) | 9–15 |
| **Total (capture → on glass)** | **18–26 / 25–45** |
| Control RTT | 0.3–0.5 |
| Mirror resize → host window applied → new frames | 20–24 |

~48–58 fps at 5–15 Mbps for this workload, no loss.

Full desktop, 1920×1080 pt @2x (3840×2160 px, 4:4:4), shown scaled in a
1612×907 pt window, loopback with a 60 Hz workload: 51–61 fps (as many as
the workload drew), encode 11.5–13 ms, total p50 18–22 ms at 30–55 Mbps
(viewer and host share one media engine here; across two Macs each has its
own). Across a real network add
one-way network latency to *receive*.

## Several windows at once

Opening an app from **Apps** opens all its windows, so several mirrors
stream at once. On macOS 27 ScreenCaptureKit hands over a complete frame of
*every* captured window, its whole area marked dirty, whenever anything on
the host's screen changes; even when that window is unchanged, belongs to
another process and overlaps nothing. The frames are byte-identical to the
previous one. Encoding them all saturated the media engine.
`UnchangedFrameFilter` compares each window frame with the last one (≈1 ms
for a 2400×1600 frame that matches; it stops at the first difference
otherwise) and drops it once the window has been still for 0.5 s (the
encoder sharpens a picture that stopped moving over ~30 frames). After 1 s
still, it compares only every third frame.

`anyremote-bench --windows 6 --busy 1` against `--host` in its own process
(M6, loopback): six 1200×800 pt (2400×1600 px) windows, one scrolling, two
interleaved rounds; `ANYREMOTE_UNCHANGED_FRAMES=1` is the "before":

| | Scrolling window receive p50 / p95 | its fps | Encode p50 | Video, all windows | Host CPU |
|---|---|---|---|---|---|
| Every frame encoded | 24–27 / 34–37 ms | 54–55 | 17.4 ms | 54–88 Mbps | 16–18% |
| Unchanged frames dropped | 7.2–7.7 / 9–12 ms | 60–62 | 5.5 ms | 15–51 Mbps | 20–24% |

Each still window now sends nothing (it sent ~8 Mbps at the full frame
rate), and windows that do change are as fast as alone (1 scrolling: 7.6–7.8
ms either way; 3 scrolling: 6.7–7.5 ms, ~45 Mbps each). Comparing every
frame of five still windows cost 13% of a core before the every-third-frame
rule. A still window's first change reaches the viewer up to two frames
later.

## Full desktop between two Macs

Full desktop between two Macs (M4 Mac mini host running testufo, M6 viewer
on a 60 Hz 4K screen, wired LAN, RTT ~1 ms), 60 fps, no loss. "Behind the
host" is from the host showing a frame on its own screen to this Mac
showing it:

| Viewer | Host pixels | Encode | Decode → glass | Behind the host p50 / p95 | Stutters |
|---|---|---|---|---|---|
| Window (1618×910 pt) | 3236×1820 | 8.3 ms | 8.0 ms | 10.2 / 18.1 ms | 0.4/s |
| Full screen | 3840×2160 | 12.2 ms | 3.5 ms | 9.8 / 16.2 ms | 1.0/s |

Full screen skips WindowServer's composition (decode → glass 8 → 3.5 ms),
but dynamic resolution then makes the host's desktop the whole screen, and
the larger frame takes 4 ms longer to encode.

## Strips

Desktops go out as four horizontal strips, like Apple Screen Sharing's
four tiles: one capture, and each strip its own HEVC session and stream ID.
VideoToolbox's encode time follows the frame's pixel count, not how much
changed, so a full 4K frame cost 10–15 ms even for one typed letter. Only
strips that ScreenCaptureKit reports as changed are copied out (a GPU blit)
and encoded, and the strips of a full-screen change encode, travel and
decode overlapped. Every strip carries the host frame's display time and the
set of strips sent with it; the viewer shows a host frame once all of them
are decoded (or after 33 ms, or when a newer one starts), drawing every
strip's latest picture into one drawable, so a frame never shows half old.
Frames are dropped whole on the host: one host frame's strips are in the
encoders at a time, and newer captures wait as one frame with their dirty
rects merged. Each strip's encoder used to drop on its own (latest wins),
so under full-screen motion a frame's mask named strips that never came and
the viewer showed it next to an older strip, a visible tear between tiles
(in a test feeding captures faster than they encode, 30 of the frames).
The 10 ms wait was also too short for 4K full-screen motion.
Capture → decoded, no network (`anyremote-bench --tiles`, 3840×2160):

| Host | Workload | Whole frame p50 / p95 | 4 strips p50 / p95 |
|---|---|---|---|
| M6 | typing | 15.3 / 32.0 ms | 9.6 / 10.2 ms |
| M6 | full-screen motion | 14.6 / 18.5 ms | 11.3 / 13.9 ms |
| M4 | typing | 21.0 / 32.6 ms | 11.3 / 20.4 ms |
| M4 | full-screen motion | 15.1 / 16.7 ms | 14.0 / 15.1 ms |

Eight strips gave nothing more for full-screen motion. `ANYREMOTE_TILES=1`
on the host sends whole frames (any 2–8 sets the strip count).

Viewers with a decoder that works best with one HEVC session can request
one whole-desktop stream. The host shares encodes among viewers with the
same chroma format and strip count.

An Apple M6 on macOS 27.0.1 sustained 60 fps in an encoder-only probe.
One Main 4:2:0 session at 50 Mbps encoded a cycle of 30 IOSurface-backed
buffers with a moving text-like pattern. Two runs per size each warmed up
with 60 frames and encoded all 360 measured frames. Times below are from
VideoToolbox submission to encoded output.

| Whole-desktop buffer | p50 | p95 |
|---|---|---|
| 1200 × 2670 | 4.20–4.28 ms | 6.91–7.06 ms |
| 3840 × 2160 | 7.99–8.08 ms | 11.22–11.61 ms |

Both sizes fit the 16.67 ms frame interval on this host. The probe measures
one encoder under synthetic load. Capture, concurrent encoders, and slower
media engines can change the result.

## HEVC Main for viewers without RExt (M6, macOS 27.0.1)

AnyRemote Dev against a release `anyremote-bench --host` on loopback,
3840×2160 at the display's own resolution with four strips and a scrolling
940×700 pt synthetic window. `ANYREMOTE_HEVC_MAIN=1` requests Main. The runs
alternated RExt and Main twice, followed by one run with both viewers
connected. The numbers are medians of one-second host reports after
startup. Encode is per strip, from submission to encoder output.

| Desktop viewers | RExt 4:4:4 p50 / p95 | Main 4:2:0 p50 / p95 |
|---|---|---|
| One format at a time | 6.26–6.27 / 8.40–8.53 ms | 6.05–6.12 / 7.97–8.09 ms |
| Both formats | 9.38 / 14.05 ms | 8.43 / 13.02 ms |

Both viewers decoded at least 60 frames/s at the median, with median
per-second receive loss of zero. The second encode costs about 3 ms per
strip on the RExt stream at this load. Keeping one capture and encode per
format preserves text chroma for Mac viewers. Viewers requesting the same
format share that encode. The mixed result is one loopback run and depends
on how much of the desktop changes and what else uses the media engine.

An encoder-only probe fed patterned 1880×1400 pixel buffers at 60 fps and
40 Mbps. Each run measured 180 frames after warmup. Two interleaved runs
per configuration gave these ranges:

| Window-sized encoders | RExt 4:4:4 p50 / p95 | Main 4:2:0 p50 / p95 |
|---|---|---|
| One | 3.69–3.81 / 5.20–5.25 ms | 3.44–3.57 / 4.35–4.46 ms |
| Both | 4.47–5.31 / 6.18–6.41 ms | 4.07–5.27 / 6.27–6.58 ms |

`ffprobe` identified the probe's keyframes as RExt 8-bit 4:4:4 and Main
8-bit 4:2:0, both full range. The desktop run used the physical display,
with dynamic sizing and input injection disabled.

## Sound (M6, macOS 27, network loopback)

Full desktop, a steady tone, 12 one-second samples per run, median of the
samples; *transit* is host capture → arrival, *total* adds the jitter buffer
and the output device (3.7 ms).

| capture I/O buffer | transit | total |
|---|---|---|
| device default (512 frames) | 15.8–15.9 ms | 40–47 ms |
| 240 frames (chosen) | 10.3–10.4 ms | 33–45 ms |
| 128 frames | 11.5 ms | 41–44 ms |

- A frame waits for its whole I/O cycle and then for its 10 ms packet, so
  below 240 frames the packet dominates.
- The total swings with the jitter buffer's level at the moment of the
  sample (10–30 ms around a 30 ms target). A 20 ms target played without
  underruns on loopback (total ~30 ms); the buffer starts at 30 ms and
  shrinks toward 20 ms after 20 s without an underrun, to leave room for
  Wi-Fi at the start.
- 5% simulated loss (`ANYREMOTE_DROP=0.05`): 3–5 packets a second came back
  from the next packet's copy, about one a run was played as silence, no
  underruns.
- Core Audio runs a tap's device only while something it taps plays, so the
  host sends nothing while the shared apps are silent; the viewer counts
  such gaps as pauses, not underruns, so they don't grow its buffer.

## Microphone (M6, macOS 27, network loopback)

`anyremote-bench --microphone`: the viewer client sends a test tone with a
click at every whole second of the host clock; this process records the
AnyRemote Microphone like any app (an I/O proc on the device). Host and
viewer share the clock, so a click's arrival past its whole second is the
delay from captured on the viewer to recorded on the host: encode, network,
jitter buffer, the feed's I/O buffer (240 frames, 5 ms) and the
microphone's. Steady to 0.1 ms within a run.

| jitter buffer start | click delay |
|---|---|
| 30 ms (default, as for sound) | 43.3–43.6 ms |
| 20 ms (`ANYREMOTE_AUDIO_BUFFER_MS=20`) | 34.4 ms |

- The jitter buffer is most of it. It starts at 30 ms like the sound's and
  shrinks toward 20 ms after 20 s without an underrun.
- A real microphone adds its own input latency on the viewer, and AAC-ELD
  has a few milliseconds of algorithmic delay either way.
- The driver's two devices count samples from one anchor host time, so the
  feed and the microphone never drift apart; the viewer's and host's clocks
  do, and the jitter buffer absorbs that as it does for sound.

## Frame rates above 60 (M6, macOS 27)

`CGVirtualDisplayMode` takes any refresh rate; a display made at 120 or
144 Hz reports that mode and apps on it draw that often (a `CADisplayLink`
fires 120/143 times a second). `anyremote-bench --refresh-test 60,120,144
--synthetic 1200x800` (2400×1656 px window scrolling text, in-process
capture → encode → decode, no viewer on screen):

| Display | Decoded fps (median) | Encode p50 | Mbps |
|---|---|---|---|
| 60 Hz | 63 | 5.6 ms | 36–45 |
| 120 Hz | 119 | 5.2 ms | 31–63 |
| 144 Hz | 145 | 5.2 ms | 28–62 |

Some seconds dropped to ~83 fps; the window's own redraws dropped with them
(the drawing app fell behind, not the pipeline). The average bit rate stays
at the target, so each frame gets fewer bits at higher rates.

Through the real host and viewer in loopback (`--frame-rates 144,60,120`),
a change applies to the open window within a second, and the window then
redraws at the new rate. The viewer received more frames than the window
drew (60 Hz: ~82 fps, 120 Hz: ~160): ScreenCaptureKit also hands over a
window frame whenever something else on the screen changes (here the
viewer's own mirror window on the 60 Hz main display), and
`UnchangedFrameFilter` lets unchanged frames through while the window keeps
changing (its settle time). The capture interval of 1/(1.5 × rate) caps
them. A host whose screen is otherwise still sends about the refresh rate.

## Findings behind the settings

- `RealTime` is off and `PrioritizeEncodingSpeedOverQuality` on. In
  real-time mode VT runs the engine just fast enough for the expected rate,
  so a frame takes ~9–12 ms however small: a 3840×528 strip took 11.6 ms,
  as long as a whole 4K frame, and an idle M4 host took 22–35 ms per strip.
  Without it time follows the pixels (M6: strip 3.7 ms, four strips at once
  7.8 ms, 4K frame 8.7 ms), and the 4K frame decodes at 46.4 dB PSNR
  instead of 45.4 (with ~13% more bits than asked for). `RealTime` off
  without the speed priority encodes best (53.5 dB) but takes 14.5 ms.
  Capture → decoded with four strips (`anyremote-bench --tiles` vs
  `--realtime`): typing 16.2 → 9.8 ms, scrolling 13.2 → 8.7 ms,
  full-screen motion 16.0 → 10.3 ms.
- Keeping `RealTime` off also avoids the engine's slow state after quiet
  spells (Sill's "33 fps plateau"). A standalone probe with these session
  settings (444f, hardware, one frame in flight, latest wins) fed 60 fps of
  motion, then 2 fps / nothing / 1 fps for 3–4 s, then motion again (M6,
  macOS 27.0.1). With `RealTime` on at 3024×1964, a fresh session's 11.4 ms
  rose to 26 ms within 4 s and stayed there through every later motion
  phase: 39 fps of 60. With it off, every phase held its fresh time (7.1 ms
  at 3024×1964, 3.2 ms at 1800×1200 and at a 3840×528 strip, 60 fps).
  So the sparse frames `UnchangedFrameFilter` produces don't need sessions
  replaced, as long as `RealTime` stays off.
- In real-time mode, `kVTCompressionPropertyKey_ExpectedFrameRate` acts as a latency budget:
  VT clocks the encoder down until one frame takes ~1/rate. 60 → 120 halved
  encode time (1280×800: 16.8 → 8.6 ms). 240 gave nothing further.
- Removing `kVTDecodeFrame_1xRealTimePlayback` cut decode ~20%.
- Any color-tagging compression property (primaries, transfer, matrix) adds
  ~2.5 ms per 4K frame.
- `EnableLowLatencyRateControl` silently downgrades to 4:2:0. Don't use it.
- In full screen, any view over the video (the statistics overlay was an
  `NSTextField`) made the window server composite instead of showing the
  video directly each time it changed: one stutter a second (1.05/s → 0.10/s
  once the text was drawn into the video frames themselves).
- The mirror's window buttons, drawn over the windowed video, cost nothing
  measurable (synthetic 940×700 pt, four interleaved 25 s runs each: hitches
  2.08/s with vs 1.78/s without, run-to-run 1.53–2.33; total p50 20.8 vs
  20.9 ms). In full screen they are hidden until the pointer reaches them.
- While a window changes size (`--resize-stress`), the presented handler of
  every frame runs with `presentedTime` 0, yet window screenshots show the
  picture keeps moving: the frames reach the screen, only unconfirmed, so
  `present`/`total` stats pause meanwhile. Presenting with transactions from
  the render queue during a resize wedged presentation (`nextDrawable` timed
  out); presenting on the main thread changed nothing. A frame not
  confirmed within 250 ms no longer holds back the next one.
- `displaySyncEnabled = false` on the windowed layer: decode → glass 25 → 7 ms.
  `ANYREMOTE_DISPLAY_SYNC=1` restores vsync for comparison.
- ScreenCaptureKit's `minimumFrameInterval` at exactly the refresh period
  (1/60) drops frames whose timestamps arrive slightly early: only ~49 of
  ~58 drawn frames were delivered (35–50 fps). 1/90 delivers every one;
  1/120 also lets some duplicates through on window capture.
- ScreenCaptureKit stamps each frame with the time the host shows it, and
  hands it over before that: 9 ms on average, up to 15 ms. Frames carry that
  lead (`captureLeadMicros`), so latency counts from the handover while the
  stamps, exactly one refresh apart, still give the host's cadence.
- In real-time mode, 3236×1820 4:4:4 takes 9.7 ms on M6, 4:2:0 8.8 ms;
  `PrioritizeEncodingSpeedOverQuality`, `MaximizePowerEfficiency = false`
  and an expected rate of 240 change nothing there. Two parallel half-height sessions take 8.8 ms, four 8.9 ms: one
  encode engine, so tiles only overlap a little. Chips with two engines
  (Max) may differ.
- Frame pacing on the viewer (hold each frame until its host display time
  plus the 95th-percentile arrival, `ANYREMOTE_PACING=1`) added 5–6 ms and
  did not reliably cut stutters (windowed 0.41 → 0.61/s, full screen
  1.00 → 0.44/s), so frames are shown on arrival.
- Sparse updates (e.g. typing) were slow for the same reason (real-time
  mode): 800×600 took ~10 ms instead of ~4.5 ms.


## A link narrower than the stream (M6, macOS 27, loopback through dummynet)

The desktop (3840×2160, a synthetic 1400×900 animation on it, ~40 Mbps)
through a 15 Mbit/s pipe with a 1000 KB queue, the most dummynet takes
(~0.55 s), for 30 s, after 12 s unshaped; host before and after the
queuing-delay signal, one run each:

- The queue fills within the first second, so loss arrives in the same
  report as the delay and both builds behave alike: target 60 → 21 → 7 →
  6 Mbps (the floor) in three seconds.
- Before keyframes a viewer asks for were spaced, the stream then never
  recovered while the pipe was narrow: receive p50 ~540 ms, 40–90 frames
  lost and 4–11 keyframes a second, ~10 Mbps carried at a 6 Mbps target,
  for all 30 s. Each loss asked for a keyframe (at most every 100 ms), and
  a 4K keyframe overflows the queue by itself, which lost more. Unshaped
  again, the same target carried ~5 Mbps with no loss and receive p50 9 ms
  at once.
- With them spaced (`HEVCEncoder.requestRecoveryKeyframe`: twice the last
  one's crossing time at the current rate, at least 250 ms; now once, over
  all strips' keyframes, see "A strip stuck after loss"), the same run
  recovers 4 s after the pipe narrows: 4 keyframes in all, then no loss,
  receive p50 12–15 ms, and the target climbs back from 6 to 11 Mbps
  inside the 15 Mbit/s pipe. Interleaved with a host from before (one run
  each, same pipe): that one stayed at ~540 ms and ~60 lost frames a
  second for the whole 30 s.
- The queuing-delay signal is for slower onsets (deep Wi‑Fi or router
  buffers that fill over seconds); in these runs every congested report
  also had loss, so it never cut on its own.

## A strip stuck after loss (M6, macOS 27, network loopback, simulated loss)

### Viewer recovery and overlapping decodes (0.35.2)

A repeated fragment used to restart the 300 ms quiet period even when the
receiver already held that fragment. A repeated tail of a large partial
after 50 ms without new data now asks for a refresh under the existing
request rate limit. The partial can still finish. Two adjacent captures can
now gather concurrently, with the original 33 ms deadline for each. A ready
capture carries forward older dirty strips and goes straight to presentation.

Measured on the M6 with the Debug app, four HEVC strips, UDP loopback and a
3840×2160 virtual desktop scrolling a 1600×900 pt text window. The viewer
was full screen on the physical display. Each run lasted 20 s. Values are
medians of the viewer's one-second p50/p95 readings after the first three
reports, in ms. The clean-link comparison used two runs per version. The
0.1% random receive-loss comparison used one run per version.

| Receive loss | Capture → presented before | After | Hold before | After |
|---|---:|---:|---:|---:|
| None injected | 20.06 / 25.60 | 19.98 / 25.16 | 0.02 / 0.04 | 0.02 / 0.04 |
| 0.1% | 20.06 / 28.21 | 20.16 / 27.36 | 0.02 / 1.59 | 0.02 / 0.17 |

An exploratory run capturing the viewer's own full-screen display gave
21.36 / 28.60 ms before and 24.53 / 38.28 ms after. The picture and frame
rate varied with the captured viewer. The separate-display measurement above
keeps the workload independent of presentation.

### Earlier recovery measurements

A desktop strip sometimes stopped moving for a second or more while the
others went on. The host sends a strip only when it changes, and the viewer
learned of a loss only from the next frame of the same strip; a keyframe a
viewer asked for during the host's spacing was ignored, and asked for again
only when more of that strip arrived. So a strip that lost its last update,
or whose request was turned down, stayed stale until it next changed, and
the spacing, timed at one strip's quarter of the rate, ran four times long.

Measured: the desktop with a window that changes for 300 ms in every
second, `ANYREMOTE_DROP` on the viewer, 30 s runs interleaved with the
build before. For every strip frame the host sent, the time until the
viewer had decoded that strip at that capture time or newer (a temporary
trace; the tail is a strip left stale):

| Loss | Build | p95 | p99 | max | > 1 s |
|---|---|---|---|---|---|
| 0.1% | before | 27 ms | 1019 ms | 1556 ms | 64 frames |
| 0.1% | after | 1.2 ms | 33 ms | 390 ms | 0 |
| 0.5% | before | 2115 ms | 2908 ms | 3546 ms | 710 |
| 0.5% | after | 307 ms | 760 ms | 1028 ms | 3 |
| none | before | 1.2 ms | 1.3 ms | 2.2 ms | 0 |
| none | after | 1.2 ms | 1.4 ms | 2.9 ms | 0 |

Capture → shown without loss was unchanged (p50 27.5 / 27.9 ms), and fewer
host frames were shown without all their strips (0.1%: 264 → 168).

- The keyframe spacing decides most of it. Interleaved variants at 0.1% /
  0.5% loss (p99): twice the crossing time over all strips' keyframes
  32 / 2100 ms; each strip on its own at the stream's rate 463 / 995 ms,
  and its four strips together may send keyframes at twice the link's
  rate; once the crossing time over all strips' keyframes (`KeyframeLink`)
  12 / 962 ms. At 0.5% random loss every moving strip loses a frame
  several times a second, more recovery than any spacing that keeps
  keyframes within the link carries; only resending lost fragments (a
  protocol change) would do better there.
- One picture (a window) now waits once its keyframe's crossing time
  rather than twice: keyframes take at most the stream's rate again, which
  the 15 Mbit/s pipe above still carries at the 6 Mbps floor. Not
  re-measured through dummynet.
- The loss cut of the bit rate now applies once per round of reports: one
  loss seen by four strips cut it to a third at once.
