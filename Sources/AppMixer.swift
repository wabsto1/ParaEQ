import AppKit
import CoreAudio
import Foundation
import Observation

/// One user-visible application in the mixer: an app-level grouping of HAL
/// process objects (an app may own several audio-producing processes).
struct AudioApp: Identifiable, Equatable {
    var id: String { bundleID }
    let bundleID: String
    let name: String
    let objectIDs: [AudioObjectID]
    let isPlaying: Bool
}

/// Persisted per-app mixer state, keyed by bundle ID.
struct AppMixerSetting: Codable, Equatable {
    var gainDB: Float = 0      // -60 ... +6; <= -59.5 renders as -inf
    var muted: Bool = false

    var isNeutral: Bool { !muted && abs(gainDB) < 0.05 }
    var linearGain: Double {
        if muted || gainDB <= -59.5 { return 0 }
        return pow(10, Double(gainDB) / 20)
    }
}

/// What the engine must build a dedicated tap for: one adjusted app.
struct AppException: Equatable {
    let bundleID: String
    let objectIDs: [AudioObjectID]
    var gainLinear: Double
}

/// Mixer policy + state. Decides which apps need exception taps and when a
/// neutral app's tap may be reclaimed (grace period against slider wiggling).
/// Pure with respect to time — `now` is always a parameter — so every rule
/// is unit-testable. Engine/directory wiring is added in a later task.
@Observable
final class AppMixer {
    /// Fixed IOCtx gain slots; also the exception-tap cap.
    static let maxExceptions = 16
    /// How long a back-to-neutral app keeps its tap before teardown.
    static let graceSeconds: TimeInterval = 30

    private(set) var settings: [String: AppMixerSetting]
    /// bundleID → when its grace period ends (set on return to neutral).
    private var graceDeadlines: [String: Date] = [:]
    /// Adjustment order; keeps exception order stable across gain changes.
    private var adjustOrder: [String] = []

    @ObservationIgnored private weak var engine: AudioEngine?
    @ObservationIgnored private(set) var directory: AppAudioDirectory?
    @ObservationIgnored private var saveWork: DispatchWorkItem?
    @ObservationIgnored private var graceWork: DispatchWorkItem?
    private static let defaultsKey = "paraeq.appMixer"

    init(settings: [String: AppMixerSetting] = [:]) {
        self.settings = settings
        adjustOrder = Array(settings.keys).sorted()
    }

    convenience init(engine: AudioEngine?, directory: AppAudioDirectory?) {
        var loaded: [String: AppMixerSetting] = [:]
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let saved = try? JSONDecoder().decode(
               [String: AppMixerSetting].self, from: data) {
            loaded = saved
        }
        self.init(settings: loaded)
        self.engine = engine
        self.directory = directory
        // I5: AudioEngine flushes its own debounced save on quit; AppMixer's
        // 1 s save debounce (scheduleSave) needs the same guard or a
        // last-second edit before quit is silently lost.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil, queue: .main
        ) { [weak self] _ in self?.savePendingNow() }
        // Set onChange BEFORE start(): start() kicks its first refresh via
        // `queue.async` (queue-confined, HAL-backed), which always publishes
        // asynchronously later on .main — never synchronously inside
        // start() itself. So there is no window between start() and this
        // assignment in which a refresh could complete and publish
        // unobserved; wiring the callback first is just belt-and-suspenders
        // (and reads more clearly as "observe, then start observing").
        directory?.onChange = { [weak self] in self?.appsChanged() }
        directory?.start()
        sync()
    }

    var slotsFull: Bool {
        settings.values.filter { !$0.isNeutral }.count >= Self.maxExceptions
    }

    func setting(for bundleID: String) -> AppMixerSetting {
        settings[bundleID] ?? AppMixerSetting()
    }

    func setGain(_ dB: Float, for bundleID: String) {
        var s = setting(for: bundleID)
        s.gainDB = min(max(dB, -60), 6)
        apply(s, for: bundleID)
        sync()
    }

    func setMuted(_ on: Bool, for bundleID: String) {
        var s = setting(for: bundleID)
        s.muted = on
        apply(s, for: bundleID)
        sync()
    }

    /// Remove the app's setting entirely (unpin); tap reclaimed immediately.
    func reset(_ bundleID: String) {
        settings[bundleID] = nil
        graceDeadlines[bundleID] = nil
        adjustOrder.removeAll { $0 == bundleID }
        sync()
    }

    private func apply(_ s: AppMixerSetting, for bundleID: String) {
        // I2: a neutral write for a bundleID with no existing setting is a
        // no-op — nothing changed, so record nothing (no settings entry, no
        // grace deadline, no exception, no persistence). A neutral write on
        // an EXISTING non-neutral setting falls through below unchanged
        // (entry stays, grace arms) — that's a real return-to-neutral.
        if s.isNeutral && settings[bundleID] == nil { return }
        settings[bundleID] = s
        if !adjustOrder.contains(bundleID) { adjustOrder.append(bundleID) }
        if s.isNeutral {
            if graceDeadlines[bundleID] == nil {
                graceDeadlines[bundleID] = Date().addingTimeInterval(Self.graceSeconds)
            }
        } else {
            graceDeadlines[bundleID] = nil
        }
    }

    /// The exceptions the engine should have right now. Order follows first
    /// adjustment, so it is stable across gain changes (gain-only updates
    /// must not trigger an engine restart) — and stable across a non-neutral
    /// app transitioning into (or out of) its grace period, as long as
    /// membership in the returned set doesn't change; only actual
    /// membership changes (add/drop) may reorder the list.
    ///
    /// Two-pass priority, membership only: non-neutral (actually adjusted)
    /// apps always claim a slot first, in `adjustOrder`; grace holdovers
    /// (neutral apps still inside their teardown window) fill only the
    /// slots left over. This keeps the cap consistent with `slotsFull` — a
    /// fresh adjustment can be dropped only when 16 OTHER non-neutral
    /// adjustments already exist, never preempted by an old app coasting
    /// through its grace period. Once membership is decided, the returned
    /// array is built with a single walk over `adjustOrder`, so relative
    /// order is preserved for every app whose membership didn't change.
    func desiredExceptions(apps: [AudioApp], now: Date) -> [AppException] {
        func exception(for bundleID: String) -> AppException? {
            guard let s = settings[bundleID],
                  let app = apps.first(where: { $0.bundleID == bundleID })
            else { return nil }
            return AppException(
                bundleID: bundleID, objectIDs: app.objectIDs,
                gainLinear: s.linearGain)
        }

        var members: Set<String> = []
        for bundleID in adjustOrder {
            guard members.count < Self.maxExceptions,
                  let s = settings[bundleID], !s.isNeutral
            else { continue }
            members.insert(bundleID)
        }
        for bundleID in adjustOrder {
            guard members.count < Self.maxExceptions,
                  let s = settings[bundleID], s.isNeutral,
                  let deadline = graceDeadlines[bundleID], now < deadline
            else { continue }
            members.insert(bundleID)
        }

        var result: [AppException] = []
        for bundleID in adjustOrder {
            guard members.contains(bundleID), let ex = exception(for: bundleID)
            else { continue }
            result.append(ex)
        }
        return result
    }

    /// Earliest pending grace deadline (for scheduling a resync).
    func nextGraceDeadline(now: Date) -> Date? {
        graceDeadlines.values.filter { $0 > now }.min()
    }

    /// I4: reclaim settings whose grace period has fully elapsed AND are
    /// still neutral, so a dead row doesn't pin a `settings` entry (and its
    /// persistence) forever. A setting that was re-adjusted during grace is
    /// non-neutral and its deadline was already cleared by `apply`, so it's
    /// never touched here. `now` is a parameter (like `desiredExceptions`)
    /// so this is directly unit-testable without waiting on the real clock.
    func expireGrace(now: Date) {
        for (bundleID, deadline) in graceDeadlines where deadline <= now {
            graceDeadlines[bundleID] = nil
            if let s = settings[bundleID], s.isNeutral {
                settings[bundleID] = nil
                adjustOrder.removeAll { $0 == bundleID }
            }
        }
    }

    // MARK: - Wiring: engine sync, persistence, display list

    /// Rows for the UI: apps currently playing audio, plus apps the user has
    /// adjusted — those stay pinned (directory order) when they go silent,
    /// or as placeholders (sorted bundleID order) when absent entirely.
    var displayApps: [AudioApp] {
        displayApps(from: directory?.apps ?? [])
    }

    /// Pure filter, testable without a live `AppAudioDirectory`. `apps` is
    /// the full unfiltered directory snapshot.
    func displayApps(from apps: [AudioApp]) -> [AudioApp] {
        let visible = apps.filter { $0.isPlaying || settings[$0.bundleID] != nil }
        let visibleIDs = Set(visible.map(\.bundleID))
        let pinned = settings.keys
            .filter { !visibleIDs.contains($0) }
            .sorted()
            .map { AudioApp(bundleID: $0, name: displayName(for: $0),
                            objectIDs: [], isPlaying: false) }
        return visible + pinned
    }

    private func displayName(for bundleID: String) -> String {
        bundleID.components(separatedBy: ".").last ?? bundleID
    }

    /// Directory changed (apps appeared/vanished, playback state flipped).
    /// Must be called on the main thread.
    func appsChanged() {
        assert(Thread.isMainThread)
        sync()
    }

    /// Recompute desired exceptions and push to the engine; reschedule the
    /// grace-expiry resync.
    ///
    /// Mutators (setGain, setMuted, reset), appsChanged(), and sync() must
    /// all be called on the main thread. Grace-period and save work items
    /// are scheduled on .main to re-enter there.
    private func sync() {
        assert(Thread.isMainThread)
        let now = Date()
        expireGrace(now: now)
        let apps = directory?.apps ?? []
        engine?.setAppExceptions(desiredExceptions(apps: apps, now: now))
        graceWork?.cancel()
        if let deadline = nextGraceDeadline(now: now) {
            let work = DispatchWorkItem { [weak self] in self?.sync() }
            graceWork = work
            // M3: the +0.5 s slack guarantees the work item fires strictly
            // after `deadline`, so nextGraceDeadline's `$0 > now` filter (and
            // desiredExceptions' `now < deadline` grace check) has already
            // tipped over by the time this runs — no repeated near-miss
            // rescheduling right at the boundary.
            DispatchQueue.main.asyncAfter(
                deadline: .now() + deadline.timeIntervalSince(now) + 0.5,
                execute: work)
        }
        scheduleSave()
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.savePendingNow() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    func savePendingNow() {
        saveWork?.cancel()
        if settings.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.defaultsKey)
        } else if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}
