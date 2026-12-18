import Foundation
import Security
import os
import Darwin
import UIKit

// Shared debug logger for the connect + auth + sync path. View live in Console.app
// (filter subsystem `md.thomas.openoura`). Stage/progress records replace raw
// frames; authentication traffic and device identities are excluded.
let ringLog = Logger(subsystem: "md.thomas.openoura", category: "ring")
extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

/// In-app diagnostics for the connect/auth/sync pipeline. Every `dlog` line is kept
/// in a bounded in-memory transcript that the sync screen shows live and can copy to
/// the pasteboard — so a failure in the field can be pasted into a bug report as-is,
/// with no tethered Mac, no Console.app, and no rebuild with more logging.
final class RingDiag: ObservableObject, @unchecked Sendable {
    static let shared = RingDiag()

    /// Coalesced UI mirror (the last `tailCount` lines) + total, updated ≤4×/s so a
    /// chatty sync drain doesn't hammer SwiftUI from the BLE queue.
    @Published private(set) var tail: [String] = []
    @Published private(set) var totalLines = 0

    private let lock = NSLock()
    private var lines: [String] = []
    private var total = 0
    private var dropped = 0
    private var uiUpdateQueued = false
    private static let cap = 4000      // ring buffer: newest lines win
    private static let tailCount = 30

    // DateFormatter is documented thread-safe on modern OSes.
    private static let started = ProcessInfo.processInfo.systemUptime
    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()

    func log(_ tag: String, _ msg: String) {
        let elapsed = String(format: "%.3f", ProcessInfo.processInfo.systemUptime - Self.started)
        let level = msg.lowercased().contains("fail") ? "error" : "info"
        let line = "\(Self.clock.string(from: Date())) +\(elapsed)s \(level) [\(tag)] \(msg)"
        lock.lock()
        lines.append(line)
        total += 1
        if lines.count > Self.cap {
            dropped += lines.count - Self.cap
            lines.removeFirst(lines.count - Self.cap)
        }
        let alreadyQueued = uiUpdateQueued
        uiUpdateQueued = true
        lock.unlock()
        DiagStore.shared.append(line)
        if !alreadyQueued {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                self.uiUpdateQueued = false
                let t = Array(self.lines.suffix(Self.tailCount))
                let n = self.total
                self.lock.unlock()
                self.tail = t
                self.totalLines = n
            }
        }
    }

    /// The full transcript, prefixed with enough environment to make it self-contained.
    func dump() -> String {
        lock.lock()
        let body = lines.joined(separator: "\n")
        let droppedNote = dropped > 0 ? "\n(oldest \(dropped) lines dropped; buffer cap \(Self.cap))" : ""
        lock.unlock()
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let v = Bundle.main.infoDictionary
        let app = "\(v?["CFBundleShortVersionString"] ?? "?") (\(v?["CFBundleVersion"] ?? "?"))"
        return "Open Oura \(app); iOS \(os); \(Date())\(droppedNote)\n\(body)"
    }

    func summary() -> String {
        lock.lock(); defer { lock.unlock() }
        return "Open Oura diagnostics · session=\(DiagStore.shared.sessionID)\n"
            + lines.suffix(80).joined(separator: "\n")
    }

    func clear() {
        lock.lock()
        lines = []; total = 0; dropped = 0
        lock.unlock()
        DispatchQueue.main.async { self.tail = []; self.totalLines = 0 }
    }
}

/// One call, two sinks: the in-app transcript (copy-pasteable) and os.log. The
/// `.public` privacy is deliberate — without it, os.log redacts interpolated strings
/// as `<private>` on an untethered device, which is exactly when we need them.
func dlog(_ tag: String, _ msg: String) {
    // Low-level transport chatter is summarized by stage/progress records.
    if ["send", "recv", "scan", "idle"].contains(tag) { return }
    RingDiag.shared.log(tag, msg)
    ringLog.info("[\(tag, privacy: .public)] \(msg, privacy: .public)")
}

func memLog(_ tag: String) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    let free = (try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())[.systemFreeSize] as? NSNumber)?.uint64Value ?? 0
    dlog("mem", "\(tag) footprint=\(result == KERN_SUCCESS ? info.phys_footprint / 1_048_576 : 0)MB avail=\(os_proc_available_memory() / 1_048_576)MB diskFree=\(free / 1_048_576)MB thermal=\(ProcessInfo.processInfo.thermalState.rawValue)")
}

@MainActor
enum IdleTimerLock {
    // Match SweetBlue's Android wake-lock semantics: each acquisition owns one
    // reference and the idle timer is restored only after the final release.
    private static var reasons: [String: Int] = [:]
    private static var observers: [NSObjectProtocol] = []
    private static var heartbeat: Task<Void, Never>?

    static func acquire(_ reason: String) {
        let wasEmpty = reasons.isEmpty
        reasons[reason, default: 0] += 1
        if wasEmpty {
            startMonitoring()
        }
        apply()
        dlog("idle", "screen lock disabled (\(reason)); holders=\(holderSummary)")
    }

    static func release(_ reason: String) {
        if let count = reasons[reason] {
            if count > 1 {
                reasons[reason] = count - 1
            } else {
                reasons.removeValue(forKey: reason)
            }
        }
        apply()
        if reasons.isEmpty {
            stopMonitoring()
        }
        dlog("idle", "screen lock \(reasons.isEmpty ? "enabled" : "still disabled") after releasing \(reason)")
    }

    static func refreshIfHeld(_ reason: String) {
        if reasons[reason] != nil {
            apply()
            dlog("idle", "screen lock disabled refreshed (\(reason))")
        }
    }

    private static func apply() {
        UIApplication.shared.isIdleTimerDisabled = !reasons.isEmpty
    }

    private static var holderSummary: String {
        reasons.keys.sorted().map { reason in
            let count = reasons[reason] ?? 0
            return count == 1 ? reason : "\(reason)×\(count)"
        }.joined(separator: ",")
    }

    private static func reassertIfNeeded(_ source: String) {
        guard !reasons.isEmpty, !UIApplication.shared.isIdleTimerDisabled else { return }
        UIApplication.shared.isIdleTimerDisabled = true
        dlog("idle", "screen lock was reset by iOS; disabled again (\(source))")
    }

    private static func startMonitoring() {
        let center = NotificationCenter.default
        observers = [
            UIApplication.didBecomeActiveNotification,
            UIApplication.willEnterForegroundNotification,
            UIApplication.protectedDataDidBecomeAvailableNotification,
        ].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in reassertIfNeeded(name.rawValue) }
            }
        }
        heartbeat?.cancel()
        heartbeat = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled else { break }
                reassertIfNeeded("heartbeat")
            }
        }
    }

    private static func stopMonitoring() {
        heartbeat?.cancel()
        heartbeat = nil
        let center = NotificationCenter.default
        observers.forEach(center.removeObserver)
        observers.removeAll()
    }
}

// On-device BLE sync: connect to the ring over CoreBluetooth (BLETransport), then
// drive the SAME Rust client over FFI (RingSession) to authenticate + drain history
// events into a writable SQLite DB. Mirrors `oura sync` on desktop. The actual BLE
// round-trip only works on a physical device (no Bluetooth in the simulator).

/// Where the app reads/writes its SQLite DB. The synced DB lives in Application
/// Support (writable); until a sync has happened we fall back to the bundled seed.
enum DB {
    static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("oura.db")
    }
    /// Absolute path of the DB to READ from (synced if present, else bundled seed).
    static func readPath() -> String {
        let p = url.path
        if FileManager.default.fileExists(atPath: p) { return p }
        return Bundle.main.path(forResource: "oura", ofType: "db") ?? p
    }

    /// Drop the writable synced DB. The bundled seed remains intact; the next sync
    /// starts from an empty local store and drains the ring from cursor 0.
    static func resetWritableStore() throws {
        let p = url
        for suffix in ["", "-wal", "-shm"] {
            let file = URL(fileURLWithPath: p.path + suffix)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
    }
}

/// The ring auth key (exported from the desktop client) kept in the Keychain.
///
/// Readable after the first unlock since boot, not only while unlocked: the overnight
/// sync (OvernightSync) runs with the phone locked on its charger, and the default
/// `WhenUnlocked` class makes SecItemCopyMatching fail there with
/// errSecInteractionNotAllowed. Not `ThisDeviceOnly`, so an encrypted backup still
/// carries the key to a new phone, as it did before.
enum Keychain {
    private static let account = "ring-auth-key"
    private static let accessible = kSecAttrAccessibleAfterFirstUnlock
    static func saveKey(_ hex: String) {
        let data = Data(hex.utf8)
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = accessible
        SecItemAdd(add as CFDictionary, nil)
    }
    /// Move a key saved by an older build (default `WhenUnlocked`) to the class
    /// above. Only succeeds while unlocked, so it runs at every launch; a no-op once
    /// migrated or when there is no key.
    static func migrateAccessibility() {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrAccount as String: account]
        let status = SecItemUpdate(q as CFDictionary,
                                   [kSecAttrAccessible as String: accessible] as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            dlog("keychain", "accessibility migration deferred (status \(status))")
        }
    }
    static func clearKey() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrAccount as String: account] as CFDictionary)
    }
    static func loadKey() -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrAccount as String: account,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data, let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }
}

/// Bridges the Rust BleWriter callback onto BLETransport's async write. The callback is
/// synchronous (Rust's transact then waits for the response via push_frame), but a GATT
/// write-with-response must complete before the next one or CoreBluetooth rejects it as
/// busy. So writes are chained into a FIFO: each awaits the previous one's completion,
/// guaranteeing strictly sequential, non-overlapping writes.
final class RingWriter: BleWriter, @unchecked Sendable {
    private let transport: BLETransport
    private let lock = NSLock()
    private var tail: Task<Void, Never> = Task {}
    init(_ t: BLETransport) { transport = t }
    func write(data: Data) {
        let t = transport
        lock.lock()
        let prev = tail
        tail = Task {
            _ = await prev.value          // wait for the prior write to finish…
            do {
                try await t.write(data)   // …then perform (and await) this one
            } catch {
                // a failed write means the ring never got the frame — close the inbound
                // stream so the Rust drain stops waiting and the sync fails loudly
                // instead of proceeding as if the request was sent.
                dlog("write", "FAILED (\(error)); aborting inbound stream so the sync errors out")
                t.abort()
            }
        }
        lock.unlock()
    }
}

/// Bridges Rust sync-progress callbacks (arriving on a tokio thread) onto the
/// main actor for the UI. Weakly captured so a dead RingSync just drops updates.
final class SyncProgressBridge: SyncProgressListener, @unchecked Sendable {
    private let update: @MainActor (String, UInt64, UInt32) -> Void
    init(_ update: @escaping @MainActor (String, UInt64, UInt32) -> Void) {
        self.update = update
    }
    func onProgress(stage: String, bytesLeft: UInt64, eventsSynced: UInt32) {
        Task { @MainActor in self.update(stage, bytesLeft, eventsSynced) }
    }
}

/// Orchestrates a sync and exposes progress to the UI.
@MainActor
final class RingSync: ObservableObject {
    /// One instance for the UI and the overnight background task, so both see the
    /// same `busy` flag and never open two links to the ring's single BLE slot.
    static let shared = RingSync()

    @Published var status: String = ""
    @Published var busy = false
    @Published private(set) var exportStatus: String?
    @Published var connectionIssue: String?
    @Published var lastReport: SyncReport?
    @Published private(set) var lastSuccessfulSyncAt: Date?
    /// Drain progress 0…1 for the progress bar, nil until the ring has reported how
    /// much it holds (after the first batch) or when no drain is running.
    @Published private(set) var syncFraction: Double?
    /// The ring's feature modes as last read (each sync, and after every switch):
    /// `spo2`, `daytime_hr`, … → 0 off, 1 automatic, 2 requested, 3 live.
    @Published private(set) var featureModes: [String: Int] = [:]
    /// The feature being switched right now, for its row's spinner.
    @Published private(set) var switchingFeature: String?
    @Published private(set) var featureMessage: String?
    /// A sync (not a feature switch) holds the ring link.
    var isSyncing: Bool { busy && switchingFeature == nil }
    /// Serial of the ring this phone last talked to — used to confirm a factory reset
    /// targets THIS ring and not one that merely won the scan.
    @Published private(set) var knownSerial: String? = UserDefaults.standard.string(forKey: "ring.serial")

    /// A launch/foreground refresh is useful, but reconnecting twice while someone
    /// briefly switches apps is not. Manual sync remains available at any time.
    static let automaticSyncCooldown: TimeInterval = 3 * 60
    private static let lastSuccessfulSyncKey = "ring.last-successful-sync-at"
    // Set the moment a drain reports real progress, cleared only on a completed
    // sync — so it survives an app kill mid-drain and distinguishes "interrupted
    // with data on the ring" (resume eagerly) from "never reached the ring".
    private static let syncIncompleteKey = "ring.sync-incomplete"

    private var transport: BLETransport?
    private var session: RingSession?
    private var pump: Task<Void, Never>?
    private var lastProgressBytes: UInt64?
    private var lastProgressAt: Date?
    private var smoothedBytesPerSecond: Double?
    /// Largest `bytesLeft` the ring reported this run: the bar's denominator. It is
    /// kept across retries, which resume from the checkpoint with less left.
    private var peakBytesLeft: UInt64 = 0
    private var lastAutomaticAttemptAt: Date?
    private var markedIncompleteThisRun = false
    private var paused = false
    /// The current run is the overnight one (`run(background: true)`). Its only stop
    /// signal is the BG task's expiration; the app being backgrounded or the phone
    /// locking, which stop a foreground run, are its normal state.
    private var backgroundRun = false
    private var runID = ""
    private var attemptID = ""
    private var progressLogAt = 0.0
    private var progressStage = ""
    private var lifecycleObservers: [NSObjectProtocol] = []

    func pause() {
        // A feature switch stopped by backgrounding is not a paused sync: it reports
        // its own failure and must not leave `paused` set for the next one.
        if switchingFeature == nil {
            paused = true
            status = "Sync paused. Return to the app to resume."
        }
        session?.cancel(reason: "paused")
        transport?.abort()
    }


    var hasIncompleteSync: Bool {
        UserDefaults.standard.bool(forKey: Self.syncIncompleteKey)
    }

    private func clearIncompleteSync() {
        UserDefaults.standard.removeObject(forKey: Self.syncIncompleteKey)
    }

    init() {
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.protectedDataWillBecomeUnavailableNotification] {
            lifecycleObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.busy, !self.backgroundRun else { return }
                    WorkCoordinator.shared.beginCleanup()
                    self.pause()
                }
            })
        }
        let timestamp = UserDefaults.standard.double(forKey: Self.lastSuccessfulSyncKey)
        lastSuccessfulSyncAt = timestamp > 0 ? Date(timeIntervalSince1970: timestamp) : nil
        loadFeatureModes()
    }

    var wasRecentlySynced: Bool {
        lastSuccessfulSyncAt.map { Date().timeIntervalSince($0) < Self.automaticSyncCooldown } ?? false
    }

    /// Opportunistic refresh used at launch and when returning to the app. It never
    /// prompts for a key. Normally a timid single attempt behind a cooldown — but
    /// when the last sync was interrupted mid-drain, the checkpointed cursor means
    /// data is sitting half-transferred on the ring, so resume eagerly with the
    /// retry loop instead of silently giving up.
    func syncAutomaticallyIfNeeded(now: Date = Date()) async -> SyncReport? {
        guard WorkCoordinator.shared.available, !busy, let key = Keychain.loadKey() else { return nil }
        let resuming = hasIncompleteSync
        if !resuming,
           let successful = lastSuccessfulSyncAt,
           now.timeIntervalSince(successful) < Self.automaticSyncCooldown {
            return nil
        }
        // A failed scan should not immediately restart because scenePhase bounced.
        if !paused, let attempted = lastAutomaticAttemptAt, now.timeIntervalSince(attempted) < 60 {
            return nil
        }
        lastAutomaticAttemptAt = now
        if resuming { status = "Resuming sync…" }
        return await run(keyHex: key,
                         maxAttempts: resuming ? 3 : 1,
                         source: resuming ? "resume" : "automatic")
    }

    func resetLocalDatabase() async -> Bool {
        pause()
        WorkCoordinator.shared.invalidateAnalysis()
        await WorkGate.shared.acquire()
        defer { Task { await WorkGate.shared.release() } }
        guard WorkCoordinator.shared.available else { return false }
        do {
            try DB.resetWritableStore()
            lastReport = nil; lastSuccessfulSyncAt = nil
            UserDefaults.standard.removeObject(forKey: Self.lastSuccessfulSyncKey)
            clearIncompleteSync()
            SummaryCache.clear()
            #if TORCH
            ModelCacheStore.clearAll()
            #endif
            connectionIssue = nil
            status = "Local sync data reset."
            dlog("db", status)
            return true
        } catch {
            status = "Couldn’t reset local data. Try again, or share a technical report from Help & diagnostics."
            dlog("db", "reset failed: \(error)")
            return false
        }
    }

    func checkDatabase() async {
        await WorkGate.shared.acquire()
        defer { Task { await WorkGate.shared.release() } }
        guard WorkCoordinator.shared.available else { return }
        connectionIssue = nil
        let path = DB.readPath()
        status = await Task.detached {
            do { return "Database check: \(try databaseIntegrity(dbPath: path))" }
            catch { return "Database check failed: \(error)" }
        }.value
        dlog("db", status)
    }

    /// Write a self-contained copy of the saved ring database to a temporary file
    /// for sharing (AirDrop/Files). Contains raw ring records only; the auth key
    /// lives in the Keychain and is never included. Returns nil on failure.
    func exportRawDatabase() async -> URL? {
        guard exportStatus == nil else { return nil }
        let started = Date()
        defer { exportStatus = nil }
        guard WorkCoordinator.shared.available else { return nil }
        // No WorkGate: a sync or analysis pass can hold it for minutes. The export is
        // a one-step SQLite backup on its own read-only connection, which in WAL mode
        // copies a consistent snapshot of everything committed so far, so it can run
        // alongside them (a sync in progress simply isn't in this copy yet).
        exportStatus = "Preparing database…"
        let source = DB.readPath()
        let stamp = { () -> String in
            let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmm"; return f.string(from: Date())
        }()
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("oura-ring-\(stamp)-\(UUID().uuidString).db")
        let result: String? = await Task.detached {
            do { try exportDatabase(dbPath: source, outPath: out.path); return nil }
            catch { return "\(error)" }
        }.value
        if let result {
            try? FileManager.default.removeItem(at: out)
            status = "Export failed: \(result)"; dlog("db", status); return nil
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: out.path)[.size] as? Int) ?? 0
        dlog("db", "export copy=\(String(format: "%.2f", Date().timeIntervalSince(started)))s")
        dlog("db", "exported \(out.lastPathComponent) (\(size) bytes) from \(source)")
        return out
    }

    private static let preferredPeripheralKey = "ring.peripheral-uuid"

    private var preferredPeripheralID: UUID? {
        UserDefaults.standard.string(forKey: Self.preferredPeripheralKey).flatMap(UUID.init(uuidString:))
    }

    private func rememberPeripheral(_ id: UUID?) {
        guard let id else { return }
        UserDefaults.standard.set(id.uuidString, forKey: Self.preferredPeripheralKey)
    }

    /// Connect, wire the inbound-frame pump, and run a full sync into the writable DB.
    private func rememberSerial(_ serial: String) {
        guard !serial.isEmpty, serial != "unknown" else { return }
        knownSerial = serial
        UserDefaults.standard.set(serial, forKey: "ring.serial")
    }

    /// Re-read the saved feature-mode snapshot (written by every sync and switch).
    func loadFeatureModes() {
        let json = featureModesJson(dbPath: DB.url.path)
        let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        featureModes = object.compactMapValues { ($0 as? NSNumber)?.intValue }
            .filter { !$0.key.hasPrefix("_") }
    }

    /// Switch one ring feature on (automatic) or off over a short connection of its
    /// own: authenticate, send the mode, read every mode back. Shares the single BLE
    /// link with sync, so it refuses while one runs (and an overnight run that wakes
    /// during a switch skips itself on `busy`, then syncs at its next launch).
    @discardableResult
    func setFeature(_ feature: String, enabled: Bool) async -> Bool {
        guard !busy else { featureMessage = "Wait for the sync to finish, then try again."; return false }
        guard WorkCoordinator.shared.available else { featureMessage = "Open the app to change this."; return false }
        guard let key = Keychain.loadKey() else { featureMessage = "Sync with your ring first."; return false }
        busy = true
        switchingFeature = feature
        featureMessage = nil
        defer {
            busy = false
            switchingFeature = nil
            // `pause()` on backgrounding opened this; a switch never ends up in `run`.
            WorkCoordinator.shared.endCleanup()
            pump?.cancel()
            pump = nil
            transport?.disconnect()
            transport = nil
            session = nil
        }
        dlog("feature", "\(feature) → \(enabled ? "automatic" : "off")")
        let t = BLETransport(nameContains: "Oura", preferredPeripheralID: preferredPeripheralID)
        transport = t
        do {
            try await t.connect()
        } catch {
            dlog("feature", "BLE connect FAILED: \(error)")
            featureMessage = "Couldn’t reach your ring. Keep it nearby (on its charger is most reliable) and try again."
            return false
        }
        let s = RingSession(writer: RingWriter(t))
        session = s
        let frames = t.notifications
        pump = Task {
            for await frame in frames { s.pushFrame(data: frame) }
            s.cancel(reason: "transport closed")
        }
        do {
            _ = try await s.setFeature(dbPath: DB.url.path, keyHex: key, feature: feature, enabled: enabled)
            connectionIssue = nil   // it just connected and authenticated
            loadFeatureModes()
            dlog("feature", "OK \(feature) modes=\(featureModes)")
            return true
        } catch {
            dlog("feature", "FAILED: \(error)")
            loadFeatureModes()   // the change may have landed before the failure (Rust saves it on the ring's ack)
            switch error {
            case SyncError.Failed(let message): featureMessage = "Couldn’t change the setting: \(message)"
            case SyncError.Interrupted: featureMessage = "The change was interrupted. Try again."
            default: featureMessage = "Couldn’t change the setting: \(error)"
            }
            return false
        }
    }

    /// **DESTRUCTIVE.** Wipe the ring back to factory state. Erases its auth key, every
    /// Bluetooth bond, the events it still holds and the stored body profile. The saved
    /// key is dropped from the Keychain afterwards because it no longer opens anything.
    ///
    /// Only proceeds when the ring that answers reports `confirmSerial`, so this cannot
    /// wipe someone else's ring sitting on the same charger.
    func factoryReset(keyHex: String, confirmSerial: String) async -> Bool {
        guard !busy else { return false }
        guard WorkCoordinator.shared.available else { status = "Paused. Open the app to reset the ring."; return false }
        connectionIssue = nil
        busy = true
        paused = false
        await WorkGate.shared.acquire()
        IdleTimerLock.acquire("ring-reset")
        defer {
            busy = false
            IdleTimerLock.release("ring-reset")
            Task { await WorkGate.shared.release() }
            WorkCoordinator.shared.endCleanup()
            pump?.cancel()
            pump = nil
            transport?.disconnect()
            transport = nil
            session = nil
        }

        dlog("reset", "start — target \(confirmSerial)")
        status = "Looking for \(confirmSerial)…"
        let t = BLETransport(nameContains: "Oura", preferredPeripheralID: preferredPeripheralID)
        transport = t
        do {
            try await t.connect()
        } catch {
            dlog("reset", "BLE connect FAILED: \(error)")
            status = "Couldn’t connect (\(error)). Put the ring on its charger next to this iPhone and try again."
            return false
        }

        let s = RingSession(writer: RingWriter(t))
        session = s
        let frames = t.notifications
        pump = Task {
            for await frame in frames { s.pushFrame(data: frame) }
            s.cancel(reason: "transport closed")
        }

        status = "Erasing…"
        do {
            let serial = try await s.factoryReset(keyHex: keyHex, confirmSerial: confirmSerial)
            Keychain.clearKey()
            UserDefaults.standard.removeObject(forKey: Self.preferredPeripheralKey)
            // The snapshot described the ring that was just wiped; the next sync rewrites it.
            try? FileManager.default.removeItem(
                at: DB.url.deletingLastPathComponent().appendingPathComponent("feature_modes.json"))
            featureModes = [:]
            lastReport = nil
            dlog("reset", "wiped \(serial)")
            status = "\(serial) erased. Its old key is gone, so pair it again to start over."
            return true
        } catch {
            dlog("reset", "FAILED: \(error)")
            status = "Couldn’t reset the ring (\(error)). Keep it on its charger and try again."
            return false
        }
    }

    /// Adopt a **factory-reset** ring from the phone alone: connect, install a freshly
    /// minted 16-byte auth key, and save it to the Keychain. Returns the key as 32 hex
    /// characters so the UI can offer a backup — it is the only copy, and a lost key
    /// costs another factory reset.
    ///
    /// `existingKeyHex` re-installs a key you already hold instead of minting one.
    /// A ring that still holds a key rejects this; reset it first.
    func pair(existingKeyHex: String? = nil) async -> String? {
        guard !busy else { return nil }
        guard WorkCoordinator.shared.available else { status = "Paused. Open the app to pair."; return nil }
        connectionIssue = nil
        busy = true
        paused = false
        await WorkGate.shared.acquire()
        IdleTimerLock.acquire("ring-pair")
        defer {
            busy = false
            IdleTimerLock.release("ring-pair")
            Task { await WorkGate.shared.release() }
            WorkCoordinator.shared.endCleanup()
            pump?.cancel()
            pump = nil
            // free the ring's single BLE link, exactly as a sync does
            transport?.disconnect()
            transport = nil
            session = nil
        }

        dlog("pair", "start — scanning for a reset ring")
        status = "Looking for a ring on its charger…"
        let t = BLETransport(nameContains: "Oura")
        transport = t
        do {
            try await t.connect()
        } catch {
            dlog("pair", "BLE connect FAILED: \(error)")
            if case BLEError.poweredOff = error {
                status = "Bluetooth is unavailable. Check Bluetooth and app permissions in Settings."
            } else {
                status = "Couldn’t connect (\(error)). Put the reset ring on its charger next to this iPhone and try again."
            }
            return nil
        }

        let s = RingSession(writer: RingWriter(t))
        session = s
        let frames = t.notifications
        pump = Task {
            for await frame in frames { s.pushFrame(data: frame) }
            s.cancel(reason: "transport closed")
        }

        status = "Installing a new key…"
        do {
            let report = try await s.pair(existingKeyHex: existingKeyHex)
            // Persist BEFORE anything else can fail: the ring now holds this key and
            // will not hand it back.
            Keychain.saveKey(report.keyHex)
            rememberSerial(report.serial)
            rememberPeripheral(t.connectedPeripheralID)
            dlog("pair", "paired \(report.serial) minted=\(report.minted)")
            status = "Paired with \(report.serial). The key is saved on this iPhone. Write it down: it can’t be read back from the ring."
            return report.keyHex
        } catch {
            dlog("pair", "FAILED: \(error)")
            status = "Pairing failed (\(error)). Keep the ring on its charger and try again."
            return nil
        }
    }

    /// Overnight sync from the BGProcessingTask: the app is in the background and the
    /// phone usually locked, so this skips the foreground-only gates `run` normally
    /// applies. A worn ring advertises only intermittently, hence the longer connect
    /// budget; `pause()` (the task's expiration) stops it at the next checkpoint.
    func runInBackground() async -> SyncReport? {
        guard !busy else { dlog("sync", "overnight: skipped, a sync is already running"); return nil }
        guard let key = Keychain.loadKey() else {
            dlog("sync", "overnight: skipped, no readable ring key (none saved, or the phone has not been unlocked since boot)")
            return nil
        }
        return await run(keyHex: key, maxAttempts: 3, source: "overnight",
                         background: true, connectTimeout: 120)
    }

    /// `background` is only for `runInBackground`: it lets the run proceed while the
    /// app is not active (WorkCoordinator.available would refuse it) and leaves the
    /// idle timer alone, since there is no screen to keep awake.
    @discardableResult
    func run(keyHex: String, maxAttempts: Int = 6, source: String = "manual",
             background: Bool = false, connectTimeout: TimeInterval = 50) async -> SyncReport? {
        guard !busy else { return nil }
        // Foreground runs stop when the app leaves the foreground; a background run
        // stops only when paused (task expiration, or the app being backgrounded
        // again after the user opened it mid-run).
        let canWork = { background || WorkCoordinator.shared.available }
        connectionIssue = nil
        featureMessage = nil
        lastReport = nil   // clear any prior success so a failed retry isn't read as one
        lastProgressBytes = nil
        lastProgressAt = nil
        smoothedBytesPerSecond = nil
        peakBytesLeft = 0
        syncFraction = nil
        let key = keyHex.trimmingCharacters(in: .whitespacesAndNewlines)
        runID = UUID().uuidString
        dlog("sync", "start run=\(runID) source=\(source)")
        guard key.utf8.count == 32, key.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
            dlog("sync", "rejected key: len=\(key.count) (need 32 hex chars)")
            status = "Use all 32 characters of the pairing key: numbers 0–9 and letters A–F."
            return nil
        }
        guard canWork() else { status = "Sync paused. Open the app to resume."; return nil }
        busy = true
        paused = false
        backgroundRun = background
        WorkCoordinator.shared.invalidateAnalysis()
        await WorkGate.shared.acquire()
        defer { Task { await WorkGate.shared.release() }; WorkCoordinator.shared.endCleanup() }
        guard !paused, canWork() else { busy = false; backgroundRun = false; return nil }
        markedIncompleteThisRun = false
        // A multi-hour first sync must not die because the screen locked; SyncView
        // refreshes this when the app becomes active again.
        if !background { IdleTimerLock.acquire("ring-sync") }
        defer {
            busy = false
            backgroundRun = false
            syncFraction = nil
            if !background { IdleTimerLock.release("ring-sync") }
            pump?.cancel()
            pump = nil
            // release the ring's single BLE link — holding it after the sync would
            // stop the ring advertising for the official app, the Mac, AND our own
            // next scan (it would look like "no ring advertisement seen").
            transport?.disconnect()
            transport = nil
            session = nil
        }

        // The drain checkpoints its cursor after every batch, so each retry RESUMES
        // where the link dropped rather than starting over — reconnect-and-retry is
        // safe and cheap. Retries cover both connect failures and mid-sync drops.
        var connectedDuringRun = source == "resume"
        var excludedPeripherals = Set<UUID>()
        var attempt = 1
        var totalBudget = max(1, maxAttempts)
        while attempt <= totalBudget {
            if paused || Task.isCancelled || !canWork() { status = "Sync paused. Return to the app to resume."; return nil }
            attemptID = UUID().uuidString
            dlog("sync", "attempt=\(attempt) id=\(attemptID) run=\(runID)")
            if attempt > 1 {
                let delayNs: UInt64 = excludedPeripherals.isEmpty ? 3_000_000_000 : 1_000_000_000
                dlog("sync", "attempt \(attempt)/\(totalBudget); resuming in \(delayNs / 1_000_000_000) s (excludedRings=\(excludedPeripherals.count))")
                if excludedPeripherals.isEmpty {
                    status = "Connection lost. Retrying (\(attempt) of \(totalBudget))…"
                }
                do { try await Task.sleep(nanoseconds: delayNs) } catch { return nil }
                guard !paused, canWork() else { return nil }
            }

            if excludedPeripherals.isEmpty {
                status = attempt == 1 ? "Looking for your ring nearby…" : "Looking for your ring again (attempt \(attempt)/\(totalBudget))…"
            }
            dlog("sync", "connecting; scanning for the Oura service (name filter 'Oura')…")
            // fresh transport + session per attempt: the previous link is dead and
            // BLETransport's notification stream is per-connection.
            let t = BLETransport(nameContains: "Oura",
                                 preferredPeripheralID: preferredPeripheralID,
                                 excludedPeripheralIDs: excludedPeripherals)
            transport = t
            do {
                try await t.connect(timeout: connectTimeout)
            } catch {
                if paused { status = "Sync paused. Return to the app to resume."; return nil }
                dlog("sync", "BLE connect FAILED: \(error)")
                // the ring advertises reliably only ON its charger (low-power adv when
                // worn), and it has a single BLE link — a phone running the official
                // app holds it, leaving nothing to discover.
                if case BLEError.poweredOff = error { status = "Bluetooth is unavailable. Check Bluetooth and app permissions in Settings."; return nil }
                t.disconnect()
                if case BLEError.ringNotAdvertising = error, !excludedPeripherals.isEmpty {
                    connectionIssue = "Your ring wasn’t found"
                    status = "Couldn’t find your paired ring. Another Oura ring nearby rejected this key. Move the other ring away or place yours on its charger."
                    clearIncompleteSync()
                    return nil
                }
                if case BLEError.ringNotAdvertising(let count) = error, !connectedDuringRun {
                    connectionIssue = "Your ring wasn’t found"
                    status = count > 0
                        ? "Place your ring on its charger nearby. Disconnect it from other phones, then try again."
                        : "Place your ring on its charger nearby. Check Bluetooth in Settings, then try again."
                    // An initial scan already waited 50 seconds. Repeating it six
                    // times hides the setup problem; retain retries for actual drops.
                    return nil
                }
                dlog("sync", "connection failed: \(error)")
                status = "Couldn’t connect. Place your ring on its charger and disconnect it from other phones."
                attempt += 1
                continue
            }
            connectedDuringRun = true
            dlog("sync", "BLE link ready; creating RingSession + inbound-frame pump")

            let s = RingSession(writer: RingWriter(t))
            session = s
            UserDefaults.standard.set(true, forKey: Self.syncIncompleteKey)
            pump?.cancel()
            let frames = t.notifications
            pump = Task {
                for await frame in frames { s.pushFrame(data: frame) }
                s.cancel(reason: "transport closed")
            }

            status = "Syncing…"
            dlog("sync", "starting FFI sync(); authenticate, app stream, then event drain")
            do {
                let expectedAttempt = attemptID
                let progress = SyncProgressBridge { [weak self] stage, bytesLeft, events in
                    guard self?.attemptID == expectedAttempt, self?.busy == true, self?.paused == false else { return }
                    if stage == "setup" {
                        Keychain.saveKey(key)
                    }
                    if events > 0 {
                        self?.rememberPeripheral(t.connectedPeripheralID)
                    }
                    self?.showProgress(stage: stage, bytesLeft: bytesLeft, events: events)
                }
                let report = try await s.sync(dbPath: DB.url.path, keyHex: key, progress: progress)
                Keychain.saveKey(key)
                rememberSerial(report.serial)
                rememberPeripheral(t.connectedPeripheralID)

                lastReport = report
                loadFeatureModes()
                let completedAt = Date()
                lastSuccessfulSyncAt = completedAt
                UserDefaults.standard.set(completedAt.timeIntervalSince1970,
                                          forKey: Self.lastSuccessfulSyncKey)
                clearIncompleteSync()
                dlog("sync", "OK run=\(runID) inserted=\(report.inserted) events=\(report.eventsSynced) cursor=\(report.nextCursor)")
                status = "Sync complete."
                return report
            } catch {
                // the Rust layer packs the diagnostic detail (auth state, missing
                // summary, cursor) into this message — log it verbatim.
                if paused { status = "Sync paused. Return to the app to resume."; return nil }
                dlog("sync", "attempt \(attempt) FAILED: \(error)")
                if case SyncError.Storage(_, _, _, _, _, _) = error {
                    status = "Couldn’t save ring data. See Help & diagnostics for details."
                    memLog("storage failure")
                    return nil
                }
                pump?.cancel()
                pump = nil
                t.disconnect() // release the (possibly half-dead) link before retrying
                if Self.isAuthenticationFailure(error) {
                    if let badID = t.connectedPeripheralID,
                       excludedPeripherals.count < 2,
                       excludedPeripherals.insert(badID).inserted {
                        if badID == preferredPeripheralID {
                            UserDefaults.standard.removeObject(forKey: Self.preferredPeripheralKey)
                        }
                        totalBudget = max(totalBudget, attempt + 1)
                        dlog("sync", "ring id=\(badID.uuidString.suffix(12)) rejected auth key; excluding and scanning for another nearby ring")
                        status = "Another Oura ring answered first. Looking for your paired ring…"
                        attempt += 1
                        continue
                    }
                    status = "Your ring rejected this pairing key. Use the key from the phone that originally set up this ring."
                    dlog("sync", "not retrying: auth rejection is deterministic")
                    // Deterministic rejection — an eager resume would just re-fail.
                    clearIncompleteSync()
                    return nil
                }
                status = "Sync interrupted. Try connecting again."
                attempt += 1
            }
        }
        dlog("sync", "failed run=\(runID) attempts=\(totalBudget) reason=\(status)")
        return nil
    }

    /// Render Rust-side progress into the status line.
    private func showProgress(stage: String, bytesLeft: UInt64, events: UInt32) {
        let now = ProcessInfo.processInfo.systemUptime
        if stage != progressStage || now - progressLogAt >= 10 || (bytesLeft == 0 && events > 0) {
            dlog("progress", "run=\(runID) stage=\(stage) bytesLeft=\(bytesLeft) committedEvents=\(events)")
            progressStage = stage; progressLogAt = now
        }
        // Real drain progress means data is mid-transfer: from here until the sync
        // completes, an interruption should resume eagerly on return to the app.
        if events > 0, !markedIncompleteThisRun {
            markedIncompleteThisRun = true
            UserDefaults.standard.set(true, forKey: Self.syncIncompleteKey)
        }
        switch stage {
        case "auth":
            status = "Checking pairing key…"
        case "setup":
            status = "Preparing your ring…"
        case "rebase":
            status = "Recovering ring history…"
            dlog("sync", "saved cursor is absent on ring; rebasing to the new boot epoch")
        default:
            if bytesLeft > 0 {
                let now = Date()
                if let previousBytes = lastProgressBytes,
                   let previousAt = lastProgressAt,
                   previousBytes > bytesLeft {
                    let elapsed = now.timeIntervalSince(previousAt)
                    if elapsed > 0.05 {
                        let instant = Double(previousBytes - bytesLeft) / elapsed
                        smoothedBytesPerSecond = smoothedBytesPerSecond
                            .map { $0 * 0.65 + instant * 0.35 } ?? instant
                    }
                } else if let previousBytes = lastProgressBytes, bytesLeft > previousBytes {
                    smoothedBytesPerSecond = nil // a rebase/new drain starts a new estimate
                }
                lastProgressBytes = bytesLeft
                lastProgressAt = now
                // The ring reports what is left, never a total, so the largest count
                // seen is the baseline: the bar starts near 0 one batch in and fills as
                // the count falls. A larger count later (the ring recorded more, or a
                // rebase onto a new boot epoch found more to drain) raises the
                // baseline, so the bar can step back but never leaves 0…1.
                peakBytesLeft = max(peakBytesLeft, bytesLeft)
                syncFraction = 1 - Double(bytesLeft) / Double(peakBytesLeft)
                let eta = smoothedBytesPerSecond.flatMap { rate -> String? in
                    guard rate > 0 else { return nil }
                    return Self.fmtDuration(Double(bytesLeft) / rate)
                }
                status = "Syncing… about \(Self.fmtBytes(bytesLeft)) left, \(events) events"
                    + (eta.map { ", \($0) to go" } ?? "")
            } else if events > 0 {
                // drained; only the confirming empty pass and the commit remain
                if peakBytesLeft > 0 { syncFraction = 1 }
                status = "Syncing… \(events) events, finishing up"
            } else {
                status = "Syncing…"
            }
        }
    }

    private static func fmtBytes(_ b: UInt64) -> String {
        b >= 1_048_576
            ? String(format: "%.1f MB", Double(b) / 1_048_576)
            : String(format: "%.0f KB", Double(b) / 1024)
    }

    private static func fmtDuration(_ seconds: Double) -> String {
        let s = max(1, Int(seconds.rounded()))
        if s < 60 { return "\(s)s" }
        let minutes = Int((Double(s) / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        return String(format: "%.1f h", Double(minutes) / 60)
    }

    private static func isAuthenticationFailure(_ error: Error) -> Bool {
        let s = String(describing: error).lowercased()
        return s.contains("authentication failed") || s.contains("ring rejected auth")
    }
}
