# ParaEQ Architecture

## Signal flow

```
System audio (all apps except ParaEQ)
  → global Core Audio process tap        (.mutedWhenTapped, own PID excluded)
  → private aggregate device              (real output device = main sub-device,
                                           tap in the tap list, drift compensation)
  → single IOProc on a dedicated queue:
      1. stage tap input as planar L/R    (interleaved or planar handled;
                                           Float64 from here to step 5)
         → pre-EQ spectrum ring write     (mono mix, lock-free)
         → × preamp
         [bypass? preamp and step 2 run unheard]
      2. [Mid/Side encode]
         vDSP_biquadmD cascade chain      (per-channel coefficient sets)
         [Mid/Side decode]
         FIR stage                        (GraphicEQ min-phase FIR or loaded IR,
                                           partitioned FFT convolver)
         crossfeed                        (low-passed opposite-channel bleed)
         [adaptive trim]                  (adaptive headroom mode only)
         [A/B comparison]                 (only while comparing: renders the other
                                           side, aligns, matches and crossfades)
      3. balance + volume
         [balance calibration: replace with multitone stimulus on one
          channel — after balance/volume so settings can't skew the
          per-ear measurement]
      4. [output protection]              (sample-peak or true-peak limiter, 5 ms,
                                           linked stereo; absent when off)
         → post-EQ spectrum ring write
      5. write Float32 device buffers     (NaN → 0, clamp to ±1, count clamped
                                           samples), track levels
```

All of this is `RenderChain`, which the offline tests run too; the IOProc only
passes the levels on (`RenderChain.Levels`). Callbacks longer than 4096 frames are
processed in slices.
Float32 exists only in the device buffers: the engine checks the aggregate's
stream formats and refuses to start if one is anything else.

Settings reach the IO thread through a lock-free `Mailbox`: the main thread
posts a complete set (`RenderChain.Controls`, or the EQ's coefficients) and the
next callback picks it up whole. Gains and coefficients then move to their new
values over 20 ms, so edits don't click.

Key point: the tap arrives as IOProc *input* on the same callback that writes the
device *output* — there is no ring buffer, no second audio unit, and the system
default device is never modified. A crash cannot leave the machine silent.

### Headroom and protection

These are separate choices. Headroom is about making room for the EQ's boosts;
protection is about what happens to peaks that are too high anyway.

- **Estimate** (`Headroom.peakGainDB`): the largest gain of the preamp-less tonal
  stages at any frequency, with both inputs at full scale in whatever phases add
  up worst and taking the louder output (the ∞-norm of the 2×2 transfer matrix).
  It covers both band sets, M/S, FIR and crossfeed, from 0 Hz to Nyquist, with
  extra points around every band. FIR peaks come from an FFT of at least 4× the
  length, keeping the highest bin near each grid point. It agrees with the real
  chain's impulse responses to 0.1 dB. It is a bound for sines, not for any
  waveform: music can peak somewhat higher. Volume, balance and app gain are not
  part of it.
- **Auto** subtracts that estimate plus the margin before the EQ. **Manual** warns
  if the estimate exceeds the preamp.
- **Adaptive** (`AdaptiveTrim`) leaves the preamp at 0 and watches the peak after
  crossfeed. Over the ceiling (limiter ceiling less margin) it steps down in
  0.5 dB steps, ramped over 100 ms, and holds. It never recovers by itself, as
  that would pump; a preset change or the user resets it. It survives engine
  restarts through `heldTrim`. A reset takes 20 ms like the preamp, which may be
  taking over the held gain. The protection covers the peaks during the ramp.
- **Bypass** (A/B) leaves out the preamp, every tonal stage and the trim. Volume,
  balance and protection stay. The stages keep running on a copy nobody hears, or
  their memory would play old audio afterwards. It is not loudness-matched, and with an FIR stage
  the bypassed sound comes 512 samples earlier. The comparison below solves both.
- **Transparent mode** is protection off. With flat bands, no FIR or crossfeed,
  preamp 0, full volume and centred balance, output samples equal input samples
  with no delay (`testNeutralPathWithoutProtectionIsBitExact`). That is a
  statement about `RenderChain` only: Core Audio still converts formats and rates
  around it. The clamp in step 5 is a last resort, not a limiter.

The plain limiter works on samples. Peaks between samples can still exceed full
scale. **True peak** protection (`TruePeakLimiter`, the default) limits those too:

- `TruePeakEstimator` interpolates 4× with a 96-tap Kaiser-windowed sinc and puts
  a parabola through each crest. For sines it is within 0.035 dB up to 0.49 × the
  sample rate. It is an estimate, not a BS.1770 meter; don't call it one.
- The ceiling is −1 dBTP by default, adjustable from −6 to 0.
- An abrupt gain change would create new peaks between samples. So the lowest gain
  needed is held over a window, released exponentially, then smoothed by two moving
  averages that together span the hold: the smoothed gain has arrived when the peak
  does. The averages are integers, so gain is exactly 1 below the ceiling.
- Overshoot: at most 0.03 dB on every test signal at 44.1–384 kHz against an
  independent 16× reference (±64 samples), and 0.01 dB against a sharper one (±256)
  for signals below 0.44 × the sample rate. Full-band white noise, impulses and
  square waves have energy right at Nyquist, where the answer depends on the
  reconstruction filter: there the sharper reference reads up to 0.34 dB over.
- Latency equals the plain limiter's from 44.1 kHz up. It costs about 28 µs more
  per 512-frame callback.
- `Levels.truePeakIn/truePeakOut` are measured in this mode only.

### A/B comparison

`Comparison` plays two sides in turn: the live tonal stages, a preset with its own
`TonalStages`, or the untouched input. It sits before volume and protection, so both
sides share those. Without one, `RenderChain` does no extra work.

- **Alignment:** the side with less latency is delayed by the difference, so
  switching between an FIR and a parametric curve doesn't jump in time.
- **Starting and ending:** new stages run silently first, then crossfade in. When
  ended, it fades back to the live stages. Replacing one queues the next until the
  current one has faded out.
- **Matching** (`LoudnessMatcher`): both sides are K-weighted and their energy is
  averaged in 0.1 s steps, evenly for 20 s and then with that time constant. Near
  silence is skipped. It counts as matched after 3 s of signal. It only ever turns the
  louder side down, by at most 24 dB. This is a level match, not a LUFS measurement.
- **Residual:** at most 0.05 dB K-weighted between three pairs of built-in and
  headphone curves on two kinds of noise, from up to 3.7 dB unmatched. That says
  the two are equally loud by this measure, not to every listener.
- **Lifetime:** the main thread owns each `Comparison`. The render thread sees an
  unmanaged handle and sets a flag once it has let go; the main thread then frees it.
- **Cost:** about one extra set of tonal stages (15 bands: 36 instead of 18 µs per
  callback) while it runs.
- Nothing is saved except through **Keep**, which makes the side you hear the
  current EQ as one undoable edit. Saved presets are never changed.

### Reference-rate filter design

RBJ formulas squeeze the response near Nyquist, so the same band differs between
rates. `FilterDesign` pairs the running rate with an optional reference rate. When
they differ, `ReferenceFit` replaces each section by one biquad fitted
(Levenberg–Marquardt on dB error, from the native design) to its response at the
reference rate, 10 Hz to 20 kHz. Things to know before changing it:

- One section stays one section, so cost and live gliding are unchanged.
- It searches in the bilinear s-plane with positive pole parameters, which makes
  every candidate stable, and non-negative numerators, which keeps it minimum
  phase, so the phase follows too (within 1° up to 10 kHz).
- Zeros that define the filter are pinned (0 Hz for high and band pass, the notch
  frequency for band stop).
- A fit that is unstable, worse than native, or boosts more than 3 dB over its
  audible peak above the audible range is dropped for the native section. The
  settings popover and log report such fallbacks.
- Hard cases: band-pass skirts stay up to 6 dB off, 40 dB down. Strong cuts at
  20 kHz fall back. An 8 kHz low pass is up to 1.2 dB off in its stop band.
  See [baseline/phase-3.md](baseline/phase-3.md).
- Fits are cached behind a lock. Main thread only, never the IO thread.

The graph, headroom estimate and engine all take their coefficients from the
same `FilterDesign`. Presets carry `reference: {version, sampleRate}`; one that is
missing means native, and one this version doesn't know plays natively and is
logged. Only 48 kHz is offered.

### Defaults and upgrades

New installs get auto headroom, true-peak protection and the 48 kHz design. Built-in
presets carry that reference, and `AutoEQParser` assumes it for files that don't say.
Native exports therefore say `native`, or they would come back changed.

`paraeq.bands` without `paraeq.outputProtection` or `paraeq.referenceRate` means
settings from 2.3: those keep the limiter, and native filters unless the curve is
the flat preset, which is the same in both designs. Custom presets without
`reference` always play natively.

### Rolling back to 2.3

`paraeq.autoPreamp` and `paraeq.preamp` are still written, so an older version
finds usable settings: adaptive becomes auto. It ignores the other new keys and a
preset's `reference`, so protection is back on and filters are native. To go back
only to the behaviour before true peak, choose Limiter; the ceiling
(`paraeq.truePeakCeiling`) is then unused.

### App Mixer (exception taps)

Per-app volume/mute is layered onto the same aggregate rather than a parallel
pipeline. Each app the user adjusts (an "exception") gets its **own** process
tap (`.mutedWhenTapped`, `stereoMixdownOfProcesses: [pid]`) and is excluded
from the global tap's process list; the global tap and every exception tap all
live in the **one** private aggregate, so there is still a single IOProc.
Hardware-verified with a standalone spike (`Prototypes/MultiTapSpike`): each tap arrives as its own
interleaved-stereo input buffer on the IOProc callback, in tap-list order with
the global tap first.

`InputStaging` (`Sources/InputStaging.swift`) sums the global pair plus each
active exception buffer, each multiplied by one of **16 preallocated gain
slots**, into the stage buffers the existing DSP chain already reads from —
so the M/S → biquad → FIR → crossfeed → balance/volume → limiter chain is
unaware App Mixer exists.

Two different update paths, deliberately:

- **Exception-set changes** (an app newly adjusted, or returned to neutral
  after its 30 s grace period) change which taps exist, so they go through a
  full **engine restart** — tear down and rebuild the aggregate/taps. This is
  the only path verified not to corrupt tap/aggregate state (see gotcha 1
  below); it costs a ~50 ms audio gap.
- **Gain-only changes** (slider drag, mute toggle) on an already-adjusted app
  change only that app's gain slot in `RenderChain.Controls` — no restart, no
  gap.

A 30 s grace period after an app returns to neutral (0 dB, unmuted) delays
the teardown restart, so quick back-and-forth adjustments don't thrash the
aggregate. The exception set is capped at 16; if creating a given app's
exception tap fails, that app's exception is dropped and the rest of the
engine (global tap, other exceptions) keeps running unaffected.

## Files

| File | Role |
|---|---|
| `Sources/AudioEngine.swift` | Tap/aggregate/IOProc lifecycle, device-change handling, persistence |
| `Sources/BiquadEQ.swift` | RBJ coefficients, crossover cascades, Float64 `vDSP_biquadmD` wrapper with gliding live edits |
| `Sources/RenderChain.swift` | The whole per-callback DSP chain, its controls, and click-free gain ramps (`GainRamp`) |
| `Sources/TonalStages.swift` | The stages that shape the sound (preamp to adaptive trim), one set per version being played |
| `Sources/Comparison.swift` | A/B comparison: alignment, crossfades, loudness matching (`LoudnessMatcher`, `KWeighting`) |
| `Sources/Mailbox.swift` | Lock-free latest-value handoff from the main thread to the IO thread |
| `CAtomics/` | The two C atomics `Mailbox` needs (Swift's own need macOS 15) |
| `Sources/Limiter.swift` | Sample-peak lookahead limiter (sliding-window minimum + exponential release) |
| `Sources/TruePeak.swift` | True-peak estimator and the true-peak limiter (default) |
| `Sources/Convolution.swift` | Min-phase FIR design (cepstral) + streaming partitioned convolver |
| `Sources/Crossfeed.swift` | Channel modes, crossfeed processor |
| `Sources/IRLoader.swift` | IR file decoding, and gain-preserving conversion to the engine rate |
| `Sources/FilterDesign.swift` | Which coefficients a band gets: native, or fitted to a reference rate (`ReferenceFit`) |
| `Sources/Headroom.swift` | Headroom modes, output protection, whole-chain gain estimate, adaptive trim |
| `Sources/FrequencyResponse.swift` | Graph math (same coefficients as audio) |
| `Sources/Spectrum.swift` | Lock-free spectrum capture rings + Hann/FFT analysis (`SpectrumTap`) |
| `Sources/MeterState.swift` | Which windows are visible (`VisibleHosts`) and the always-running meters (`PeakMeter`, `GainMeter`) |
| `Sources/EditHistory.swift` | Generic undo/redo stack with gesture coalescing |
| `Sources/BandUtils.swift` | Q↔octave conversion, suggested-band placement, graph auto-range, balance text entry (`BalanceEntry`) |
| `Sources/AutoEQParser.swift` | Equalizer APO Parametric/GraphicEQ import + export |
| `Sources/HotkeyManager.swift` | Carbon global hotkeys (no Accessibility permission needed) |
| `Sources/MeasurementSignal.swift` | Calibration stimuli: `MultiTone` (8 tones, unit RMS, realtime-safe) + `PinkNoise` |
| `Sources/BalanceCalibration.swift` | Goertzel tone detection, robust per-tone/block/trial statistics, balance recommendation |
| `Sources/MicCapture.swift` | Raw-HAL microphone input IOProc (mic-array mix-down) + `MonoRing` |
| `Sources/BalanceWizardView.swift` | Calibration wizard: seal gate, interleaved 3-trials-per-ear state machine, window UI |
| `Sources/AppMixer.swift` | App Mixer policy: per-app gain/mute settings, exceptions, grace period, 16-slot cap, persistence |
| `Sources/AppAudioDirectory.swift` | HAL process discovery — enumerates apps currently registering audio output, grouped by app |
| `Sources/InputStaging.swift` | Sums global + per-exception tap buffers × gain slots into the DSP chain's stage buffers |
| `Sources/AppMixerView.swift` | Collapsible per-app volume/mute panel section |
| `Sources/EQView.swift`, `FrequencyResponseView.swift`, `AutoEQPickerView.swift`, `LevelMeterView.swift`, `HeadroomSettingsView.swift`, `ComparisonView.swift` | SwiftUI menu-bar UI |
| `Prototypes/TapProto/` | Minimal standalone tap validation prototype (kept as reference) |

## Hard-won platform gotchas

These cost real debugging time; do not regress them.

1. **HAL listener deadlock.** Property listeners registered on the main queue +
   engine teardown on the main thread deadlock: `AudioDeviceDestroyIOProcID`
   messages coreaudiod synchronously while coreaudiod waits to deliver a
   notification to our blocked main queue. Listeners live on a dedicated
   `listenerQueue` the engine never blocks.
2. **Self-triggered restarts.** Creating/destroying our own aggregate fires
   `kAudioHardwarePropertyDevices`. Only restart when the *effective output
   UID* actually changed.
3. **App Nap.** A windowless menu-bar app gets napped: main-thread timers stop
   while HAL IO continues. Hold `ProcessInfo.beginActivity(.userInitiated,
   .latencyCritical)` while running.
4. **TCC + signing.** The System Audio Recording grant is keyed to the signing
   identity. Ad-hoc signing = new hash every rebuild = permission re-prompt.
   `build.sh` uses the "ParaEQ Dev Signing" keychain identity when present.
5. **macOS 26:** `AudioDeviceCreateIOProcIDWithBlock` requires a non-nil
   dispatch queue (nil silently registers nothing).
6. **Aggregate shape.** The real output device must be the aggregate's main
   sub-device with the tap in `kAudioAggregateDeviceTapListKey`; a tap-only
   aggregate silently produces zeros. If the output device has inputs of its own,
   their streams come before the taps (seen on macOS 27.3 with a microphone as a
   second sub-device; `kAudioSubDeviceInputChannelsKey: 0` does not remove them),
   so `InputStaging` counts the taps from the end. Never touch `CATapDescription.isExclusive`
   after init (it inverts include/exclude semantics).
7. **Realtime hygiene.** No allocation on the IO thread: preallocated staging
   buffers, element-wise writes into convolver history (array assignment would
   COW-allocate), and a `Mailbox` for everything the main thread changes.
   `testRenderingNeverAllocates` checks this, in release builds only. Swift can
   also allocate type metadata the first time generic code runs: `for buf in` over
   an `UnsafeMutableAudioBufferListPointer` did, in the first callback. Loop by
   index. Such one-time allocations only show when the test runs alone.
8. **Stalled aggregate after rapid create/destroy.** Quitting and relaunching
   within seconds (or many tap/aggregate cycles in one coreaudiod session —
   e.g. repeated dev deploys) can yield a start where everything reports
   success ("Running" logged, `AudioDeviceStart` = noErr) but the IOProc is
   never invoked: `callbacks=0`, total silence. Observed 2026-07-07; even an
   immediate in-process restart stayed dead, while relaunching after ~45 s
   recovered. The engine runs a 5 s start watchdog (`scheduleStartWatchdog`)
   that restarts once and then surfaces an error; when developing, leave a
   pause between deploy cycles. Nuance observed 2026-07-08: after churn the
   stall can be a *slow start* rather than a dead one — callbacks arrived
   seconds after the watchdog's "giving up" log line, and a quit → ~50 s
   wait → relaunch cycle also produced one watchdog restart before a start
   that then took a further ~5 s to deliver its first callback. Treat
   "giving up" as "check the next status lines", not as a verdict.
9. **UI observation isolation.** Any `@Observable` engine property mutated by
   the 30 fps meter timer (peaks, spectrum) must be read only in small leaf
   views, never in `EQView`'s body — a body-level read re-diffs the whole
   panel and re-runs AppKit layout 30×/s (~47% CPU). Same family: no blocking
   calls (SMAppService XPC, HAL device enumeration) in any view body.
10. **Tap create/destroy churn degrades coreaudiod short of a full wedge.**
    Heavy cycling of tap/aggregate creation (e.g. rapid App Mixer exception
    add/remove during development) can leave coreaudiod in a state where
    freshly created aggregates stall (`callbacks=0`) *and* `.mutedWhenTapped`
    stops muting the tapped process (audible double audio — the original app
    output plus the processed copy). `sudo killall coreaudiod` recovers this;
    a full wedge still needs a reboot. Design consequence: reconfigure taps
    only on explicit user action (the App Mixer exception design), never on
    app-lifecycle churn (app launch/quit alone must not create/destroy taps).
11. **TCC attribution requires a recognized GUI launch.** A binary capturing
    system audio must be launched by a recognized GUI process (e.g.
    double-clicked or opened via Terminal.app) — a headless/CLI-subprocess
    launch captures **silence with zero errors**: taps create fine, callbacks
    flow, buffers are all-zero. If live verification shows callbacks
    incrementing but everything's silent, check how the process was launched
    before suspecting the DSP chain.
12. **SIGTERM skips the "user stopped" persistence path correctly, but
    `killall` in scripts is still wrong for deploy cycles.** The app's normal
    termination path (used for both SIGTERM and menu Quit) persists
    `paraeq.wasRunning=0`, so the next launch won't auto-resume processing —
    by design, but easy to mistake for a bug when scripting relaunches. Use
    an AppleScript `quit` (or the Quit menu item) for deploy cycles so the
    persisted running-state matches what a real user would see.
13. **`vDSP_biquadm_SetTargets*` argument order.** The signature is
    `(start_section, start_channel, n_sections, n_channels)` — passing counts
    in the offset slots compiles and runs with no error but silently updates
    zero sections. This shipped 2026-07-05 and made every live EQ edit (band
    drag, same-layout preset switch) a no-op in the running audio, even
    though the UI and coefficient math were correct; only full chain rebuilds
    (e.g. changing band count) picked up new coefficients. Fixed on `main` at
    `0d664eb`. Any future direct use of these functions needs a test that changes one coefficient live
    and asserts the *audio output* changed, not just that the call returned
    `noErr`.
14. **Debounced work + a high-frequency cancel path = silently dropped work.**
    The App Mixer's membership-change restart is debounced 0.4 s; the gain-only
    write path originally *cancelled* the pending item. A slider drag emits one
    membership tick followed by a burst of gain-only ticks — each cancelled the
    pending restart, leaving it permanently dead (engine "desired" two
    exceptions but had zero taps; the mixer was silently non-functional).
    Pattern to check whenever pairing a debounce with a fast sibling path:
    can the fast path fire between schedule and deadline, and if so must it
    leave the pending item alone (usual answer: yes)? No unit test covers this
    HAL path — verify live via the log (`scheduling restart` must be followed
    by `restarting for exception set change` within ~0.5 s).
15. **UI automation of the MenuBarExtra panel is read-only.** Any programmatic
    `AXPress`/click *inside* the panel dismisses it before the action lands
    (the popover drops key status). SwiftUI sliders also silently ignore
    `AXValue` writes. What works: automate the pop-out window (a real
    `Window` scene, id `"popout"`, opened via the macwindow button in the
    panel header — an AXPress on that button in the panel does fire before
    dismissal) and drive sliders with synthesized CGEvent mouse drags
    (`leftMouseDown`/`Dragged`/`Up`); a drag through the real gesture path
    exercises bindings, snapping, and debounce exactly like a user.
16. **The tap's format is not the processing rate.** `kAudioTapPropertyFormat`
    can keep reporting 48 kHz while the aggregate (and so the IOProc) runs at
    the device's 44.1/88.2/96 kHz; Core Audio converts the tap to match.
    Designing filters from the tap format shifted the whole curve by the rate
    ratio. Create the aggregate first and use its nominal rate
    (`AudioDeviceManager.processingSampleRate`). To check live, compare the
    log's `Running: … Hz` with the growth of `callbacks=` × buffer size.
17. **vDSP does not smooth biquad edits for us.** In the Float32 functions
    `interp_rate` is the share of the *old* value kept per sample, so the 0.005
    used until 2.3.0 jumped 99.5 % of the way in one sample. The Float64
    `SetTargetsDoubleD` ignores rate and threshold and always switches at once.
    `SetCoefficientsDoubleD` also clears the filter memory, which clicks.
    `BiquadEQ` therefore steps the coefficients itself, every 32 frames.
    Measured on macOS 27.3.
18. **`AVAudioConverter` is for audio, not for filters.** Its default quality
    lost 6.9 dB at 20 kHz converting an IR from 44.1 to 48 kHz. At any quality
    it drops the ripple before the first sample, which cost an IR starting at
    sample 0 up to 4 dB. `IRLoader.resample` does the conversion instead.
    `AVAudioFile` also rounds 32-bit integer files to Float32 when reading, and
    everything when writing, even with a Float64 processing format.
19. **SwiftUI keeps drawing hidden windows.** A closed MenuBarExtra panel or
    `Window` keeps its view tree, and every write to an `@Observable` property
    it reads still re-runs the body and the `Canvas`. `onDisappear` fires on
    close, but not on minimize, app hide, or when other windows cover this one.
    `NSWindow.occlusionState` is right in all of these (on ~60 ms after opening,
    off ~200 ms after closing), so `HostTrackingView` reports it to
    `AudioEngine.setHost`, and the meter timer writes display properties only
    while some host is visible. The timer itself keeps running for the status
    log and watchdog. Measured on macOS 27.3.

## DSP notes

- Crossover types expand to cascades: BW24 uses pole Qs 0.5412/1.3066; LR is a
  squared Butterworth (LR12 = one Q 0.5 section, LR24 = two Q 0.7071 sections);
  6 dB/oct types are true first-order sections via bilinear transform.
- GraphicEQ FIR: target magnitude interpolated in log-frequency space on a
  16384-point grid → real cepstrum → fold → exp → minimum-phase impulse,
  half-Hann tail window. >95 % of the energy lands in the first 512 taps.
- Convolver: partitioned overlap-save with packed real FFTs, mono or stereo.
  512-sample blocks absorb variable callback sizes and add 512 samples of
  latency (10.7 ms at 48 kHz). Taps after the first 16,384 use 8192-sample
  blocks, whose work is spread over the small blocks in between.
- IR conversion: the original file is kept and converted for each engine rate
  with a Kaiser-windowed sinc, flat to 20 kHz. Responses are cut at 3 s at every
  rate (reported in the UI), and endings below −140 dB are dropped. A response
  that starts at full strength is delayed by up to 64 source samples (1.5 ms at
  44.1 kHz) to keep the ripple before its first sample.
- Limiter: linked-stereo sliding-window minimum over the lookahead window
  (monotonic deque, O(1) amortized per sample), instant attack by construction,
  exponential release, safety clamp at ±1.
- Spectrum analyzer: the IO thread writes mono-mixed samples into two
  2048-sample rings (single writer, plain stores — a read may tear by one
  callback at the seam, which the Hann window makes invisible). The meter
  timer (30 fps, main thread), while a window is visible, snapshots each ring, windows, runs
  `vDSP_fft_zrip`, and peak-picks magnitudes into 120 log-spaced display
  bins (geometric-midpoint boundaries). Calibrated so a 0 dBFS sine reads
  0 dB (`refDB = 20·log10(N/2)` with the denormalized Hann window);
  release-smoothed at 3 dB/frame. Undo/redo snapshots (bands + preamp) are
  recorded through the same `applyAllBands`/`setPreamp` funnels the UI
  already uses, with sub-0.8 s bursts coalesced into one step.
- Balance calibration: differential per-ear level measurement — the same
  uncalibrated mic measures both cups, so mic response and coupling cancel
  in the L−R comparison. Stimulus is 8 log-spaced tones (500 Hz–4 kHz,
  unit-RMS sum, −20 dBFS injection); detection is one Goertzel per tone,
  so broadband room/fan noise contributes only what falls exactly on the
  tone bins (validated: level recovered within 0.5 dB under noise 10 dB
  above the stimulus). Robustness is layered medians: per tone across
  0.5 s blocks (movement), across three re-seated trials (placement,
  interleaved L,R,L,R,L,R so drift cancels), and across per-tone L−R
  deltas (a seating-killed tone). Ambient tone-bin power (captured before
  any stimulus) is subtracted per tone; a live seal gate arms Measure only
  after ~1 s of level stability. `balance = ±(1 − 10^(−|Δ|/20))` maps the
  measured delta onto the engine's linear one-side attenuation exactly.

## Testing

`swift test` — 250+ tests covering coefficient correctness (center gains, shelf
asymptotes, crossover slopes/-3 dB/-6 dB points), the vDSP chain end-to-end
(sine gain, transparency, per-channel independence), limiter behavior (ceiling,
transparency, crest-factor preservation, transient catching), the true-peak
estimator and limiter against independent interpolation, the A/B comparison
(alignment, crossfades, matching, silence), FIR design
accuracy, streaming convolution (identity, delay, long responses
against a direct reference), IR conversion,
Equalizer APO import/export round-trips, spectrum calibration (0 dBFS sine,
floor, release), undo-history coalescing, Q↔octave round-trips,
suggested-band/auto-range placement, balance text entry, the calibration
stack (stimulus level/pinkness/tone isolation, Goertzel detection under
10 dB-louder noise, block/trial/tone-delta median robustness, ring-buffer
seams, recommendation math), and the App Mixer policy (gain/mute settings,
exception membership, grace period, slot cap, InputStaging summation).

Live verification: `~/Library/Logs/ParaEQ.log` logs engine starts, device
changes, and a status line (callback count + peaks) every 10 s while running.
