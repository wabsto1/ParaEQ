import AppKit
import AudioToolbox
import CoreAudio
import Observation

// MARK: - Diagnostic log (~/Library/Logs/ParaEQ.log)

enum EngineLog {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/ParaEQ.log")
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func log(_ msg: String) {
        let line = "[\(formatter.string(from: Date()))] \(msg)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            let size = (try? handle.seekToEnd()) ?? 0
            if size > 512_000 {
                // Rotate rather than stop: long sessions must keep logging
                // (a silent cap discards exactly the diagnostics you need).
                try? handle.close()
                let old = url.deletingPathExtension().appendingPathExtension("old.log")
                try? FileManager.default.removeItem(at: old)
                try? FileManager.default.moveItem(at: url, to: old)
                try? data.write(to: url)
                return
            }
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
}

/// Balance-calibration stimulus routing. Raw values are what the IOProc
/// reads from `Controls.measure` (0 = off, 1 = left, 2 = right).
enum MeasureChannel: Float {
    case off = 0, left = 1, right = 2
}

// MARK: - Realtime context (no allocation on the IO thread)

/// Shared with the aggregate-device IOProc, which runs the chain from the tap
/// input to the device output buffers.
private final class IOCtx {
    let chain: RenderChain
    let levels: UnsafeMutablePointer<RenderChain.Levels>
    var callbackCount: UInt64 = 0

    init(chain: RenderChain, levels: UnsafeMutablePointer<RenderChain.Levels>) {
        self.chain = chain
        self.levels = levels
    }
}

// MARK: - AudioEngine (Core Audio process-tap architecture)
//
// System audio → global process tap (.mutedWhenTapped, own PID excluded)
//   → private aggregate device (real output as main sub-device + the tap)
//   → single IOProc: tap input staged → NBandEQ (preamp in pull callback)
//   → volume + clip → device output buffers, all in one callback.
//
// No virtual driver, no ring buffer, and the system default output device is
// never touched — a crash can no longer silence the user's audio.

@Observable
final class AudioEngine {
    var bands: [EQBand] = makeDefaultBands()
    /// Second band set: Right channel (stereo mode) or Side (mid-side mode).
    var bandsB: [EQBand] = makeDefaultBands()
    var channelMode: ChannelMode = .linked
    /// Which set the UI is editing when channelMode != .linked.
    var editingB = false
    var balance: Float = 0          // -1 full left … +1 full right
    var crossfeedMode: CrossfeedMode = .off
    /// GraphicEQ curve (minimum-phase FIR stage); nil = off.
    var graphicEQNodes: [GraphicEQNode]?
    /// Loaded impulse response for convolution, at its file's own rate
    /// (startIO converts it to the engine rate); nil = off.
    var impulseResponse: ImpulseResponse?
    var impulseResponseName: String?
    var isRunning = false
    /// A/B comparison: true = tonal stages skipped (volume/limiter stay).
    var bypassed = false
    /// Resolves a preset ID to a preset (wired to the PresetManager by the UI).
    var presetLookup: ((String) -> EQPreset?)?
    /// The preset the curve started from; edits don't change it.
    private(set) var selectedPresetID = EQPreset.flat.id
    private var lastAutoProfileID: String?

    /// The band set currently shown/edited in the UI.
    var activeBands: [EQBand] {
        get { editingB && channelMode != .linked ? bandsB : bands }
        set {
            if editingB && channelMode != .linked { bandsB = newValue }
            else { bands = newValue }
        }
    }
    /// nil = follow the system default output device
    var selectedOutput: AudioDevice?
    var volume: Float = 1.0
    /// Gain in front of the EQ, dB: the user's (manual), calculated (auto) or
    /// 0 (adaptive, which trims after the EQ instead).
    var preamp: Float = 0
    private(set) var headroomMode: HeadroomMode = .auto
    /// Extra room below full scale for auto and adaptive headroom, dB.
    private(set) var headroomMargin: Float = 0
    static let marginRange: ClosedRange<Float> = 0...12
    private(set) var outputProtection: OutputProtection = .truePeak
    /// Ceiling of the true-peak limiter, dBTP.
    private(set) var truePeakCeilingDB = TruePeakLimiter.defaultCeilingDB
    /// Delay added by the running chain, in samples.
    private(set) var latency = 0
    /// The comparison going on, if any. Never saved.
    private(set) var comparison: ComparisonSetup?
    private(set) var comparisonReading = Comparison.Reading()
    /// Highest gain of the preamp-less tonal stages at any frequency, dB.
    private(set) var peakGainDB: Double = 0
    /// Rate the bands are meant for; nil = native, whatever the engine runs at.
    private(set) var referenceRate: Double? = FilterDesign.defaultReferenceRate
    /// Rate the engine runs at, or last ran at.
    private(set) var sampleRate: Double = 48000
    var design: FilterDesign { FilterDesign(sampleRate: sampleRate, referenceRate: referenceRate) }

    /// How much too little a manual preamp lowers the level, dB; nil if enough.
    var preampShortfallDB: Double? {
        let excess = peakGainDB + Double(preamp)
        return headroomMode == .manual && excess > 0.1 ? excess : nil
    }
    var errorMessage: String?
    /// Displayed levels and spectrum (dB per log-spaced bin). The meter timer
    /// writes them only while a host view is visible: SwiftUI redraws hidden
    /// windows too, so every write costs CPU (gotcha 19).
    var peakL: Float = 0
    var peakR: Float = 0
    private(set) var gainReading = GainMeter.Reading()
    var showSpectrum = true
    var spectrumPre: [Float] = []
    var spectrumPost: [Float] = []
    var canUndo = false
    var canRedo = false
    /// Bumped whenever the HAL reports a device-list/default-output change;
    /// lets the UI cache the device list instead of enumerating per frame.
    var deviceListGeneration = 0
    /// Which channel the calibration stimulus is playing on (.off = normal).
    private(set) var measureChannel: MeasureChannel = .off
    @ObservationIgnored private var visibleHosts = VisibleHosts()
    @ObservationIgnored private var peakMeter = PeakMeter()
    @ObservationIgnored private var gainMeter = GainMeter()
    /// Gain adaptive headroom holds; survives engine restarts.
    @ObservationIgnored private var heldTrim = 1.0
    @ObservationIgnored private var spectrumTap: SpectrumTap?
    /// Last engine-rate conversion of `impulseResponse`, so restarts at an
    /// unchanged rate skip the resampling.
    @ObservationIgnored private var convertedIR: (sampleRate: Double, taps: [[Double]], wasCut: Bool,
                                                  magnitude: FIRMagnitude)?
    /// Gain of the running FIR stage, for the headroom estimate.
    @ObservationIgnored private var firMagnitude: FIRMagnitude?
    /// Its impulse responses, for comparisons to build their own.
    @ObservationIgnored private var firTaps: [[Double]]?
    @ObservationIgnored private var activeComparison: Comparison?
    @ObservationIgnored private var comparisonControls = Comparison.Controls() {
        didSet { if comparisonControls != oldValue { activeComparison?.post(comparisonControls) } }
    }
    @ObservationIgnored private let spectrumFreqs =
        FrequencyResponse.logFrequencies(count: 120)
    @ObservationIgnored private var history: EditHistory<EQEditState>!

    /// Desired per-app exceptions (adjusted apps) — the DESIRED capped set,
    /// compared desired-vs-desired by `setAppExceptions`. NOT filtered by
    /// tap-creation success; a persistently failing tap must not perturb
    /// this list, or `sameSet` would never settle and every sync would
    /// restart the engine (C1).
    private(set) var appExceptions: [AppException] = []
    /// Post-filter: only the exceptions that actually got a tap, in
    /// tap-creation order. Slot i (controls.appGains, gain-only writes) and
    /// aggregate tap-list position i+1 both correspond to `realized[i]`.
    @ObservationIgnored private var realized: [AppException] = []
    @ObservationIgnored private var exceptionTapIDs: [AudioObjectID] = []
    @ObservationIgnored private var exceptionTapUUIDs: [UUID] = []

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var biquad: BiquadEQ?
    // macOS 26 requires a non-nil queue; nil silently registers no IOProc.
    private let ioQueue = DispatchQueue(label: "com.paraeq.io", qos: .userInteractive)

    /// What the render chain should be applying; every change is sent to it.
    /// Main thread only.
    @ObservationIgnored private var controls = RenderChain.Controls() {
        didSet { ioCtx?.takeUnretainedValue().chain.post(controls) }
    }
    private var levelsPtr: UnsafeMutablePointer<RenderChain.Levels>?
    private var ioCtx: Unmanaged<IOCtx>?
    private var meterTimer: Timer?
    private var meterTicks = 0
    // Keeps App Nap from pausing our timers while the engine runs; the IO
    // callbacks live in coreaudiod-driven dispatch and survive napping, but
    // main-thread timers (meter, status log) do not.
    private var activityToken: NSObjectProtocol?
    private let listenerQueue = DispatchQueue(label: "com.paraeq.devicelistener")
    private var deviceChangeWork: DispatchWorkItem?   // accessed on listenerQueue only
    private var activeOutputUID: String?
    // I1: coalesce membership-change restarts (mirrors deviceChangeWork) —
    // rapid slider ticks / mute toggles / directory refreshes must not each
    // trigger their own restart (stalled-aggregate risk); accessed on .main.
    private var appExceptionRestartWork: DispatchWorkItem?

    init() {
        loadState()
        history = EditHistory(initial: currentEditState)
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil, queue: .main
        ) { [weak self] _ in self?.stop() }

        installDeviceListeners()

        if UserDefaults.standard.bool(forKey: "paraeq.wasRunning") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, !self.isRunning else { return }
                EngineLog.log("Auto-resuming (was running at last quit)")
                self.start()
            }
        }
    }

    // MARK: - Start / Stop

    func start() {
        guard !isRunning else { return }
        do {
            guard let output = selectedOutput ?? AudioDeviceManager.defaultOutputDevice() else {
                throw EngineError.noOutputDevice
            }
            EngineLog.log("Starting: output \(output.name) (\(output.uid))"
                + (selectedOutput == nil ? " [system default]" : " [user-selected]"))

            // Device auto-profile: apply this output's assigned preset once.
            if let pid = deviceProfile(forUID: output.uid), pid != lastAutoProfileID,
               let preset = presetLookup?(pid) {
                lastAutoProfileID = pid
                adopt(preset)
                recordEditState()
                EngineLog.log("Applied device profile preset '\(preset.name)'")
            }

            levelsPtr = .allocate(capacity: 1)
            levelsPtr!.initialize(to: .init())
            controls = .init(volume: Double(volume), balance: Double(balance),
                             bypassed: bypassed, trim: heldTrim,
                             truePeakCeiling: Self.linear(dB: truePeakCeilingDB))

            let tapFormat = try createTap()
            // Seed by REALIZED order (C1/C2): slot i must line up with the
            // exception tap actually placed at aggregate position i+1, not
            // with the desired list (which may include apps whose tap
            // creation failed).
            for (i, ex) in realized.enumerated() where i < RenderChain.appSlots {
                controls.appGains[i] = ex.gainLinear
            }
            // Everything rate-dependent below needs the aggregate's rate, so
            // the aggregate must exist first. Auto-preamp evaluates the
            // response at that rate too.
            try createAggregate(outputUID: output.uid)
            guard AudioDeviceManager.usesFloat32Streams(aggregateID) else {
                throw EngineError.unsupportedFormat
            }
            sampleRate = AudioDeviceManager.processingSampleRate(
                aggregate: AudioDeviceManager.nominalSampleRate(aggregateID),
                tap: tapFormat.mSampleRate)
            guard let eq = BiquadEQ(
                bandsA: bands,
                bandsB: channelMode == .linked ? nil : bandsB,
                design: design) else {
                throw EngineError.noAudioUnit
            }
            biquad = eq
            errorMessage = nil      // makeConvolver may report a non-fatal IR problem
            let convolver = makeConvolver()
            // Last, as it needs the final rate, coefficients and FIR stage.
            updateHeadroom()
            logDesign()
            try startIO(eq: eq, convolver: convolver)
            activeOutputUID = output.uid
            installSampleRateListener()

            isRunning = true
            attachComparison()      // one that was going on before a restart
            // Catch a rate change that landed before the listener existed.
            listenerQueue.async { [weak self] in self?.handleSampleRateChange() }
            UserDefaults.standard.set(true, forKey: "paraeq.wasRunning")
            activityToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .latencyCritical],
                reason: "ParaEQ audio processing")
            startMeterTimer()
            EngineLog.log(String(format: "Running: tap #%u agg #%u, %.0f Hz (tap format %.0f Hz)",
                                 tapID, aggregateID, sampleRate, tapFormat.mSampleRate))
            scheduleStartWatchdog()
        } catch {
            teardown()
            comparison = nil
            errorMessage = error.localizedDescription
            EngineLog.log("Start failed: \(error.localizedDescription)")
        }
    }

    // Rapid stop/start cycles (relaunch over a live instance) can leave a
    // freshly created aggregate that never delivers IO callbacks — observed
    // 2026-07-07: "Running" logged, callbacks=0 forever, total silence. One
    // guarded restart recovers it; a generation counter voids stale checks.
    private var watchdogGeneration = 0
    private var watchdogRetried = false

    private func scheduleStartWatchdog() {
        watchdogGeneration += 1
        let generation = watchdogGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.isRunning,
                  generation == self.watchdogGeneration,
                  let ctx = self.ioCtx?.takeUnretainedValue(),
                  ctx.callbackCount == 0 else { return }
            guard !self.watchdogRetried else {
                EngineLog.log("watchdog: still no IO callbacks after restart — giving up")
                self.errorMessage = "Audio engine stalled — try Stop/Start"
                return
            }
            self.watchdogRetried = true
            EngineLog.log("watchdog: no IO callbacks 5 s after start — restarting engine")
            self.restart()
        }
    }

    /// `rememberOff: true` for the user's explicit Stop (disables auto-resume);
    /// internal restarts (device changes, quit) keep the resume flag.
    func stop(rememberOff: Bool = false) {
        meterTimer?.invalidate(); meterTimer = nil
        teardown()
        if rememberOff { comparison = nil }
        if isRunning { EngineLog.log("Stopped\(rememberOff ? " (by user)" : "")") }
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
        isRunning = false
        activeOutputUID = nil
        peakMeter = PeakMeter()
        gainMeter = GainMeter()
        clearMeterDisplay()
        if rememberOff { UserDefaults.standard.set(false, forKey: "paraeq.wasRunning") }
        saveState()
    }

    /// Restart with current device selection (used on device changes).
    func restart() {
        guard isRunning else { return }
        stop()
        start()
    }

    func outputSelectionChanged() {
        saveState()
        restart()
    }

    // MARK: - Tap + aggregate + IOProc

    private func createTap() throws -> AudioStreamBasicDescription {
        // Exclude our own process so our re-emitted output doesn't feed back,
        // and every excepted app so it isn't captured twice.
        var pid = pid_t(ProcessInfo.processInfo.processIdentifier)
        var selfProcess = AudioObjectID(kAudioObjectUnknown)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try check(AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr,
            UInt32(MemoryLayout<pid_t>.size), &pid, &size, &selfProcess))

        // One dedicated tap per excepted app FIRST (C2 — must happen before
        // the global tap's exclusion list is built): muted at source,
        // re-injected by the IOProc at the app's slot gain. Failure drops
        // the app from `realized` (not from `appExceptions`, which stays the
        // desired set — see C1) rather than failing the whole engine (audio
        // must keep playing).
        exceptionTapIDs = []
        exceptionTapUUIDs = []
        realized = []
        for ex in appExceptions {
            let d = CATapDescription(stereoMixdownOfProcesses: ex.objectIDs)
            d.uuid = UUID()
            d.name = "ParaEQ App Tap (\(ex.bundleID))"
            d.isPrivate = true
            d.muteBehavior = CATapMuteBehavior.mutedWhenTapped
            var id = AudioObjectID(kAudioObjectUnknown)
            if AudioHardwareCreateProcessTap(d, &id) == noErr {
                exceptionTapIDs.append(id)
                exceptionTapUUIDs.append(d.uuid)
                realized.append(ex)
            } else {
                EngineLog.log("App mixer: tap for \(ex.bundleID) failed — dropping exception")
            }
        }

        // Global tap excludes self + only the REALIZED exceptions (C2): an
        // app whose dedicated tap failed to create must NOT be excluded
        // here, or its audio would reach the device un-EQ'd/un-limited at
        // unity gain with nothing but a log line to show for it.
        var exclude: [AudioObjectID] = selfProcess == kAudioObjectUnknown ? [] : [selfProcess]
        exclude += realized.flatMap(\.objectIDs)
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: exclude)
        desc.uuid = UUID()
        desc.name = "ParaEQ System Tap"
        desc.isPrivate = true
        desc.muteBehavior = CATapMuteBehavior.mutedWhenTapped
        tapUUID = desc.uuid

        let err = AudioHardwareCreateProcessTap(desc, &tapID)
        guard err == noErr else { throw EngineError.tapDenied(err) }

        var fmt = AudioStreamBasicDescription()
        addr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &fmt))
        return fmt
    }

    private var tapUUID: UUID?

    private func createAggregate(outputUID: String) throws {
        var tapList: [[String: Any]] = [
            [
                kAudioSubTapUIDKey: tapUUID!.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]
        ]
        for uuid in exceptionTapUUIDs {
            tapList.append([
                kAudioSubTapUIDKey: uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ])
        }
        // The real output MUST be the main sub-device; a tap-only aggregate
        // silently produces zero samples.
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "ParaEQ Aggregate",
            kAudioAggregateDeviceUIDKey: "com.paraeq.aggregate." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID]
            ],
            kAudioAggregateDeviceTapListKey: tapList,
        ]
        try check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID))
    }

    /// FIR stage: explicit IR wins; otherwise GraphicEQ curve if set. Also
    /// sets `firMagnitude` and `firTaps` to match.
    private func makeConvolver() -> FIRConvolver? {
        var convolver: FIRConvolver?
        firMagnitude = nil
        firTaps = nil
        if let ir = impulseResponse {
            let converted = engineTaps(for: ir)
            convolver = FIRConvolver(impulseResponses: converted.taps)
            if convolver == nil { errorMessage = "IR disabled: not enough memory" }
            else { (firTaps, firMagnitude) = converted }
        } else if let nodes = graphicEQNodes, !nodes.isEmpty {
            let fir = MinPhaseFIR.design(nodes: nodes, sampleRate: sampleRate)
            convolver = FIRConvolver(impulseResponses: [fir])
            if convolver != nil {
                firTaps = [fir]
                firMagnitude = FIRMagnitude(impulseResponses: [fir], sampleRate: sampleRate)
            }
        }
        if convolver != nil {
            EngineLog.log("FIR stage active (\(impulseResponseName ?? "GraphicEQ"))")
        }
        return convolver
    }

    private func tonalStages(eq: BiquadEQ, convolver: FIRConvolver?,
                             settings: TonalStages.Settings) -> TonalStages {
        TonalStages(eq: eq, convolver: convolver,
                    crossfeed: crossfeedMode == .off ? nil
                        : Crossfeed(mode: crossfeedMode, sampleRate: sampleRate),
                    midSide: channelMode == .midSide, settings: settings)
    }

    private func startIO(eq: BiquadEQ, convolver: FIRConvolver?) throws {
        let spectrum = SpectrumTap(sampleRate: sampleRate)
        spectrumTap = spectrum
        let protection: RenderChain.Protection = switch outputProtection {
        case .none: .none
        case .limiter: .limiter(Limiter(sampleRate: sampleRate))
        case .truePeak: .truePeak(TruePeakLimiter(sampleRate: sampleRate, ceiling: controls.truePeakCeiling))
        }
        let chain = RenderChain(
            tonal: tonalStages(eq: eq, convolver: convolver, settings: controls.tonal),
            protection: protection, spectrum: spectrum, sampleRate: sampleRate, controls: controls,
            taps: 1 + exceptionTapUUIDs.count)
        latency = chain.latency
        EngineLog.log(String(format: "Latency: %d samples (%.1f ms)", latency, latencyMs))
        let ctx = IOCtx(chain: chain, levels: levelsPtr!)
        let um = Unmanaged.passRetained(ctx)
        ioCtx = um

        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, ioQueue) {
            _, inInputData, _, outOutputData, _ in
            let c = um.takeUnretainedValue()
            c.callbackCount &+= 1

            let levels = c.chain.render(
                input: UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData)),
                output: UnsafeMutableAudioBufferListPointer(outOutputData))
            // The meter timer resets these; keep the highest until it does.
            c.levels.pointee.merge(levels)
        })
        try check(AudioDeviceStart(aggregateID, procID))
    }

    private func engineTaps(for ir: ImpulseResponse) -> (taps: [[Double]], magnitude: FIRMagnitude) {
        if convertedIR?.sampleRate != sampleRate {
            let (taps, wasCut) = IRLoader.taps(for: ir, targetSampleRate: sampleRate)
            convertedIR = (sampleRate, taps, wasCut,
                           FIRMagnitude(impulseResponses: taps, sampleRate: sampleRate))
            EngineLog.log(String(format: "IR converted %.0f → %.0f Hz (%d taps)%@",
                                 ir.sampleRate, sampleRate, taps[0].count, wasCut ? ", cut short" : ""))
        }
        if convertedIR!.wasCut {
            errorMessage = String(format: "IR is too long: only its first %g s are used", IRLoader.maxSeconds)
        }
        return (convertedIR!.taps, convertedIR!.magnitude)
    }

    private func logDesign() {
        var parts = [String(format: "Headroom: %@, chain peak %+.2f dB, preamp %.2f dB, margin %.1f dB, protection %@",
                            headroomMode.rawValue, peakGainDB, preamp, headroomMargin, outputProtection.rawValue)]
        if let referenceRate {
            parts.append(String(format: "filters designed for %.0f Hz", referenceRate))
        }
        for a in channelMode == .linked ? [bands] : [bands, bandsB] {
            guard let fit = design.accuracy(for: a) else { continue }
            parts.append(String(format: "fitted at %.0f Hz within %.3f dB (rms %.3f), %d fallbacks",
                                sampleRate, fit.maxErrorDB, fit.rmsErrorDB, fit.fallbacks))
        }
        EngineLog.log(parts.joined(separator: "; "))
    }

    // MARK: - Device-change handling
    //
    // Listeners live on a dedicated queue that the engine NEVER blocks.
    // Teardown calls (AudioDeviceDestroyIOProcID etc.) message coreaudiod
    // synchronously, and coreaudiod may concurrently be delivering a property
    // notification to us — if the listener queue is the thread doing the
    // teardown, the two wait on each other forever (observed deadlock).

    private func installDeviceListeners() {
        let listener: (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void = {
            [weak self] _, _ in
            self?.scheduleDeviceChangeCheck()
        }
        for selector in [kAudioHardwarePropertyDefaultOutputDevice,
                         kAudioHardwarePropertyDevices] {
            var addr = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &addr, listenerQueue, listener)
        }
    }

    // MARK: Sample-rate changes
    //
    // Every coefficient in the chain (biquads, FIR design, limiter lookahead,
    // calibration tone increments) is computed for the start-time rate; if
    // the device's nominal rate changes mid-stream the whole curve shifts.
    // Listen on the aggregate (it mirrors the main sub-device clock) and
    // restart when the rate actually differs.

    private var rateListenerBlock: AudioObjectPropertyListenerBlock?

    private var nominalRateAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
    }

    private func installSampleRateListener() {
        guard aggregateID != kAudioObjectUnknown, rateListenerBlock == nil else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleSampleRateChange()
        }
        var addr = nominalRateAddress
        AudioObjectAddPropertyListenerBlock(aggregateID, &addr, listenerQueue, block)
        rateListenerBlock = block
    }

    private func removeSampleRateListener() {
        guard let block = rateListenerBlock, aggregateID != kAudioObjectUnknown else {
            rateListenerBlock = nil
            return
        }
        var addr = nominalRateAddress
        AudioObjectRemovePropertyListenerBlock(aggregateID, &addr, listenerQueue, block)
        rateListenerBlock = nil
    }

    /// Runs on `listenerQueue` (never blocks it — the read is a plain
    /// property get, and the restart hops to main).
    private func handleSampleRateChange() {
        let device = aggregateID
        guard device != kAudioObjectUnknown else { return }
        guard let rate = AudioDeviceManager.nominalSampleRate(device) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isRunning, rate > 0,
                  abs(rate - self.sampleRate) > 0.5 else { return }
            EngineLog.log(String(format: "Nominal rate changed %.0f → %.0f Hz; restarting",
                                 self.sampleRate, rate))
            self.restart()
        }
    }

    /// Runs on `listenerQueue`. Debounces the burst of property changes a
    /// device switch produces, then evaluates on the main thread.
    private func scheduleDeviceChangeCheck() {
        deviceChangeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            DispatchQueue.main.async { self?.evaluateDeviceChange() }
        }
        deviceChangeWork = work
        listenerQueue.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func evaluateDeviceChange() {
        deviceListGeneration &+= 1
        guard isRunning else { return }
        if let selected = selectedOutput,
           !AudioDeviceManager.outputDevices().contains(where: { $0.uid == selected.uid }) {
            EngineLog.log("Selected output '\(selected.name)' disappeared; following system default")
            selectedOutput = nil
        }
        // Only restart when the effective route actually changed — our own
        // aggregate create/destroy also fires device-list notifications.
        let target = (selectedOutput ?? AudioDeviceManager.defaultOutputDevice())?.uid
        guard target != activeOutputUID else { return }
        EngineLog.log("Output route changed (\(activeOutputUID ?? "none") → \(target ?? "none")); restarting")
        restart()
    }

    // MARK: - Undo / redo (bands + preamp, slider drags coalesced)

    struct EQEditState: Equatable {
        var bands: [EQBand]
        var bandsB: [EQBand]
        /// 0 unless manual: the other modes calculate it, also from settings
        /// that undo leaves alone.
        var preamp: Float
        var headroomMode: HeadroomMode
        var referenceRate: Double?
    }

    private var currentEditState: EQEditState {
        EQEditState(bands: bands, bandsB: bandsB,
                    preamp: headroomMode == .manual ? preamp : 0, headroomMode: headroomMode,
                    referenceRate: referenceRate)
    }

    private func recordEditState() {
        history.recordEdit(currentEditState)
        canUndo = history.canUndo
        canRedo = history.canRedo
    }

    func undoEdit() {
        guard let state = history.undo(current: currentEditState) else { return }
        applyEditState(state)
    }

    func redoEdit() {
        guard let state = history.redo(current: currentEditState) else { return }
        applyEditState(state)
    }

    private func applyEditState(_ state: EQEditState) {
        let countChanged = state.bands.count != bands.count
            || state.bandsB.count != bandsB.count
        bands = state.bands
        bandsB = state.bandsB
        referenceRate = state.referenceRate
        if state.headroomMode != headroomMode { switchHeadroom(to: state.headroomMode) }
        if state.headroomMode == .manual { preamp = state.preamp }
        bandStructureChanged(countChanged: countChanged)
        canUndo = history.canUndo
        canRedo = history.canRedo
    }

    // MARK: - Band updates

    func applyBand(at index: Int) {
        applyAllBands()
    }

    func applyAllBands() {
        let setB = channelMode == .linked ? nil : bandsB
        if let biquad, !biquad.update(bandsA: bands, bandsB: setB, referenceRate: referenceRate), isRunning {
            // Section count changed (crossover type toggled) — rebuild chain.
            restart()
            recordEditState()
            return
        }
        updateHeadroom()
        recordEditState()
        scheduleSave()
    }

    /// Design the filters for this rate, or natively (nil). The bands keep
    /// their numbers; the running filters glide to their new response.
    func setReferenceRate(_ rate: Double?) {
        guard rate != referenceRate else { return }
        referenceRate = rate
        applyAllBands()
        if isRunning { logDesign() }
    }

    func setChannelMode(_ mode: ChannelMode) {
        guard mode != channelMode else { return }
        if channelMode == .linked {
            bandsB = bands   // start the second set from the current curve
        }
        channelMode = mode
        editingB = false
        if isRunning {
            restart()
            recordEditState()
        } else {
            applyAllBands()
        }
        scheduleSave()
    }

    func setCrossfeedMode(_ mode: CrossfeedMode) {
        guard mode != crossfeedMode else { return }
        crossfeedMode = mode
        if isRunning { restart() } else { updateHeadroom() }
        scheduleSave()
    }

    func setBalance(_ value: Float) {
        balance = value
        controls.balance = Double(value)
        scheduleSave()
    }

    /// Balance-calibration stimulus routing (pink noise replaces program
    /// audio on one channel while active).
    func setMeasureChannel(_ channel: MeasureChannel) {
        measureChannel = channel
        controls.measure = channel.rawValue
    }

    func setBypassed(_ on: Bool) {
        bypassed = on
        controls.bypassed = on
    }

    // MARK: - A/B comparison

    /// What a side of a comparison plays. Presets are copied, so nothing that
    /// happens to them later matters.
    enum ComparisonSource: Equatable {
        /// The EQ being edited, live.
        case current
        /// No preamp, EQ, FIR or crossfeed.
        case reference
        case preset(EQPreset)
    }

    struct ComparisonSetup: Equatable {
        var a: ComparisonSource, b: ComparisonSource
        var showingB = false
        /// Turn the louder side down to match.
        var matching = true
        /// Extra level of B, dB.
        var offsetDB: Float = 0

        var heard: ComparisonSource { showingB ? b : a }
    }

    static let comparisonOffsetRange: ClosedRange<Float> = -12...12

    /// Compare two sources, or change those being compared. The normal path
    /// goes on running underneath, so nothing restarts.
    func compare(_ a: ComparisonSource, _ b: ComparisonSource) {
        guard isRunning else { return }
        var setup = comparison ?? ComparisonSetup(a: a, b: b)
        guard comparison == nil || setup.a != a || setup.b != b else { return }
        setup.a = a
        setup.b = b
        comparison = setup
        attachComparison()
    }

    /// Back to the normal sound, exactly as it was.
    func endComparison() {
        guard comparison != nil else { return }
        comparison = nil
        activeComparison = nil
        ioCtx?.takeUnretainedValue().chain.compare(nil)
        EngineLog.log("Comparison ended")
    }

    /// End the comparison with the side being heard as the current EQ.
    func keepComparisonChoice() {
        guard let heard = comparison?.heard, heard != .reference else { return }
        endComparison()
        if case .preset(let preset) = heard {
            applyPreset(preset)
        }
    }

    func setComparison(showingB: Bool? = nil, matching: Bool? = nil, offsetDB: Float? = nil) {
        guard var setup = comparison else { return }
        if let showingB { setup.showingB = showingB }
        if let matching { setup.matching = matching }
        if let offsetDB {
            setup.offsetDB = min(max(offsetDB, Self.comparisonOffsetRange.lowerBound), Self.comparisonOffsetRange.upperBound)
        }
        comparison = setup
        updateComparisonControls()
    }

    /// The A/B button and ⌘B: the other side of the comparison, or bypass.
    func toggleAB() {
        if let comparison { setComparison(showingB: !comparison.showingB) } else { setBypassed(!bypassed) }
    }

    private func attachComparison() {
        guard let comparison, let chain = ioCtx?.takeUnretainedValue().chain else { return }
        activeComparison = nil
        comparisonReading = .init()
        refreshComparisonSettings()
        guard let a = comparisonStages(comparison.a, settings: comparisonControls.a),
              let b = comparisonStages(comparison.b, settings: comparisonControls.b) else {
            endComparison()
            errorMessage = "Cannot compare: not enough memory"
            return
        }
        let new = Comparison(a: a, b: b, liveLatency: firTaps == nil ? 0 : FIRConvolver.blockSize,
                             sampleRate: sampleRate, controls: comparisonControls)
        activeComparison = new
        chain.compare(new)
        EngineLog.log("Comparing A (\(comparison.a.logName)) with B (\(comparison.b.logName))")
    }

    /// A preset is heard as if it were applied: with the FIR stage, crossfeed
    /// and channel mode in use, which presets do not store.
    private func comparisonStages(_ source: ComparisonSource, settings: TonalStages.Settings) -> Comparison.Source? {
        switch source {
        case .current: return .live
        case .reference: return .reference
        case .preset(let preset):
            let bands = EQBand.sanitized(preset.bands)
            let convolver = firTaps.flatMap { FIRConvolver(impulseResponses: $0) }
            guard (convolver == nil) == (firTaps == nil),
                  let eq = BiquadEQ(bandsA: bands, bandsB: channelMode == .linked ? nil : bands,
                                    design: FilterDesign(sampleRate: sampleRate, referenceRate: preset.referenceRate))
            else { return nil }
            return .stages(tonalStages(eq: eq, convolver: convolver, settings: settings))
        }
    }

    /// The headroom a preset would get if it were applied.
    func comparisonSettings(_ source: ComparisonSource) -> TonalStages.Settings {
        guard case .preset(let preset) = source else { return .init() }
        var settings = TonalStages.Settings(preamp: Self.linear(dB: preamp), trimResets: controls.trimResets)
        if let p = preset.preamp, p.isFinite {
            settings.preamp = Self.linear(dB: min(max(p, -24), 24))
        } else if headroomMode == .auto {
            let bands = EQBand.sanitized(preset.bands)
            let peak = Headroom.peakGainDB(
                bands: bands, bandsB: bands, channelMode: channelMode, crossfeed: crossfeedMode, fir: firMagnitude,
                design: FilterDesign(sampleRate: sampleRate, referenceRate: preset.referenceRate))
            settings.preamp = Self.linear(dB: automaticPreamp(peakGainDB: peak))
        } else {
            settings.adaptiveCeiling = controls.adaptiveCeiling
        }
        return settings
    }

    /// After anything that changes how a side sounds: adjust its headroom and
    /// measure the loudness again.
    private func refreshComparisonSettings() {
        guard let comparison else { return }
        var new = comparisonControls
        new.a = comparisonSettings(comparison.a)
        new.b = comparisonSettings(comparison.b)
        if new != comparisonControls || comparison.a == .current || comparison.b == .current { new.restarts += 1 }
        comparisonControls = new
        updateComparisonControls()
    }

    private func updateComparisonControls() {
        guard let comparison else { return }
        var new = comparisonControls
        new.showingB = comparison.showingB
        new.matching = comparison.matching
        new.offsetDB = Double(comparison.offsetDB)
        comparisonControls = new
    }

    // MARK: - App mixer (per-app exception taps)

    /// Replace the desired exception set. Gain-only changes are applied live
    /// (atomic slot writes); membership changes restart the engine so taps
    /// and the global exclusion list are rebuilt (the proven restart path —
    /// no live tap/aggregate mutation).
    func setAppExceptions(_ new: [AppException]) {
        let capped = Array(new.prefix(16))
        // M2: this compares the incoming desired set against the previous
        // desired set (both `capped`/`appExceptions` are desired, never
        // filtered by tap success — see C1). It relies on AppMixer's stable
        // adjustOrder emission (tested invariant: gain-only changes don't
        // reorder); a reorder without a membership change would otherwise
        // look like a set change and restart needlessly.
        let sameSet = capped.count == appExceptions.count
            && zip(capped, appExceptions).allSatisfy {
                $0.bundleID == $1.bundleID && $0.objectIDs == $1.objectIDs
            }
        appExceptions = capped
        if sameSet {
            // Gain-only path: do NOT touch appExceptionRestartWork here. A
            // drag emits one membership-changing tick (schedules the 0.4 s
            // restart below) followed by a stream of gain-only ticks with
            // the same membership — cancelling the pending restart on each
            // of those leaves it permanently cancelled, so the engine never
            // rebuilds taps for the new set (observed live: apps=2 desired,
            // zero taps built, mixer silently non-functional). A pending
            // membership restart must survive gain-only writes: restart()
            // -> start() -> createTap() rebuilds `realized` from the latest
            // `appExceptions` (set just above on every call, including
            // gain-only ones) and reseeds the gain slots from it, so these slot
            // writes are never lost — merely superseded by the fuller
            // rebuild. Only a NEW membership change (the `else` branch
            // below) should cancel-and-replace the pending item.
            //
            // Write by REALIZED index (C1), not desired position — a
            // failed/dropped tap can make the two lists diverge in count.
            // For each tap that actually exists, look up its fresh gain by
            // bundleID in the incoming desired list.
            for (i, ex) in realized.enumerated() where i < RenderChain.appSlots {
                guard let match = capped.first(where: { $0.bundleID == ex.bundleID })
                else { continue }
                controls.appGains[i] = match.gainLinear
                realized[i].gainLinear = match.gainLinear
            }
            return
        }
        guard isRunning else { return }
        // I1: debounce membership-change restarts — coalesce bursts (e.g.
        // two resets 0.8 s apart observed live) into one restart instead of
        // one per sync, guarding against the stalled-aggregate gotcha from
        // rapid restarts. The work item reads engine state (appExceptions)
        // at fire time, which already holds the latest desired set, so a
        // superseded intermediate state is never acted on.
        EngineLog.log("App mixer: exception set changed (\(capped.map(\.bundleID).joined(separator: ","))) — scheduling restart")
        appExceptionRestartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning else { return }
            EngineLog.log("App mixer: restarting for exception set change")
            self.restart()
        }
        appExceptionRestartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    // MARK: - Device auto-profiles (preset per output device)

    var currentOutputUID: String? {
        // Prefer stored state — defaultOutputDevice() is a HAL query and this
        // is read from SwiftUI body evaluations (30 fps while meters run).
        selectedOutput?.uid ?? activeOutputUID
            ?? AudioDeviceManager.defaultOutputDevice()?.uid
    }

    func deviceProfile(forUID uid: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: "paraeq.deviceProfiles")
            as? [String: String])?[uid]
    }

    /// Assign (or clear, with nil) a preset to an output device.
    func assignDeviceProfile(presetID: String?, forUID uid: String) {
        var map = (UserDefaults.standard.dictionary(forKey: "paraeq.deviceProfiles")
            as? [String: String]) ?? [:]
        map[uid] = presetID
        UserDefaults.standard.set(map, forKey: "paraeq.deviceProfiles")
        EngineLog.log("Device profile for \(uid): \(presetID ?? "cleared")")
    }

    /// Export the active band set + preamp as EqualizerAPO ParametricEQ text.
    func exportEqualizerAPOText() -> String {
        var lines: [String] = []
        if let referenceRate {
            lines.append(AutoEQParser.referenceRatePrefix + String(format: " %.0f Hz", referenceRate))
            lines.append("# Other programs reproduce this curve exactly only at that rate.")
        } else {
            lines.append(AutoEQParser.referenceRatePrefix + " native")
        }
        // The adaptive trim depends on the music; the calculated preamp is
        // the fixed setting that comes closest.
        let exported = headroomMode == .adaptive ? automaticPreamp : preamp
        lines.append(String(format: "Preamp: %.1f dB", exported))
        var n = 1
        for b in activeBands where b.enabled {
            let code: String? = switch b.filterType {
            case .parametric: "PK"
            case .lowShelf: "LSC"
            case .highShelf: "HSC"
            case .lowPass: "LPQ"
            case .highPass: "HPQ"
            case .bandPass: "BP"
            case .bandStop: "NO"
            default: nil   // crossover cascades have no single-line APO form
            }
            guard let code else { continue }
            lines.append(String(
                format: "Filter %d: ON %@ Fc %.1f Hz Gain %.1f dB Q %.2f",
                n, code, b.frequency, b.gain, b.q))
            n += 1
        }
        return lines.joined(separator: "\n") + "\n"
    }

    func setGraphicEQ(_ nodes: [GraphicEQNode]?) {
        // Nodes arrive from imported text or persisted JSON — sanitize here
        // so every path is covered before FIR design.
        let clean = nodes.map(GraphicEQNode.sanitized)
        graphicEQNodes = (clean?.isEmpty ?? true) ? nil : clean
        firStageChanged()
        scheduleSave()
    }

    /// Load an impulse response audio file (converted to the engine rate when
    /// the engine starts, and again whenever that rate changes).
    func loadImpulseResponse(url: URL) {
        do {
            let ir = try IRLoader.load(url: url)
            impulseResponse = ir
            convertedIR = nil
            impulseResponseName = url.lastPathComponent
            EngineLog.log(String(format: "Loaded IR '%@' (%d samples at %.0f Hz)",
                                 url.lastPathComponent, ir.channels[0].count, ir.sampleRate))
            firStageChanged()
        } catch {
            errorMessage = "IR load failed: \(error.localizedDescription)"
            EngineLog.log("IR load failed: \(error)")
        }
    }

    func clearImpulseResponse() {
        impulseResponse = nil
        convertedIR = nil
        impulseResponseName = nil
        firStageChanged()
    }

    /// While stopped, the FIR stage's gain is unknown until the next start.
    private func firStageChanged() {
        if isRunning { restart() } else { firMagnitude = nil; updateHeadroom() }
    }

    /// Debounced persistence so a crash never loses more than ~1 s of edits.
    private var saveWork: DispatchWorkItem?
    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveState() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    func applyPreset(_ preset: EQPreset) {
        guard !preset.bands.isEmpty else { return }
        let oldCounts = (bands.count, bandsB.count)
        adopt(preset)
        let countChanged = bands.count != oldCounts.0
            || (channelMode != .linked && bandsB.count != oldCounts.1)
        bandStructureChanged(countChanged: countChanged)
    }

    /// Take over a preset's settings without touching the running engine.
    private func adopt(_ preset: EQPreset) {
        // Presets can come from imported files, the AutoEQ browser, or
        // persisted JSON — sanitize before anything reaches coefficient math.
        selectedPresetID = preset.id
        let newBands = EQBand.sanitized(preset.bands)
        bands = newBands
        bandsB = newBands
        referenceRate = preset.referenceRate
        if let reference = preset.reference, preset.referenceRate == nil {
            EngineLog.log("Preset '\(preset.name)' has an unknown reference rate "
                + "(\(reference.sampleRate) Hz, version \(reference.version)); using native design")
        }
        if let p = preset.preamp, p.isFinite {
            if headroomMode != .manual { switchHeadroom(to: .manual) }
            preamp = min(max(p, -24), 24)
        }
        resetTrim()     // it was found with the previous curve
    }

    /// The current curve was saved as this preset.
    func markSaved(as preset: EQPreset) {
        selectedPresetID = preset.id
        saveState()
    }

    /// At launch. Earlier versions saved only the curve, not which preset it
    /// came from.
    func restoreSelectedPreset(from presets: [EQPreset]) {
        let saved = UserDefaults.standard.string(forKey: "paraeq.selectedPreset")
        let preset = presets.first {
            if let saved { return $0.id == saved }
            return EQBand.sanitized($0.bands) == bands && $0.referenceRate == referenceRate
        }
        selectedPresetID = (preset ?? .flat).id
    }

    func setLayout(_ layout: BandLayout) {
        selectedPresetID = EQPreset.flat.id
        let countChanged = layout.frequencies.count != bands.count
            || layout.frequencies.count != bandsB.count
        bands = makeDefaultBands(layout)
        bandsB = makeDefaultBands(layout)
        bandStructureChanged(countChanged: countChanged)
    }

    /// Adds a band centered in the largest frequency gap, Q matched to it.
    func addBand() {
        activeBands.append(makeSuggestedBand(existing: activeBands))
        bandStructureChanged(countChanged: true)
    }

    func removeBand(at index: Int) {
        guard activeBands.count > 1, activeBands.indices.contains(index) else { return }
        activeBands.remove(at: index)
        bandStructureChanged(countChanged: true)
    }

    /// The biquad chain's section count is fixed at start; a band-count
    /// change while running needs an engine rebuild (~50 ms).
    private func bandStructureChanged(countChanged: Bool) {
        if countChanged, isRunning {
            restart()
            recordEditState()
        } else {
            applyAllBands()
        }
        saveState()
    }

    func setVolume(_ v: Float) {
        volume = v
        controls.volume = Double(v)
        scheduleSave()
    }

    private static func linear(dB: Float) -> Double { pow(10, Double(dB) / 20) }

    func setPreamp(_ dB: Float) {
        preamp = dB
        controls.preamp = Self.linear(dB: dB)
        refreshComparisonSettings()
        recordEditState()
        scheduleSave()
    }

    func setHeadroomMode(_ mode: HeadroomMode) {
        guard mode != headroomMode else { return }
        switchHeadroom(to: mode)
        updateHeadroom()
        recordEditState()
        scheduleSave()
    }

    private func switchHeadroom(to mode: HeadroomMode) {
        // Manual starts from the level that was playing.
        if headroomMode == .adaptive, mode == .manual {
            preamp = Float(20 * log10(heldTrim))
        }
        headroomMode = mode
        resetTrim()
    }

    func setHeadroomMargin(_ dB: Float) {
        headroomMargin = min(max(dB, Self.marginRange.lowerBound), Self.marginRange.upperBound)
        updateHeadroom()
        scheduleSave()
    }

    /// The limiter's delay line comes or goes, so the chain is rebuilt.
    func setOutputProtection(_ protection: OutputProtection) {
        guard protection != outputProtection else { return }
        outputProtection = protection
        if isRunning { restart() } else { updateHeadroom() }    // adaptive follows the ceiling
        scheduleSave()
    }

    func setTruePeakCeiling(_ dB: Float) {
        let range = TruePeakLimiter.ceilingRange
        truePeakCeilingDB = min(max(dB, range.lowerBound), range.upperBound)
        controls.truePeakCeiling = Self.linear(dB: truePeakCeilingDB)
        updateHeadroom()
        scheduleSave()
    }

    var latencyMs: Double { Double(latency) / sampleRate * 1000 }

    /// Adaptive headroom: forget the peaks so far and return to full level.
    func resetTrim() {
        heldTrim = 1
        controls.trim = 1
        controls.trimResets += 1
        refreshComparisonSettings()
    }

    func setShowSpectrum(_ on: Bool) {
        showSpectrum = on
        if !on {
            spectrumPre = []
            spectrumPost = []
        }
        scheduleSave()
    }

    /// The preamp that keeps a sine at any frequency at or below full scale,
    /// less the margin.
    private var automaticPreamp: Float { automaticPreamp(peakGainDB: peakGainDB) }

    private func automaticPreamp(peakGainDB: Double) -> Float {
        min(0, -(Float(peakGainDB) + headroomMargin))
    }

    /// Re-estimate the chain's gain and apply the headroom policy. Call after
    /// any change to the response, the rate or the policy.
    private func updateHeadroom() {
        peakGainDB = Headroom.peakGainDB(bands: bands, bandsB: bandsB, channelMode: channelMode,
                                         crossfeed: crossfeedMode, fir: firMagnitude, design: design)
        switch headroomMode {
        case .manual: break
        case .auto: preamp = automaticPreamp
        case .adaptive: preamp = 0
        }
        var new = controls
        new.preamp = Self.linear(dB: preamp)
        new.adaptiveCeiling = headroomMode == .adaptive
            ? (outputProtection == .truePeak ? controls.truePeakCeiling : Limiter.defaultCeiling)
                * Self.linear(dB: -headroomMargin) : 0
        if new != controls { controls = new }
        refreshComparisonSettings()
    }

    // MARK: - Persistence

    func saveState() {
        if let data = try? JSONEncoder().encode(bands) {
            UserDefaults.standard.set(data, forKey: "paraeq.bands")
        }
        if let data = try? JSONEncoder().encode(bandsB) {
            UserDefaults.standard.set(data, forKey: "paraeq.bandsB")
        }
        if let nodes = graphicEQNodes, let data = try? JSONEncoder().encode(nodes) {
            UserDefaults.standard.set(data, forKey: "paraeq.graphicEQ")
        } else {
            UserDefaults.standard.removeObject(forKey: "paraeq.graphicEQ")
        }
        UserDefaults.standard.set(selectedPresetID, forKey: "paraeq.selectedPreset")
        UserDefaults.standard.set(channelMode.rawValue, forKey: "paraeq.channelMode")
        UserDefaults.standard.set(crossfeedMode.rawValue, forKey: "paraeq.crossfeed")
        UserDefaults.standard.set(balance, forKey: "paraeq.balance")
        UserDefaults.standard.set(volume, forKey: "paraeq.volume")
        UserDefaults.standard.set(headroomMode.rawValue, forKey: "paraeq.headroomMode")
        // Versions up to 2.3 read this one.
        UserDefaults.standard.set(headroomMode != .manual, forKey: "paraeq.autoPreamp")
        UserDefaults.standard.set(headroomMargin, forKey: "paraeq.headroomMargin")
        UserDefaults.standard.set(outputProtection.rawValue, forKey: "paraeq.outputProtection")
        UserDefaults.standard.set(truePeakCeilingDB, forKey: "paraeq.truePeakCeiling")
        UserDefaults.standard.set(referenceRate ?? 0, forKey: "paraeq.referenceRate")
        UserDefaults.standard.set(showSpectrum, forKey: "paraeq.showSpectrum")
        if headroomMode == .manual { UserDefaults.standard.set(preamp, forKey: "paraeq.preamp") }
        UserDefaults.standard.set(selectedOutput?.uid ?? "", forKey: "paraeq.outputUID")
    }

    func loadState() {
        if let data = UserDefaults.standard.data(forKey: "paraeq.bands"),
           let saved = try? JSONDecoder().decode([EQBand].self, from: data),
           !saved.isEmpty { bands = saved }
        if let data = UserDefaults.standard.data(forKey: "paraeq.bandsB"),
           let saved = try? JSONDecoder().decode([EQBand].self, from: data),
           !saved.isEmpty { bandsB = saved } else { bandsB = bands }
        if let data = UserDefaults.standard.data(forKey: "paraeq.graphicEQ"),
           let nodes = try? JSONDecoder().decode([GraphicEQNode].self, from: data),
           !nodes.isEmpty { graphicEQNodes = nodes }
        if let raw = UserDefaults.standard.string(forKey: "paraeq.channelMode"),
           let mode = ChannelMode(rawValue: raw) { channelMode = mode }
        if let raw = UserDefaults.standard.string(forKey: "paraeq.crossfeed"),
           let mode = CrossfeedMode(rawValue: raw) { crossfeedMode = mode }
        balance = UserDefaults.standard.float(forKey: "paraeq.balance")
        if let v = UserDefaults.standard.object(forKey: "paraeq.volume") as? Float, v >= 0 { volume = v }
        headroomMode = Self.savedHeadroomMode(
            mode: UserDefaults.standard.string(forKey: "paraeq.headroomMode"),
            autoPreamp: UserDefaults.standard.object(forKey: "paraeq.autoPreamp") as? Bool)
        let margin = UserDefaults.standard.float(forKey: "paraeq.headroomMargin")
        if Self.marginRange.contains(margin) { headroomMargin = margin }
        // Settings from 2.3 have no protection or filter design. Whoever set
        // something up there keeps its sound; the defaults are for new curves.
        let upgrading = UserDefaults.standard.data(forKey: "paraeq.bands") != nil
        if let raw = UserDefaults.standard.string(forKey: "paraeq.outputProtection") {
            outputProtection = OutputProtection(rawValue: raw) ?? .limiter
        } else if upgrading {
            outputProtection = .limiter
        }
        if let ceiling = UserDefaults.standard.object(forKey: "paraeq.truePeakCeiling") as? Float,
           TruePeakLimiter.ceilingRange.contains(ceiling) { truePeakCeilingDB = ceiling }
        if let rate = UserDefaults.standard.object(forKey: "paraeq.referenceRate") as? Double {
            referenceRate = ReferenceRateInfo(sampleRate: rate).usableRate    // 0 = native
        } else if upgrading, bands != EQPreset.flat.bands || bandsB != EQPreset.flat.bands {
            referenceRate = nil
        }
        if UserDefaults.standard.object(forKey: "paraeq.showSpectrum") != nil {
            showSpectrum = UserDefaults.standard.bool(forKey: "paraeq.showSpectrum")
        }
        if headroomMode == .manual {
            preamp = UserDefaults.standard.float(forKey: "paraeq.preamp")
        }
        if let uid = UserDefaults.standard.string(forKey: "paraeq.outputUID"), !uid.isEmpty {
            selectedOutput = AudioDeviceManager.outputDevices().first { $0.uid == uid }
        }
        updateHeadroom()
    }

    /// Settings from before headroom modes only have the auto-preamp switch.
    /// Whichever version ran last decides between manual and not.
    static func savedHeadroomMode(mode: String?, autoPreamp: Bool?) -> HeadroomMode {
        let saved = mode.flatMap(HeadroomMode.init)
        guard let autoPreamp else { return saved ?? .auto }
        if !autoPreamp { return .manual }
        return saved == .adaptive ? .adaptive : .auto
    }

    // MARK: - Peak meter polling

    /// Called by each view hosting the UI when it appears on or leaves the
    /// screen. Main thread only.
    func setHost(_ id: ObjectIdentifier, visible: Bool) {
        switch visibleHosts.set(id, visible: visible) {
        case .firstShown: publishMeters()   // don't wait for the next tick
        case .lastHidden: clearMeterDisplay()
        case nil: break
        }
    }

    /// One meter tick: levels always advance (the status log needs them), the
    /// display only while someone can see it.
    func updateMeters(_ levels: RenderChain.Levels) {
        peakMeter.update(rawL: levels.peakL, rawR: levels.peakR)
        gainMeter.update(levels)
        if !visibleHosts.isEmpty { publishMeters() }
    }

    private func publishMeters() {
        peakL = peakMeter.left
        peakR = peakMeter.right
        if gainReading != gainMeter.reading { gainReading = gainMeter.reading }
        if showSpectrum, let tap = spectrumTap {
            (spectrumPre, spectrumPost) = tap.analyze(frequencies: spectrumFreqs)
        }
    }

    private func clearMeterDisplay() {
        peakL = 0; peakR = 0
        gainReading = GainMeter.Reading()
        spectrumPre = []; spectrumPost = []
        spectrumTap?.resetSmoothing()
    }

    private func startMeterTimer() {
        meterTicks = 0
        // .common keeps meters/spectrum updating during menu tracking and
        // slider drags (.default-only timers pause in those run-loop modes).
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self, let ptr = self.levelsPtr else { return }
            let levels = ptr.pointee
            ptr.pointee = .init(trim: levels.trim)
            // Until the first callback there is no trim to remember.
            if self.headroomMode == .adaptive,
               (self.ioCtx?.takeUnretainedValue().callbackCount ?? 0) > 0 {
                self.heldTrim = Double(levels.trim)
            }
            self.updateMeters(levels)
            if let c = self.activeComparison, case let new = c.reading, new != self.comparisonReading {
                self.comparisonReading = new
            }
            self.ioCtx?.takeUnretainedValue().chain.releaseFinishedComparisons()
            self.meterTicks += 1
            // Callbacks flowing again → future stalls get a fresh watchdog retry.
            if self.watchdogRetried, let ctx = self.ioCtx?.takeUnretainedValue(),
               ctx.callbackCount > 0 {
                self.watchdogRetried = false
            }
            if self.meterTicks % 300 == 0, let ctx = self.ioCtx?.takeUnretainedValue() {
                let gain = self.gainMeter.reading
                var extra = ""
                if self.outputProtection == .truePeak {
                    extra += String(format: " tpIn=%.1f tpOut=%.1f", gain.truePeakInDB, gain.truePeakOutDB)
                }
                if let c = self.comparison {
                    extra += String(format: " compare=%@ match=%.1f/%@", c.showingB ? "B" : "A",
                                    self.comparisonReading.matchDB, "\(self.comparisonReading.phase)")
                }
                EngineLog.log(String(format: "status: callbacks=%llu peakL=%.3f peakR=%.3f apps=%d "
                                     + "demand=%.1f limit=%.1f trim=%.1f clipped=%d%@",
                                     ctx.callbackCount, self.peakMeter.left, self.peakMeter.right,
                                     self.appExceptions.count, gain.demandDB, gain.limitingDB, gain.trimDB,
                                     self.gainMeter.clippedSamples, extra))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer
    }

    // MARK: - Teardown

    private func teardown() {
        removeSampleRateListener()
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
                self.procID = nil
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        for id in exceptionTapIDs { AudioHardwareDestroyProcessTap(id) }
        exceptionTapIDs = []
        exceptionTapUUIDs = []
        realized = []
        ioCtx?.release(); ioCtx = nil
        spectrumTap = nil
        biquad = nil
        activeComparison = nil
        latency = 0
        if let p = levelsPtr { p.deallocate(); levelsPtr = nil }
        measureChannel = .off
        controls.measure = 0
    }

    private func check(_ status: OSStatus) throws {
        guard status == noErr else { throw EngineError.osStatus(status) }
    }

    enum EngineError: LocalizedError {
        case noAudioUnit
        case noOutputDevice
        case unsupportedFormat
        case tapDenied(OSStatus)
        case osStatus(OSStatus)

        var errorDescription: String? {
            switch self {
            case .noAudioUnit: "Could not create EQ processor"
            case .noOutputDevice: "No output device available"
            case .unsupportedFormat: "This output device uses an audio format ParaEQ does not support"
            case .tapDenied(let s):
                "Could not tap system audio (error \(s)). Check System Settings → "
                + "Privacy & Security → Screen & System Audio Recording."
            case .osStatus(let s): "Audio error \(s)"
            }
        }
    }
}

extension AudioEngine.ComparisonSource {
    fileprivate var logName: String {
        switch self {
        case .current: "current EQ"
        case .reference: "reference"
        case .preset(let p): "preset '\(p.name)'"
        }
    }
}
