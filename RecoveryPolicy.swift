import Foundation

/// Distinguish an initial stream of exact digital zeros from a quiet microphone.
/// Once a real sample arrives, later silence is normal and never triggers repair.
struct InputSignalProgress {
    private var firstZero: TimeInterval?
    private(set) var receivedSignal = false
    mutating func record(nonzero: Bool?, at time: TimeInterval) {
        if nonzero == true { receivedSignal = true; firstZero = nil }
        else if nonzero == false && !receivedSignal { firstZero = firstZero ?? time }
        else { firstZero = nil }
    }
    func zeroDuration(at time: TimeInterval) -> TimeInterval {
        firstZero.map { max(0, time - $0) } ?? 0
    }
}

/// A reconnect may advertise its input before Bluetooth actually delivers audio.
/// Repair only initial all-zero streams, at most twice per source/connection cycle.
struct InputRecoveryPolicy {
    private var sourceID: String?
    private(set) var attempts = 0
    private var nextAttempt: TimeInterval = 0
    mutating func beginSource(_ id: String) {
        if sourceID != id { self = Self(); sourceID = id }
    }
    mutating func shouldRestart(zeroDuration: TimeInterval, now: TimeInterval, muted: Bool) -> Bool {
        guard sourceID != nil, !muted, zeroDuration >= 4, attempts < 2, now >= nextAttempt else { return false }
        attempts += 1; nextAttempt = now + 12
        return true
    }
}

/// A lock notification can arrive before the window server updates its snapshot.
/// Keep the notification latched until an unlock, and independently require an
/// unlocked foreground session at launch, wake and before resuming capture.
struct SessionPrivacy {
    enum Event { case refresh, lock, unlock, resign, activate }
    private var lockNotified = false
    private var inactive = false
    private(set) var paused = false

    mutating func update(_ event: Event, unlockedOnConsole: Bool) {
        switch event {
        case .lock: lockNotified = true
        case .unlock: lockNotified = false
        case .resign: inactive = true
        case .activate: inactive = false
        case .refresh: break
        }
        paused = lockNotified || inactive || !unlockedOnConsole
    }
}

/// The saved preference survives temporary hardware loss. Fallback is session-only.
struct KeepAliveIntent {
    enum Readiness: Equatable { case stopped, sleeping, locked, idle, missingDevice, needsPermission, ready(String) }
    var selectedID: String?
    private(set) var fallbackID: String?
    private(set) var recovering = false
    private(set) var systemSyncID: String?
    private var pendingSystemChoice: (id: String, since: TimeInterval)?
    private var lastAvailableIDs: Set<String>?
    var currentID: String? { fallbackID ?? selectedID }
    var requested = false
    var sleeping = false
    var displaysAsleep = false
    var privacy = SessionPrivacy()
    static let idleLimit: TimeInterval = 10 * 60
    private(set) var idle = false
    var restricted: Bool { sleeping || displaysAsleep || privacy.paused }
    var paused: Bool { restricted || idle }
    mutating func updateIdle(seconds: TimeInterval, readerActive: @autoclosure () -> Bool?) {
        guard requested, !restricted, seconds.isFinite, seconds >= Self.idleLimit else {
            idle = false
            return
        }
        if !enhancement { idle = true }
        else if let reading = readerActive() { idle = !reading }
    }
    private(set) var enhancement = false

    mutating func selectDevice(_ id: String) {
        selectedID = id; fallbackID = nil; recovering = false
        systemSyncID = nil; pendingSystemChoice = nil
    }
    mutating func setEnhancement(_ enabled: Bool) {
        enhancement = enabled
        if enabled { requested = true; systemSyncID = nil }
        else if requested, let fallbackID { systemSyncID = fallbackID }
        pendingSystemChoice = nil
    }
    mutating func setRequested(_ enabled: Bool) {
        requested = enabled
        if !enabled {
            idle = false
            enhancement = false; fallbackID = nil; recovering = false
            systemSyncID = nil; pendingSystemChoice = nil
        }
    }

    init(selectedID: String? = nil, restoreOnLaunch: Bool = false, wasRequested: Bool = false) {
        self.selectedID = selectedID
        requested = restoreOnLaunch && wasRequested && selectedID != nil
    }

    /// Fallbacks are physical inputs only. Caller supplies the usage-sorted list.
    struct Device {
        let id: String
        var isVirtual = false
        var isBuiltIn = false
    }
    static func fallbackOrder(_ devices: [Device], systemID: String?) -> [String] {
        let physical = devices.filter { !$0.isVirtual && $0.id != "BlackHole2ch_UID" }
        return physical.filter { $0.id == systemID }.map(\.id)
            + physical.filter { $0.id != systemID && $0.isBuiltIn }.map(\.id)
            + physical.filter { $0.id != systemID && !$0.isBuiltIn }.map(\.id)
    }

    /// Debounce external route changes: macOS can switch its default before the
    /// Bluetooth disconnect notification arrives. Do not forget the original mic.
    private mutating func followStableSystemChoice(_ current: String, now: TimeInterval) {
        systemSyncID = nil
        guard let pending = pendingSystemChoice, pending.id == current else {
            pendingSystemChoice = (current, now); return
        }
        if now - pending.since >= 0.5 { selectDevice(current) }
    }

    mutating func reconcileInput(_ current: String?, previous: String?, availableIDs: Set<String>,
                                 fallbackIDs: [String], now: TimeInterval) {
        guard !paused else { pendingSystemChoice = nil; return }
        let topologyChanged = lastAvailableIDs != availableIDs
        defer { lastAvailableIDs = availableIDs }
        if !requested {
            fallbackID = nil; recovering = false; systemSyncID = nil; pendingSystemChoice = nil
            if let current, availableIDs.contains(current) { selectedID = current }
            return
        }
        let preferredAvailable = selectedID.map(availableIDs.contains) == true
        if preferredAvailable && recovering {
            // Return wins over macOS still reporting the temporary fallback.
            fallbackID = nil; recovering = false; pendingSystemChoice = nil
            systemSyncID = enhancement ? nil : selectedID
        } else if !preferredAvailable {
            let wasRecovering = recovering
            recovering = true
            if !wasRecovering { pendingSystemChoice = nil }
            if let fallbackID, availableIDs.contains(fallbackID) {
                // A later explicit system selection may replace the preference.
                // Automatic defaults caused by another disconnect do not.
                if !enhancement, let current, current != fallbackID, availableIDs.contains(current),
                   fallbackIDs.contains(current), previous.map(availableIDs.contains) == true,
                   wasRecovering, !topologyChanged, (current != previous || pendingSystemChoice?.id == current) {
                    followStableSystemChoice(current, now: now)
                } else {
                    pendingSystemChoice = nil
                    // Ignore automatic route churn from an unrelated device
                    // arriving, but keep normal dictation on our chosen fallback.
                    if !enhancement, topologyChanged, current != fallbackID { systemSyncID = fallbackID }
                }
            } else {
                fallbackID = fallbackIDs.first(where: availableIDs.contains)
                pendingSystemChoice = nil
                systemSyncID = enhancement ? nil : fallbackID
            }
        } else if !enhancement, let current, availableIDs.contains(current), current != selectedID,
                  current != previous || pendingSystemChoice?.id == current {
            followStableSystemChoice(current, now: now)
        } else { pendingSystemChoice = nil }
        if enhancement || systemSyncID == current { systemSyncID = nil }
    }
    mutating func didSyncSystemInput(_ id: String) {
        if systemSyncID == id { systemSyncID = nil }
    }
    func readiness(availableIDs: Set<String>, authorized: Bool) -> Readiness {
        guard requested else { return .stopped }
        guard !sleeping && !displaysAsleep else { return .sleeping }
        guard !privacy.paused else { return .locked }
        guard !idle else { return .idle }
        guard authorized else { return .needsPermission }
        guard let id = currentID, availableIDs.contains(id) else { return .missingDevice }
        return .ready(id)
    }
}

/// Invalidates work queued before Stop, sleep, disconnect, or another start attempt.
final class CaptureGeneration {
    private let lock = NSLock()
    private var value = 0
    @discardableResult func advance() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1; return value
    }
    func contains(_ ticket: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return value == ticket
    }
}

func runRecoveryTests() {
    var signal = InputSignalProgress()
    signal.record(nonzero: false, at: 1)
    assert(signal.zeroDuration(at: 6) == 5)
    signal.record(nonzero: nil, at: 6) // Unsupported PCM is not evidence of silence.
    assert(signal.zeroDuration(at: 10) == 0)
    signal.record(nonzero: false, at: 11)
    signal.record(nonzero: true, at: 12) // Even a tiny valid sample counts.
    signal.record(nonzero: false, at: 20)
    assert(signal.zeroDuration(at: 100) == 0) // Natural pauses must not restart capture.
    var repair = InputRecoveryPolicy()
    repair.beginSource("airpods")
    assert(!repair.shouldRestart(zeroDuration: 3.9, now: 4, muted: false))
    assert(!repair.shouldRestart(zeroDuration: 5, now: 5, muted: true))
    assert(repair.attempts == 0)
    assert(repair.shouldRestart(zeroDuration: 5, now: 5, muted: false))
    repair.beginSource("airpods") // An automatic restart does not replenish its budget.
    assert(!repair.shouldRestart(zeroDuration: 5, now: 12, muted: false))
    assert(repair.shouldRestart(zeroDuration: 5, now: 17, muted: false))
    assert(!repair.shouldRestart(zeroDuration: 5, now: 100, muted: false))
    repair.beginSource("built-in")
    repair.beginSource("airpods")
    assert(repair.attempts == 0 && repair.shouldRestart(zeroDuration: 5, now: 110, muted: false))
    print("PASS: exact-zero startup detection, quiet-signal passage, mute protection and bounded reconnect repair")
    let mic = "bluetooth-mic-A", other = "usb-mic-B"
    var intent = KeepAliveIntent(selectedID: mic)
    func readiness(_ ids: Set<String> = ["bluetooth-mic-A"], authorized: Bool = true) -> KeepAliveIntent.Readiness {
        intent.readiness(availableIDs: ids, authorized: authorized)
    }
    assert(readiness() == .stopped)
    intent.requested = true
    assert(readiness() == .ready(mic))
    intent.sleeping = true
    assert(readiness() == .sleeping)
    intent.sleeping = false
    assert(readiness() == .ready(mic))
    assert(readiness([other]) == .missingDevice) // No fallback has been reconciled yet.
    assert(readiness([]) == .missingDevice)
    assert(readiness([other, mic]) == .ready(mic))
    intent.sleeping = true
    intent.requested = false // Manual stop during suspension cancels all recovery.
    intent.sleeping = false
    assert(readiness() == .stopped)
    intent.requested = true
    assert(readiness(authorized: false) == .needsPermission)
    assert(readiness() == .ready(mic))
    for restore in [false, true] {
        for previous in [false, true] {
            let launched = KeepAliveIntent(selectedID: mic, restoreOnLaunch: restore, wasRequested: previous)
            assert(launched.requested == (restore && previous))
        }
    }
    assert(!KeepAliveIntent(restoreOnLaunch: true, wasRequested: true).requested)
    let builtin = "built-in", virtual = "BlackHole2ch_UID", spare = "usb-spare"
    let devices = [KeepAliveIntent.Device(id: virtual, isVirtual: true),
                   KeepAliveIntent.Device(id: other), KeepAliveIntent.Device(id: builtin, isBuiltIn: true),
                   KeepAliveIntent.Device(id: mic), KeepAliveIntent.Device(id: spare)]
    assert(KeepAliveIntent.fallbackOrder(devices, systemID: virtual) == [builtin, other, mic, spare])
    assert(KeepAliveIntent.fallbackOrder(devices, systemID: other) == [other, builtin, mic, spare])
    // Even a misreported BlackHole transport must never be an automatic source.
    assert(KeepAliveIntent.fallbackOrder([.init(id: virtual)], systemID: virtual).isEmpty)
    var clock: TimeInterval = 0
    func route(_ target: inout KeepAliveIntent, _ system: String?, _ previous: String?, _ ids: Set<String>) {
        clock += 1
        let physical = devices.filter { ids.contains($0.id) }
        target.reconcileInput(system, previous: previous, availableIDs: ids,
                              fallbackIDs: KeepAliveIntent.fallbackOrder(physical, systemID: system), now: clock)
    }
    var routing = KeepAliveIntent(selectedID: mic)
    route(&routing, other, nil, [mic, other, builtin])
    assert(routing.selectedID == other) // Stopped selection reflects macOS.
    routing.setRequested(true)
    route(&routing, mic, other, [mic, other, builtin])
    assert(routing.selectedID == other) // Route changes settle before following.
    route(&routing, mic, mic, [mic, other, builtin])
    assert(routing.selectedID == mic)
    // The system fallback may arrive BEFORE the disconnect notification.
    route(&routing, builtin, mic, [mic, other, builtin])
    assert(routing.selectedID == mic)
    route(&routing, builtin, builtin, [other, builtin])
    assert(routing.selectedID == mic && routing.fallbackID == builtin && routing.recovering)
    assert(routing.readiness(availableIDs: [other, builtin], authorized: true) == .ready(builtin))
    // A newly reconnected *different* device must not replace the return target.
    route(&routing, spare, builtin, [other, builtin, spare])
    assert(routing.currentID == builtin && routing.selectedID == mic)
    assert(routing.systemSyncID == builtin)
    routing.didSyncSystemInput(builtin)
    route(&routing, builtin, spare, [other, builtin, spare])
    // Hold a working fallback, even if the ranked order changes.
    assert(routing.currentID == builtin)
    route(&routing, other, builtin, [other])
    assert(routing.currentID == other && routing.selectedID == mic)
    route(&routing, other, other, [mic, other, builtin])
    assert(routing.currentID == mic && !routing.recovering && routing.systemSyncID == mic)
    routing.didSyncSystemInput(mic)
    assert(routing.systemSyncID == nil)
    // Disconnect notification can also arrive BEFORE the default changes.
    route(&routing, mic, mic, [builtin, other])
    assert(routing.fallbackID == builtin && routing.systemSyncID == builtin)
    route(&routing, mic, mic, [builtin, other])
    assert(routing.systemSyncID == builtin) // Failed system sync remains retryable.
    routing.didSyncSystemInput(builtin)
    route(&routing, builtin, mic, [builtin, other])
    assert(routing.systemSyncID == nil)
    // Manual selection of the current fallback cancels automatic return.
    routing.selectDevice(builtin)
    route(&routing, builtin, builtin, [mic, builtin, other])
    assert(routing.selectedID == builtin && routing.fallbackID == nil)
    // A deliberate later change in System Settings has the same effect.
    routing.selectDevice(mic)
    route(&routing, builtin, mic, [builtin, other])
    route(&routing, other, builtin, [builtin, other])
    route(&routing, other, other, [builtin, other])
    assert(routing.selectedID == other && !routing.recovering)
    route(&routing, other, other, [mic, builtin, other])
    assert(routing.currentID == other)

    // No physical fallback: retain the original preference and wait safely.
    routing.selectDevice(mic)
    route(&routing, virtual, other, [virtual])
    assert(routing.recovering && routing.fallbackID == nil)
    assert(routing.readiness(availableIDs: [virtual], authorized: true) == .missingDevice)
    route(&routing, virtual, virtual, [virtual, builtin])
    assert(routing.currentID == builtin)
    assert(routing.readiness(availableIDs: [virtual, builtin], authorized: false) == .needsPermission)
    routing.sleeping = true
    route(&routing, other, builtin, [mic, other])
    assert(routing.selectedID == mic && routing.fallbackID == builtin)
    assert(routing.readiness(availableIDs: [mic, other], authorized: true) == .sleeping)
    routing.sleeping = false
    route(&routing, other, other, [mic, other])
    assert(routing.currentID == mic && routing.systemSyncID == mic)
    routing.setRequested(false)
    route(&routing, other, other, [mic, other])
    assert(!routing.recovering && routing.systemSyncID == nil)
    assert(routing.readiness(availableIDs: [mic, other], authorized: true) == .stopped)

    // Boost changes its physical source while leaving a system BlackHole route
    // alone. Reconnect, fallback chains and repeated cycles preserve the options.
    var boostRouting = KeepAliveIntent(selectedID: mic)
    boostRouting.setEnhancement(true)
    for _ in 0..<3 {
        route(&boostRouting, virtual, virtual, [mic, builtin, virtual])
        assert(boostRouting.currentID == mic && boostRouting.systemSyncID == nil)
        route(&boostRouting, virtual, virtual, [builtin, virtual])
        assert(boostRouting.currentID == builtin && boostRouting.systemSyncID == nil)
        assert(boostRouting.requested && boostRouting.enhancement && boostRouting.selectedID == mic)
    }
    boostRouting.setEnhancement(false)
    assert(boostRouting.systemSyncID == builtin && boostRouting.requested)
    boostRouting.setRequested(false)
    route(&boostRouting, builtin, virtual, [mic, builtin, virtual])
    assert(!boostRouting.requested && !boostRouting.enhancement && !boostRouting.recovering)
    // Preferences persisted during fallback retain the original device UID.
    let relaunched = KeepAliveIntent(selectedID: mic, restoreOnLaunch: true, wasRequested: true)
    var restored = relaunched
    route(&restored, builtin, nil, [builtin])
    assert(restored.selectedID == mic && restored.currentID == builtin)
    route(&restored, builtin, builtin, [builtin, mic])
    assert(restored.currentID == mic)
    print("PASS: physical fallback ordering, disconnect event ordering, stable fallback chains, auto-return, manual override, no virtual loopback, sleep/stop and boost routing")
    var modes = KeepAliveIntent(selectedID: mic)
    modes.setEnhancement(true)
    assert(modes.requested && modes.enhancement)
    assert(modes.readiness(availableIDs: [mic], authorized: true) == .ready(mic))
    modes.setEnhancement(false)
    assert(modes.requested && !modes.enhancement)
    modes.setEnhancement(true)
    modes.setRequested(false)
    assert(!modes.requested && !modes.enhancement)
    assert(modes.readiness(availableIDs: [mic], authorized: true) == .stopped)
    modes.setRequested(true)
    assert(modes.requested && !modes.enhancement)
    print("PASS: boost enables keep-alive, disabling boost preserves capture, master stop disables both")
    // Lock is a temporary suspension, independent of sleep and user intent.
    for mode in 0...2 {
        var session = KeepAliveIntent(selectedID: mic)
        session.setRequested(mode != 0)
        if mode == 2 { session.setEnhancement(true) }
        let active: KeepAliveIntent.Readiness = mode == 0 ? .stopped : .ready(mic)
        let paused: KeepAliveIntent.Readiness = mode == 0 ? .stopped : .locked
        func state() -> KeepAliveIntent.Readiness {
            session.readiness(availableIDs: [mic], authorized: true)
        }
        session.privacy.update(.refresh, unlockedOnConsole: false) // launch while locked
        assert(state() == paused)
        session.privacy.update(.unlock, unlockedOnConsole: true)
        assert(state() == active)
        session.privacy.update(.lock, unlockedOnConsole: true) // snapshot still stale
        session.privacy.update(.refresh, unlockedOnConsole: true)
        route(&session, builtin, mic, [builtin])
        assert(state() == paused && session.currentID == mic && session.systemSyncID == nil)
        session.sleeping = true
        session.privacy.update(.lock, unlockedOnConsole: false)
        session.sleeping = false
        assert(state() == paused) // wake is not unlock
        session.privacy.update(.unlock, unlockedOnConsole: false)
        assert(state() == paused) // session still locked
        session.privacy.update(.refresh, unlockedOnConsole: true)
        assert(state() == active && session.enhancement == (mode == 2))
        session.privacy.update(.resign, unlockedOnConsole: true)
        session.privacy.update(.unlock, unlockedOnConsole: true)
        assert(state() == paused)
        session.sleeping = true
        session.privacy.update(.activate, unlockedOnConsole: true)
        assert(state() == (mode == 0 ? .stopped : .sleeping))
        session.sleeping = false
        assert(state() == active)
        session.displaysAsleep = true
        session.sleeping = true
        session.sleeping = false // dark wake
        assert(session.paused && state() == (mode == 0 ? .stopped : .sleeping))
        session.privacy.update(.lock, unlockedOnConsole: false)
        session.displaysAsleep = false // display wake alone does not unlock
        assert(state() == paused)
        session.privacy.update(.unlock, unlockedOnConsole: true)
        assert(state() == active && session.enhancement == (mode == 2))
        let threshold = KeepAliveIntent.idleLimit
        let inactive: KeepAliveIntent.Readiness = mode == 0 ? .stopped : .idle
        session.updateIdle(seconds: threshold - 1, readerActive: false)
        assert(state() == active)
        session.updateIdle(seconds: threshold, readerActive: true)
        assert(state() == (mode == 2 ? active : inactive))
        session.updateIdle(seconds: threshold, readerActive: nil)
        assert(state() == (mode == 2 ? active : inactive))
        session.updateIdle(seconds: threshold, readerActive: false)
        assert(state() == inactive)
        session.updateIdle(seconds: threshold, readerActive: nil)
        assert(state() == inactive)
        session.updateIdle(seconds: threshold, readerActive: true)
        assert(state() == (mode == 2 ? active : inactive))
        session.updateIdle(seconds: 0, readerActive: false)
        assert(state() == active && session.enhancement == (mode == 2))
        session.updateIdle(seconds: threshold, readerActive: false)
        session.privacy.update(.lock, unlockedOnConsole: false)
        session.setRequested(false)
        session.privacy.update(.unlock, unlockedOnConsole: true)
        assert(state() == .stopped && !session.enhancement && !session.idle)
    }
    print("PASS: lock/unlock, display sleep, dark wake, idle time, BlackHole readers and prior capture modes")
    let gate = CaptureGeneration()
    let starting = gate.advance()
    let stopped = gate.advance()
    assert(!gate.contains(starting) && gate.contains(stopped))
    let restarting = gate.advance()
    assert(!gate.contains(stopped) && gate.contains(restarting))
    print("PASS: sleep/wake, same-device reconnect, manual-stop cancellation, permission loss, launch opt-in, stale-work cancellation")
}

/// Successful manual switches, persisted by stable device UID rather than name.
final class DeviceUsage {
    private let defaults: UserDefaults
    private var counts: [String: Int]
    private var lastUsed: [String: Double]
    init(defaults: UserDefaults) {
        self.defaults = defaults
        counts = defaults.dictionary(forKey: "deviceUsageCounts") as? [String: Int] ?? [:]
        lastUsed = defaults.dictionary(forKey: "deviceUsageDates") as? [String: Double] ?? [:]
    }
    func record(_ id: String, at date: Date = Date()) {
        counts[id, default: 0] += 1
        lastUsed[id] = date.timeIntervalSince1970
        defaults.set(counts, forKey: "deviceUsageCounts")
        defaults.set(lastUsed, forKey: "deviceUsageDates")
    }
    func precedes(_ lhs: String, name left: String, _ rhs: String, name right: String) -> Bool {
        if counts[lhs, default: 0] != counts[rhs, default: 0] {
            return counts[lhs, default: 0] > counts[rhs, default: 0]
        }
        if lastUsed[lhs, default: 0] != lastUsed[rhs, default: 0] {
            return lastUsed[lhs, default: 0] > lastUsed[rhs, default: 0]
        }
        let comparison = left.localizedStandardCompare(right)
        return comparison == .orderedSame ? lhs < rhs : comparison == .orderedAscending
    }
}
func runDeviceUsageTests() {
    let suite = "KeepMicAlive-tests-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let usage = DeviceUsage(defaults: defaults)
    usage.record("A", at: Date(timeIntervalSince1970: 1))
    usage.record("A", at: Date(timeIntervalSince1970: 2))
    usage.record("B", at: Date(timeIntervalSince1970: 3))
    assert(usage.precedes("A", name: "Z", "B", name: "A"))
    usage.record("B", at: Date(timeIntervalSince1970: 4))
    assert(usage.precedes("B", name: "Z", "A", name: "A"))
    let restored = DeviceUsage(defaults: defaults)
    assert(restored.precedes("B", name: "Z", "A", name: "A"))
    assert(restored.precedes("C", name: "Alpha", "D", name: "Beta"))
    assert(restored.precedes("C", name: "Same", "D", name: "Same"))
    assert(!restored.precedes("C", name: "Same", "C", name: "Same"))
    print("PASS: device frequency, recency tie-break, persistence, deterministic fallback")
}
