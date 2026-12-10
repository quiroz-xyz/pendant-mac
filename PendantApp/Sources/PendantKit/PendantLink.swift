import CoreBluetooth
import Foundation

/// What a sync reports while it runs.
public enum SyncEvent {
    case searching
    case connected(firmware: String, battery: Int)
    case progress(messages: Int, bytes: Int)
}

public struct SyncResult {
    public enum StopReason: String {
        case caughtUp = "caught_up"       // received audio recorded after the sync began
        case idle                         // the pendant had nothing more to send
        case stopped                      // the user asked to stop
        case timeLimit = "time_limit"
        case disconnected
    }
    public var reason: StopReason
    public var messages: Int
    public var bytes: Int
    public var recordings: [RecordingInfo]
    public var pendantID: UUID?
}

public enum PendantError: Error, LocalizedError {
    case bluetoothOff
    case bluetoothNotAllowed
    case notFound
    case pairedElsewhere
    case missingCharacteristics
    case timedOut(String)
    case disconnected
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .bluetoothOff: return "Bluetooth is turned off."
        case .bluetoothNotAllowed: return "This app is not allowed to use Bluetooth. Allow it in System Settings, Privacy & Security, Bluetooth."
        case .notFound: return "No pendant found. Is it charged and nearby?"
        case .pairedElsewhere: return "The pendant is still paired with another device (Insufficient Encryption). Clear its old pairing first."
        case .missingCharacteristics: return "This device does not look like a Limitless pendant."
        case .timedOut(let what): return "Timed out \(what)."
        case .disconnected: return "The pendant disconnected."
        case .failed(let message): return message
        }
    }
}

/// Talks to the pendant over Bluetooth and drains its recordings into the
/// library. A Swift port of the sync that pendant-cli and pendant_drain.py do.
///
/// Safety rule: every message is written to the journal on disk *before* the
/// pendant is told it may delete that page.
// All mutable state is confined to `queue`, which is what makes this safe to share.
public final class PendantLink: NSObject, @unchecked Sendable {
    private let queue = DispatchQueue(label: "pendant.link")
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var notifyChar: CBCharacteristic?
    private var batteryChar: CBCharacteristic?

    // One-shot waiters, all touched only on `queue`.
    private var stateWaiter: CheckedContinuation<Void, Error>?
    private var foundWaiter: CheckedContinuation<CBPeripheral, Error>?
    private var connectWaiter: CheckedContinuation<Void, Error>?
    private var setupWaiter: CheckedContinuation<Void, Error>?
    private var writeWaiter: CheckedContinuation<Void, Error>?
    private var inboxWaiter: CheckedContinuation<Data?, Never>?
    private var inboxWaiterID = 0

    private var inbox: [Data] = []
    private var reassembler = Reassembler()
    private var nextFragmentIndex: UInt32 = 1
    private var nextRequestID: Int64 = 1
    private var fragmentSize = 150
    private var writeWithResponse = true
    private var isDisconnected = false
    private var stopRequested = false
    private var pendingServices = 0

    public override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: queue)
    }

    /// Ask a running sync to finish. Audio already received is kept.
    public func requestStop() {
        queue.async { self.stopRequested = true }
    }

    // MARK: - Sync

    /// Connects, downloads everything stored on the pendant, and files it in `library`.
    /// - Parameter knownID: the pendant's identifier from an earlier sync, to skip scanning.
    public func sync(library: URL,
                     knownID: UUID? = nil,
                     idleTimeout: TimeInterval = 5,
                     maxDuration: TimeInterval = 4 * 3600,
                     onEvent: @escaping (SyncEvent) -> Void = { _ in }) async throws -> SyncResult {
        let fm = FileManager.default
        let rawDir = library.appendingPathComponent("raw")
        try fm.createDirectory(at: rawDir, withIntermediateDirectories: true)

        // Decode anything an interrupted sync left behind.
        var recordings: [RecordingInfo] = []
        for url in ((try? fm.contentsOfDirectory(at: rawDir, includingPropertiesForKeys: nil)) ?? [])
            .filter({ $0.pathExtension == "journal" })
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let done = url.deletingPathExtension().appendingPathExtension("done")
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            if !fm.fileExists(atPath: done.path), size > 0 {
                recordings += (try? RecordingDecoder.decode(journal: url, library: library)) ?? []
            }
        }

        try await waitUntilPoweredOn()
        onEvent(.searching)
        let found = try await findPendant(knownID: knownID)
        try await connect(found)
        try await discover()

        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let journalURL = rawDir.appendingPathComponent("\(stamp.string(from: Date())).journal")
        let journal = try JournalWriter(url: journalURL)

        var reason = SyncResult.StopReason.idle
        var messages = 0
        var bytes = 0
        var failure: Error?
        do {
            // Setting the time is also the handshake the pendant expects first.
            try await send(.setCurrentTime(unixMilliseconds: UInt64(Date().timeIntervalSince1970 * 1000)), expectsReply: false)
            let syncStartedMs = UInt64(Date().timeIntervalSince1970 * 1000)

            try await send(.getDeviceInfo, expectsReply: true)
            let infoDeadline = Date().addingTimeInterval(15)
            var info: DeviceInfo?
            while info == nil, Date() < infoDeadline {
                guard let data = await nextMessage(timeout: 15) else { break }
                if let parsed = try? PendantMessage.decode(data), let di = parsed.deviceInfo {
                    info = di
                } else {
                    // Anything else that arrives first is still kept.
                    try journal.append(data)
                }
            }
            guard let info else { throw PendantError.timedOut("waiting for the pendant to answer") }
            onEvent(.connected(firmware: info.firmware, battery: info.batteryPercent))

            try await send(.downloadFlashPages(batch: true), expectsReply: false)
            let deadline = Date().addingTimeInterval(maxDuration)
            var lastProgress = Date.distantPast

            receive: while true {
                guard let data = await nextMessage(timeout: idleTimeout) else {
                    reason = await disconnected() ? .disconnected : .idle
                    break receive
                }
                try journal.append(data)                 // 1. safe on disk
                messages += 1
                bytes += data.count

                var caughtUp = false
                if let parsed = try? PendantMessage.decode(data), let buffer = parsed.storageBuffer {
                    if let page = try? FlashPage.decode(buffer.flashPage),
                       !page.opusPackets.isEmpty, page.absoluteTimestampMs >= syncStartedMs {
                        caughtUp = true                  // this audio was recorded after we connected
                    }
                    // 2. only now may the pendant delete the page
                    try? await send(.deleteFlashPage(olderThanOrEqualTo: buffer.index), expectsReply: false)
                }

                if Date().timeIntervalSince(lastProgress) > 1 {
                    lastProgress = Date()
                    onEvent(.progress(messages: messages, bytes: bytes))
                }
                if caughtUp { reason = .caughtUp; break receive }
                if await stopWasRequested() { reason = .stopped; break receive }
                if Date() > deadline { reason = .timeLimit; break receive }
            }
            try? await send(.downloadFlashPages(batch: false), expectsReply: false)
        } catch {
            failure = error
        }

        try? journal.close()
        await disconnect()

        // Whatever reached the journal is decoded, even if the sync failed part-way.
        let size = (try? fm.attributesOfItem(atPath: journalURL.path)[.size] as? Int) ?? 0
        if size > 0 {
            recordings += try RecordingDecoder.decode(journal: journalURL, library: library)
        } else {
            try? fm.removeItem(at: journalURL)
        }
        if let failure, recordings.isEmpty { throw failure }
        return SyncResult(reason: failure == nil ? reason : .disconnected,
                          messages: messages, bytes: bytes, recordings: recordings,
                          pendantID: found.identifier)
    }

    // MARK: - Steps

    private func waitUntilPoweredOn() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                switch self.central.state {
                case .poweredOn: c.resume()
                case .poweredOff: c.resume(throwing: PendantError.bluetoothOff)
                case .unauthorized: c.resume(throwing: PendantError.bluetoothNotAllowed)
                case .unsupported: c.resume(throwing: PendantError.failed("This device has no Bluetooth LE."))
                default:
                    self.stateWaiter = c
                    self.queue.asyncAfter(deadline: .now() + 10) {
                        if let w = self.stateWaiter {
                            self.stateWaiter = nil
                            w.resume(throwing: PendantError.timedOut("waiting for Bluetooth"))
                        }
                    }
                }
            }
        }
    }

    private func findPendant(knownID: UUID?) async throws -> CBPeripheral {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<CBPeripheral, Error>) in
            queue.async {
                let service = CBUUID(string: PendantUUID.service)
                if let knownID, let p = self.central.retrievePeripherals(withIdentifiers: [knownID]).first {
                    c.resume(returning: p)
                    return
                }
                if let p = self.central.retrieveConnectedPeripherals(withServices: [service]).first {
                    c.resume(returning: p)
                    return
                }
                self.foundWaiter = c
                self.central.scanForPeripherals(withServices: [service])
                self.queue.asyncAfter(deadline: .now() + 15) {
                    if let w = self.foundWaiter {
                        self.foundWaiter = nil
                        self.central.stopScan()
                        w.resume(throwing: PendantError.notFound)
                    }
                }
            }
        }
    }

    private func connect(_ p: CBPeripheral) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                self.peripheral = p
                p.delegate = self
                self.isDisconnected = false
                self.connectWaiter = c
                self.central.connect(p)
                self.queue.asyncAfter(deadline: .now() + 20) {
                    if let w = self.connectWaiter {
                        self.connectWaiter = nil
                        self.central.cancelPeripheralConnection(p)
                        w.resume(throwing: PendantError.notFound)
                    }
                }
            }
        }
    }

    /// Finds the pendant's characteristics and turns on notifications.
    private func discover() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                self.setupWaiter = c
                self.peripheral?.discoverServices([CBUUID(string: PendantUUID.service)])
                self.queue.asyncAfter(deadline: .now() + 20) {
                    if let w = self.setupWaiter {
                        self.setupWaiter = nil
                        w.resume(throwing: PendantError.timedOut("setting up the connection"))
                    }
                }
            }
        }
    }

    private func send(_ command: Command, expectsReply: Bool) async throws {
        let fragments: [Fragment] = await withCheckedContinuation { c in
            queue.async {
                let message = command.encoded(requestID: self.nextRequestID, expectsReply: expectsReply)
                self.nextRequestID += 1
                let index = self.nextFragmentIndex
                self.nextFragmentIndex += 1
                c.resume(returning: Fragment.split(message, index: index, size: self.fragmentSize))
            }
        }
        for fragment in fragments {
            try await write(fragment.encoded())
        }
    }

    private func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async {
                guard !self.isDisconnected, let p = self.peripheral, let ch = self.writeChar else {
                    c.resume(throwing: PendantError.disconnected)
                    return
                }
                if self.writeWithResponse {
                    self.writeWaiter = c
                    p.writeValue(data, for: ch, type: .withResponse)
                    self.queue.asyncAfter(deadline: .now() + 15) {
                        if let w = self.writeWaiter {
                            self.writeWaiter = nil
                            w.resume(throwing: PendantError.timedOut("sending to the pendant"))
                        }
                    }
                } else {
                    p.writeValue(data, for: ch, type: .withoutResponse)
                    c.resume()
                }
            }
        }
    }

    /// The next whole message from the pendant, or nil after `timeout` seconds
    /// of silence or when the pendant disconnects.
    private func nextMessage(timeout: TimeInterval) async -> Data? {
        await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
            queue.async {
                if !self.inbox.isEmpty {
                    c.resume(returning: self.inbox.removeFirst())
                    return
                }
                if self.isDisconnected {
                    c.resume(returning: nil)
                    return
                }
                self.inboxWaiterID += 1
                let id = self.inboxWaiterID
                self.inboxWaiter = c
                self.queue.asyncAfter(deadline: .now() + timeout) {
                    if self.inboxWaiterID == id, let w = self.inboxWaiter {
                        self.inboxWaiter = nil
                        w.resume(returning: nil)
                    }
                }
            }
        }
    }

    private func disconnected() async -> Bool {
        await withCheckedContinuation { c in queue.async { c.resume(returning: self.isDisconnected) } }
    }

    private func stopWasRequested() async -> Bool {
        await withCheckedContinuation { c in queue.async { c.resume(returning: self.stopRequested) } }
    }

    private func disconnect() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async {
                if let p = self.peripheral, !self.isDisconnected {
                    self.central.cancelPeripheralConnection(p)
                }
                c.resume()
            }
        }
    }

    private static func mapped(_ error: Error) -> Error {
        let ns = error as NSError
        if ns.domain == CBATTErrorDomain,
           ns.code == CBATTError.insufficientEncryption.rawValue || ns.code == CBATTError.insufficientAuthentication.rawValue {
            return PendantError.pairedElsewhere
        }
        return PendantError.failed(error.localizedDescription)
    }
}

// MARK: - CoreBluetooth callbacks (all on `queue`)

extension PendantLink: CBCentralManagerDelegate, CBPeripheralDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard let w = stateWaiter else { return }
        switch central.state {
        case .poweredOn: stateWaiter = nil; w.resume()
        case .poweredOff: stateWaiter = nil; w.resume(throwing: PendantError.bluetoothOff)
        case .unauthorized: stateWaiter = nil; w.resume(throwing: PendantError.bluetoothNotAllowed)
        case .unsupported: stateWaiter = nil; w.resume(throwing: PendantError.failed("This device has no Bluetooth LE."))
        default: break
        }
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard let w = foundWaiter else { return }
        foundWaiter = nil
        central.stopScan()
        w.resume(returning: peripheral)
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectWaiter?.resume()
        connectWaiter = nil
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        connectWaiter?.resume(throwing: error.map(Self.mapped) ?? PendantError.notFound)
        connectWaiter = nil
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        isDisconnected = true
        setupWaiter?.resume(throwing: PendantError.disconnected); setupWaiter = nil
        writeWaiter?.resume(throwing: PendantError.disconnected); writeWaiter = nil
        inboxWaiter?.resume(returning: nil); inboxWaiter = nil
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error { setupWaiter?.resume(throwing: Self.mapped(error)); setupWaiter = nil; return }
        guard let service = peripheral.services?.first(where: { $0.uuid == CBUUID(string: PendantUUID.service) }) else {
            setupWaiter?.resume(throwing: PendantError.missingCharacteristics); setupWaiter = nil
            return
        }
        peripheral.discoverCharacteristics([CBUUID(string: PendantUUID.write), CBUUID(string: PendantUUID.notify)], for: service)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error { setupWaiter?.resume(throwing: Self.mapped(error)); setupWaiter = nil; return }
        for ch in service.characteristics ?? [] {
            if ch.uuid == CBUUID(string: PendantUUID.write) { writeChar = ch }
            if ch.uuid == CBUUID(string: PendantUUID.notify) { notifyChar = ch }
        }
        guard let writeChar, let notifyChar else {
            setupWaiter?.resume(throwing: PendantError.missingCharacteristics); setupWaiter = nil
            return
        }
        // pendant-cli prefers acknowledged writes when the pendant offers them.
        writeWithResponse = writeChar.properties.contains(.write)
        // Leave room for the fragment's own header inside each Bluetooth packet
        // (pendant-cli uses the negotiated packet size minus 30, at least 150).
        let longest = peripheral.maximumWriteValueLength(for: writeWithResponse ? .withResponse : .withoutResponse)
        fragmentSize = max(150, min(468, longest - 27))
        peripheral.setNotifyValue(true, for: notifyChar)
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == CBUUID(string: PendantUUID.notify) else { return }
        if let error { setupWaiter?.resume(throwing: Self.mapped(error)) } else { setupWaiter?.resume() }
        setupWaiter = nil
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let w = writeWaiter else { return }
        writeWaiter = nil
        if let error { w.resume(throwing: Self.mapped(error)) } else { w.resume() }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == CBUUID(string: PendantUUID.notify), let value = characteristic.value,
              let fragment = try? Fragment.decode(value),
              let whole = reassembler.add(fragment) else { return }
        if let w = inboxWaiter {
            inboxWaiter = nil
            w.resume(returning: whole)
        } else {
            inbox.append(whole)
        }
    }
}
