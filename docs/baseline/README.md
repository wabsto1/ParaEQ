# DSP measurements

- [measurements.md](measurements.md): Phase 0, the chain before any precision or
  headroom work. The findings below describe it. Kept for comparison.
- [phase-1.md](phase-1.md): after moving the EQ and gains to double precision.
- [phase-2.md](phase-2.md): after moving everything else, and fixing IR conversion.
- [phase-3.md](phase-3.md): reference-rate design, headroom and output protection.
- [phase-4.md](phase-4.md): true-peak protection and loudness-matched comparison.

## What Phase 4 changed

| | Default limiter | True-peak limiter, −1 dBTP |
|---|---|---|
| 12 kHz sine at 45°, true peak out | +2.28 dBTP | −1.00 dBTP |
| White noise at +6 dBFS, true peak out | +5.17 dBTP | −1.00 dBTP (−0.76 with a sharper reference) |
| Added latency, 44.1 kHz and up | 5 ms | 5 ms |
| Flat EQ, median callback | 14 µs | 43 µs |

| | Without matching | With matching |
|---|---|---|
| Loudness difference between A and B, worst of six cases | 3.7 dB | 0.05 dB |

Phase 4 left the defaults and their latency unchanged. New installs have since moved
to True Peak and the 48 kHz design; "default" in these reports still means the
sample-peak limiter and native filters. A 15-band profile takes 18 µs per
callback instead of 17 (0.7% of the deadline at 192 kHz), and 36 µs while comparing.

The limiter aims for at most 0.1 dB over the ceiling. The 16× reference over ±64
samples confirms that for every test signal. For sound reaching right up to half the
sample rate, true peak depends on the filter that reconstructs it: a sharper reference
finds white noise 0.24 dB over here, and up to 0.34 dB at other rates. Music has next
to nothing there. Matching was measured on noise shaped like music, with K-weighting,
the same measure it uses. How well it agrees with listeners was not tested.

Finding 3 is resolved with True Peak; the plain limiter still limits only samples.

## What Phase 3 changed

| | Before | Phase 3 |
|---|---|---|
| 15-band profile at 192 kHz against its 48 kHz curve | 0.63 dB off | 0.01 dB (reference design) |
| +12 dB at 16 kHz, 192 against 48 kHz | 4.2 dB off | 0.02 dB (reference design) |
| Auto-preamp for a +6 dB impulse response | 0 dB | −6 dB |
| Auto-preamp for +12 dB at 1015 Hz, Q 30 | 1 dB short | exact |
| Auto-preamp for the headphone profile plus crossfeed | 2 dB short | exact |
| Added latency with output protection off | not possible | 0 samples, output identical to input |

Defaults keep the native design and the limiter, so latency is unchanged. A 15-band
profile takes 17 µs per callback instead of 15, for metering and the final clamp;
that is 0.6% of the deadline at 192 kHz. Fitting a 10-band profile takes under a
millisecond on the main thread, once per edit.

"Exact" is for sines. Music can peak higher than the estimate, which is what the
margin setting and the limiter are for. Finding 4 is resolved; finding 3 (peaks
between samples) is not. Band passes and cuts at 20 kHz are still poorly matched
by the reference design; the tables include them.

## What Phase 2 changed

| | Before | Phase 2 |
|---|---|---|
| FIR convolver / crossfeed residual | −153 / −144 dBFS or better | −316 / −325 dBFS |
| 44.1 kHz IR at 48 kHz, response at 18 / 20 kHz | −0.7 / −6.9 dB | within 0.0001 dB |
| IR starting at its first sample, 44.1 → 48 / 96 kHz | −0.8 / −3.0 dB level | within 0.0001 dB |
| Longest IR at 48 / 192 / 384 kHz | 2.7 / 0.68 / 0.34 s | 3 s |
| 3 s IR, median and worst share of the deadline at 192 kHz | not possible | 3.7% / 8.6% |

Latency is unchanged: 5 ms for the limiter, 512 samples more with an FIR stage.
An IR that starts abruptly gains up to 1.5 ms when its rate is converted.

The convolver and crossfeed were already accurate enough to be inaudible, so
their lower residual is headroom, not something to listen for. The audible gain
is in the IR conversion. The price is less even timing: with a 0.5 s stereo IR
at 192 kHz the median callback is cheaper than in Phase 1 (61 against 75 µs), but
one in 16 is longer, because long IRs do part of their work in larger blocks.

## What Phase 1 changed

| | Phase 0 | Phase 1 |
|---|---|---|
| Headphone profile, sweep residual at 48 / 192 kHz | −87 / −47 dBFS | −166 / −166 dBFS |
| Narrow 20–40 Hz bands, 48 / 192 kHz | −57 / −32 dBFS | −168 / −168 dBFS |
| 40 Hz, 0 → +6 dB edit: waveform bend at 48 / 192 kHz | 24× / 41× | 1× / 1× |
| One NaN input sample | silences the EQ | one silent sample |
| 15-band profile, p99 at 192 kHz | under 1% of the deadline | 0.8% |

What remains is the rounding of the Float32 output, so findings 1, 5 and 7 are
resolved. Very large bass edits still bend the waveform somewhat: 60 Hz from +12
to −12 dB reaches 6×, down from 69× (48 kHz) and 355× (192 kHz). Edits now take
up to 20 ms longer to settle. Findings 2, 3 and 4 were unchanged.

## Re-running it

- `swift test --filter BaselineTests`: regression guards, a few seconds.
- `bash scripts/baseline.sh docs/baseline/<name>.md`: writes the full tables from a
  release build, in about a minute, and checks that rendering never allocates. Run it with nothing else busy, or the timings are unreliable.

Neither needs an audio device or permission.

## How it works

`OfflineChain` (in `Tests/ParaEQTests/Harness`) feeds buffers to `RenderChain`,
the same code the engine's IOProc runs. (In Phase 0 the glue between stages was a
copy.) `ReferenceDSP` holds independent
double-precision versions to compare with; its EQ agrees with Apple's
double-precision biquads to better than −215 dBFS. The references reuse the
engine's filter coefficients, so they check how filters are run, not designed.

## Phase 0 environment

| | |
|---|---|
| Stable release | v2.3.0 (`51d6f6d`): 143 tests, 0 failures |
| Measured code | `c2061f4`, v2.3.0 plus the sample-rate fix. The DSP stage classes are identical in both |
| Machine | MacBook Air (Mac16,13), Apple M4, 24 GB, on AC power |
| Software | macOS 27.3, Xcode 27.3, Swift 6.4.4 |
| Callback size | 512 frames |
| Default added latency | 5 ms (limiter lookahead), also in bypass; an FIR stage adds 512 samples |

## Phase 0 findings

**1. Single-precision EQ loses accuracy at low frequencies and high rates.**
For a typical headphone profile the sweep residual is −87 dBFS at 48 kHz and
−47 dBFS at 192 kHz, with input peaking at −12 dBFS. Two separate causes:

- Rounding coefficients to Float shifts the response: 0.003 dB at 48 kHz,
  0.32 dB at 192 kHz (at 20 Hz), and about 4 dB for narrow 20–40 Hz bands at 192 kHz.
- Rounding in the arithmetic adds noise: −92 dBFS at 48 kHz, −74 dBFS at 192 kHz.

This supports DSP-01: both need double precision. A flat EQ is not bit-exact
either (about −90 dBFS at 48 kHz), because 0 dB bands still run as filters.

**2. The convolver and crossfeed are already accurate** (−153 and −144 dBFS or
better at 48 kHz). Converting them would gain little. *Converted in Phase 2.*

**3. The limiter does not stop peaks between samples.** Output samples stay at or
below −0.13 dBFS, but the reconstructed signal reached +2.3 dBTP on a 12 kHz sine
and +5.2 dBTP on loud noise. *Optional fix in Phase 4.*

**4. Auto-preamp misses some boost.** *Fixed in Phase 3.* It covers ordinary profiles to within
0.03 dB. It misses 1 dB on a very narrow band (Q 30), nearly all of a band centred
below 20 Hz, and all gain from GraphicEQ or an imported IR.

**5. One NaN or infinite input sample silences the EQ.** It stays in the filter
memory, and output was still silent a second later. Bypass recovers.
*Fixed in Phase 1.*

**6. Long impulse responses can overrun at high rates.** *Fixed after this
baseline by the vectorized convolver: the 192 kHz case below now takes about 2%.*
A 0.5 s IR takes 41% of
the callback deadline at 96 kHz but 159% at 192 kHz, which would drop out. The
sample-rate fix makes this more likely: IRs are now resampled to the device's rate,
so they have more taps. Before it, the same IR would have stayed at its 48 kHz
length: cheaper, but with the wrong response. IRs are also cut at 131,072 taps
(0.68 s at 192 kHz) without telling the user (*fixed in Phase 2*). The EQ is cheap: a 15-band
profile has a p99 under 1% of the deadline up to 192 kHz.

**7. Low-band edits bend the waveform.** Edits always reach the new response,
including small ones. A 40 Hz edit takes about 40 ms to settle and briefly bends the
waveform 24× (48 kHz) to 41× (192 kHz) more sharply than the steady tone, though
the bend itself is small (−78 and −96 dBFS). Whether it is audible was not tested.
The cause, found in Phase 1: the smoothing setting passed to vDSP made it jump
almost all the way in one sample. *Fixed in Phase 1.*

## Issues the proposal asked to reproduce

Both were reproduced on v2.3.0 and fixed in `c2061f4`, with tests in `SampleRateTests`:

- **Imported IR rate:** the engine used the tap's 48 kHz even when the device ran
  at another rate. Resampling also changed level, by +0.7 dB for a 44.1 kHz IR at 48 kHz.
- **Auto-preamp initialization:** it was computed before the engine's rate was known.

## Not measured

- CPU, memory and power of the running app: these need it playing live audio.
- IR playback, or any rate above 96 kHz, on a real device. Timings above are
  offline and exclude Core Audio's own work.
