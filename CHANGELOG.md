# Changelog

## Unreleased

More accurate EQ at every sample rate, headroom and true-peak protection, a fair
way to compare presets, and easier preset editing. Measurements, methods and
limits are in [docs/baseline](docs/baseline/README.md).

**When you update from 2.3.0**, your current curve, saved presets and limiter stay
as they are. Two things can sound different: Auto preamp may be lower (see Fixed),
and built-in presets and newly added profiles differ slightly in the treble when
the device doesn't run at 48 kHz. You can go back to 2.3.0 and keep your settings:
Adaptive headroom becomes Auto, True Peak becomes the plain limiter, and filters
use their native design.

### Added
- **Headroom modes** in the Pre row. *Auto* works as before, *Manual* is your
  own setting, and the new *Adaptive* plays at full level and turns down only
  when the music would clip. It then stays there until you change the preset or
  press Reset Adaptive Trim, so loud passages never pump.
- **Headroom settings** behind the gear in the Pre row: extra margin, the chain's
  highest boost, and the peak level reached before the limiter.
- **Output protection can be turned off.** Without the limiter there is no added
  latency, and neutral settings pass samples through unchanged. Peaks over full
  scale are then cut off. Protection stays on by default.
- **48 kHz reference design.** Filters normally change shape slightly with the
  device's sample rate, by up to 0.65 dB for a typical 15-band headphone profile
  and over 4 dB for a strong 16 kHz band. "Like at 48 kHz" keeps the 48 kHz curve
  at every rate, to within 0.01 dB for those profiles. It is the default for new
  installs, built-in presets, AutoEQ profiles and imported files. Your current
  curve and saved presets keep their native filters. The choice is stored with
  presets and written to exported files as a comment.
- **True Peak output protection.** The normal limiter only sees samples,
  while the signal between them can peak higher: by 2.4 dB on a 12 kHz test tone
  and over 5 dB on very loud noise. True Peak keeps those peaks under a ceiling
  too (−1 dBTP, adjustable), with the same 5 ms of latency and a little more
  processing. It is the default for new installs; after an update you keep the
  limiter until you change it. Its readings are estimates, not a certified
  measurement.
- **Compare window** for two presets, or the current EQ and no EQ. Both sides are
  aligned in time and matched in loudness, so the louder one has no advantage.
  In tests with noise, differences of up to 3.7 dB came down to 0.05 dB or less.
  ⌘B switches sides, and Keep makes the one you hear your current EQ.
- The headroom settings show the added latency.
- Saving suggests the name of your current preset, and keeping it updates that
  preset instead of adding a second one. Built-in presets are never replaced.
- The band list is sorted by frequency, also for presets with bands in another
  order. A band you are editing moves to its new place when you pause.
- LIM and CLIP indicators beside the level meter, and a warning when a manual
  preamp is too high for the curve.

### Fixed
- **Auto preamp now covers everything that can raise the level**: GraphicEQ and
  impulse responses, crossfeed, separate Left/Right and Mid/Side curves, very
  narrow bands and boost below 20 Hz. It can therefore be lower than before: by
  about 0.5 dB for a typical headphone profile with a low shelf, 1.5 dB more with
  crossfeed, and by an impulse response's full gain.
- **EQ applied at the wrong frequencies when the output device wasn't
  running at the rate the tap reports** (typically 48 kHz). Filters were
  designed for the tap's reported rate while audio ran at the device's: at
  96 kHz a 3 kHz band landed near 6 kHz, at 44.1 kHz near 2.75 kHz. The
  engine now designs every stage for the aggregate device's actual rate.
- Auto-preamp is computed after the engine rate is known, not from the
  previous session's rate.
- Imported impulse responses are converted from the original file whenever
  the engine rate changes, and keep their gain (resampling used to change
  the level by the rate ratio, e.g. +0.7 dB for a 44.1 kHz IR at 48 kHz).
- Long impulse responses no longer overload playback at high sample rates.
  The convolver now uses vectorized real FFTs: a 0.5 s stereo IR at 192 kHz
  typically takes about 2% of the available time instead of about 160%. GraphicEQ is
  cheaper too. Latency is unchanged.
- Live EQ edits are now really smoothed. They were meant to be, but the filter
  switched almost completely within one sample, which put a kink in the
  waveform on bass edits. Volume, balance, preamp and per-app gain changes
  glide over the same 20 ms.
- Impulse responses recorded at another rate than the device's keep their
  treble and level. Conversion used to lose about 7 dB at 20 kHz (44.1 kHz IR
  at 48 kHz), and up to 4 dB overall for responses that start abruptly.
- Long impulse responses are no longer cut shorter at high sample rates without
  notice. Up to 3 seconds are used at every rate, and ParaEQ says so if it has
  to cut a longer one.
- Very large audio buffers (over 4096 frames) are processed completely instead
  of being cut off.
- A single invalid (NaN or infinite) sample from an app no longer silences
  the EQ until restart.
- Meters and spectrum no longer keep running after the panel has been opened
  once and closed again. They now stop whenever no ParaEQ window can be seen
  (closed, minimized, hidden or fully covered) and resume when one appears.
- The audio callback no longer allocates memory the first time it runs.
- Output devices that also have inputs, such as USB interfaces and headsets: the
  device's microphone or line input was processed instead of the system's audio.
- Presets: saving one in L/R or Mid/Side mode no longer overwrites the other
  channel's curve, the panel and the pop-out window no longer lose each other's
  presets, and choosing a band layout no longer falls back to 10 bands.
- A band added with ＋ is now selected, as intended.
- The selected preset is remembered. After a relaunch the menu used to say Flat,
  whatever curve was loaded, and the panel and pop-out could disagree.
- A preset pinned to a device is also applied when ParaEQ resumes by itself after
  login, and undo no longer skips back past it.
- AutoEQ downloads work for headphones with spaces in their path.
- Imported filters without a Q get Equalizer APO's defaults instead of 1.41.
- Volume 0 is remembered instead of coming back as 100%.
- Leaving bypass no longer plays leftovers of earlier audio.
- Impulse responses with unusual sample rates load without a long pause.

### Changed
- The parametric EQ, preamp, balance, volume and app mixer now work in double
  precision. Low bands at high sample rates were off by up to 0.3 dB for a
  typical headphone profile at 192 kHz, and by several dB for very narrow
  bass bands; they now match the response graph.
- Convolution, crossfeed and the limiter work in double precision too, so
  32-bit audio is left only at the input and the output.
- Impulse response files with invalid samples are refused.
- For developers: a small C target, `CAtomics`, provides two atomic operations, as
  Swift's own need macOS 15. There are still no external dependencies.

## 2.3.0 — 2026-07-09

### Changed
- **Balance calibration is now hands-free**: measurements start
  automatically once the seal is stable — no more clicking Measure while
  holding an earcup against the mic. After each take, a beep and a
  5-second re-seat pause separate the trials; the run flows L, L, L,
  R, R, R on its own — one ear-swap per run.

## 2.2.0 — 2026-07-08

### Added
- **Mic-based headphone balance calibration** (ear icon next to the Bal
  slider, opens its own window): plays an 8-tone test signal (500 Hz–4 kHz)
  per channel while each earcup is held against the Mac's microphone and
  compares the ears by Goertzel detection at the exact tone frequencies
  with ambient power subtraction — broadband room/fan noise barely
  registers (validated: level recovered within 0.5 dB under noise 10 dB
  louder than the stimulus). Differential design cancels the uncalibrated
  mic from the L/R comparison; one click applies the compensating balance.
  Accuracy machinery: a live seal gate (Measure arms only once the tone
  level is stable, standardizing coupling per take), three re-seated trials
  per ear interleaved L,R,L,R,L,R (slow drift cancels between sides), all
  microphone-array channels averaged (spatial robustness), per-tone medians
  across 0.5 s blocks and across trials, and the final delta as the median
  of per-tone L−R differences (a seating-killed tone can't skew it).
  Seating-to-seating spread is reported; big deltas suggest the cable-swap
  diagnostic. Includes ambient SNR gate per trial.
- **Engine start watchdog**: rapid relaunches could produce an aggregate
  that never delivers IO callbacks (silent output); the engine now detects
  this within 5 s and restarts itself once.
- **Editable balance readout**: type `0`/`C` for exact center or `L20`/`R20`
  to set balance numerically (landing on exact center by slider was hard).
- **Sponsor link** in the footer and README (ParaEQ stays free and open
  source; sponsorship is optional).
- **App Mixer: per-application volume and mute** — a collapsible menu-bar
  panel section (collapsed by default) lists apps currently playing audio
  plus any you've adjusted; each row gets a −60…+6 dB volume slider (below
  ~−59.5 dB shows −∞) and a mute toggle, with adjusted-but-silent apps
  pinned (✕ to reset) so settings survive the app going quiet or quitting.
  Under the hood: each adjusted app gets its own process tap excluded from
  the global tap, all taps sharing one private aggregate; membership changes
  (an app newly adjusted, or returned to neutral after a 30 s grace period)
  restart the engine (~50 ms gap, hardware-verified as the only safe path),
  while slider/mute changes on an already-adjusted app write straight into
  a preallocated gain slot with no restart and no gap. Capped at 16
  simultaneously adjusted apps; per-app settings persist across relaunch.

### Fixed
- **Panel render performance**: the spectrum/meter updates (30 fps)
  invalidated the entire panel every tick — SwiftUI re-diffed all band rows
  and AppKit re-ran full window layout, plus a blocking launchd XPC call
  (Start-at-Login status) and a CoreAudio device enumeration ran per frame
  in view bodies. Level/spectrum reads now live in leaf views only, the
  device list and login-item status are cached and event-refreshed, and the
  graph is layered so curve math redraws only on band edits. Panel-open CPU
  dropped from ~47% to ~6%; the intermittent worsening over time (slow XPC
  round-trips) is gone.
- **Live EQ edits silently doing nothing**: a `vDSP_biquadm_SetTargetsDouble`
  argument-order bug (counts passed in the offset slots) meant band edits
  and same-layout preset switches updated zero coefficient sections in the
  running audio — the UI and graph updated correctly, but the sound didn't
  change until a full chain rebuild (e.g. a band-count change) happened to
  occur. Fixed by correcting the argument order.

### Release hardening
- Input validation for imported and downloaded preset files.
- Release signing entitlements for notarized distribution.
- Docs: privacy statement, uninstall instructions, FAQ (latency, CPU,
  permissions), listening-safety notes.

## 2.1.0 — 2026-07-05

Workflow and visualization release (inspired by a feature review against
[iQualize](https://github.com/dariuscorvus/iqualize)).

### Added
- **Real-time spectrum analyzer**: pre-EQ (cyan) and post-EQ (orange)
  spectra rendered live behind the response curve. 2048-point Hann-windowed
  FFT of a lock-free ring-buffer capture, 30 fps, peak-picked log binning,
  3 dB/frame release smoothing. Toggle with the waveform button; the
  preference persists.
- **Undo/redo** (⌘Z/⇧⌘Z + toolbar buttons) covering bands, both channel
  sets, and preamp. Slider/drag gestures coalesce into single undo steps.
- **Keyboard editing**: Tab/⇧Tab cycles band selection (highlighted in list
  and graph), ↑/↓ nudges gain ±0.5 dB, ←/→ moves frequency by a semitone
  (⇧ = fine steps), ⌘B toggles bypass.
- **Graph gain range**: ±6/12/18/24 dB or Auto (fits the current curve).
- **Q ↔ bandwidth-in-octaves display toggle** (click the Q label).
- **Smarter add-band**: ＋ now inserts the new band centered in the largest
  log-frequency gap, Q matched to the gap width.
- **Edited-preset indicator**: an orange dot marks when the curve has
  diverged from the selected preset.
- Four new built-in presets: Loudness, Podcast, Electronic, Rock.
- **?** button opening the user guide.
- **Pop-out window**: the window icon in the header opens the full UI in a
  resizable window (graph height scales); shares the engine with the panel,
  and keyboard handling is scoped per window.
- 15 new unit tests (spectrum calibration, undo history coalescing,
  bandwidth conversion round-trip, suggested-band placement, auto range).

### Changed
- Pre-EQ audio is now staged raw and preamp applied as a separate pass
  (needed for the pre-EQ spectrum; no audible change).
- Window grew 26 pt taller for the graph toolbar.
- Preset hotkey (⌘⌃1–9) order shifts where the new built-ins appear.

## 2.0.0 — 2026-07-05

Complete architecture and feature overhaul.

### Engine
- **Replaced the BlackHole virtual-driver architecture with Core Audio process taps** (macOS 14.4+ API): a global tap with `.mutedWhenTapped` feeds a private aggregate device; one IOProc captures, processes, and outputs. No driver install, no default-device hijacking, crash-safe.
- **Replaced Apple's NBandEQ with a native vDSP biquad engine** (`vDSP_biquadm`, RBJ Audio-EQ-Cookbook coefficients, per-sample coefficient ramping for glitch-free edits). The response graph now shows the exact coefficients the audio path runs, at the real sample rate.
- **Lookahead limiter** (5 ms lookahead, sliding-window-minimum attack, 60 ms release) replaces the hard clipper.
- **GraphicEQ**: variable-node curves rendered as 16384-tap minimum-phase FIRs (cepstral method).
- **Convolution**: streaming partitioned FFT convolver; IR files load with automatic resampling.
- **Per-channel processing**: independent Left/Right or Mid/Side band sets; stereo balance; Chu Moy / Jan Meier crossfeed.

### Features
- 5/10/15/31-band layouts plus free add/remove of bands
- Butterworth 6/24 dB-oct and Linkwitz-Riley 12/24 dB-oct crossover filter types
- A/B bypass, drag-to-edit response graph, global preset hotkeys (⌘⌃1–9)
- Device auto-profiles (pin a preset to an output device)
- AutoEQ online database browser
- Equalizer APO import (Parametric + GraphicEQ formats) **and export** (round-trip tested)
- Auto-resume on launch, Start-at-Login, device hot-plug handling, diagnostics log
- Hover help everywhere: instant hint bar + native tooltips (500 ms delay) on every control

### Infrastructure
- 37-test DSP/parser suite (`swift test`)
- Stable local codesigning identity support in `build.sh` (keeps the TCC grant across rebuilds)

## 1.0.0 — 2026-02

Initial release: 10-band parametric EQ over a BlackHole loopback capture with dual AUHAL units, NBandEQ processing, presets, AutoEQ import, peak meter, auto-preamp.
