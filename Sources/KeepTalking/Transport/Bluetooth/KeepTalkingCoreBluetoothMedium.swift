#if canImport(CoreBluetooth) && (os(iOS) || os(macOS))
@preconcurrency import CoreBluetooth
import Foundation
import NIOConcurrencyHelpers

/// Bluetooth LE as the radio's medium.
///
/// Every device is both sides at once. As a peripheral it listens on an
/// L2CAP channel and advertises two service ids: the KeepTalking one, and one
/// that carries the prefix of its radio's key. Its one characteristic says
/// which channel number (PSM) to open. As a central it scans for the
/// KeepTalking service, and to open a pipe it connects, reads that number
/// and opens the channel. The channel's byte streams are the pipe.
///
/// Stopping really stops: no advertising, no scanning. Channels that are open
/// stay up until their pipe closes.
final class KeepTalkingCoreBluetoothMedium: NSObject, KeepTalkingBluetoothMedium, @unchecked Sendable {
    static var service: CBUUID { CBUUID(string: "4B540001-8E45-4C2C-B3A5-331F3098B5C2") }
    static var channelNumber: CBUUID { CBUUID(string: "4B540002-8E45-4C2C-B3A5-331F3098B5C2") }
    /// The first four bytes of the service id that carries a key prefix.
    static let prefixMarker = Data([0x4B, 0x54, 0x70, 0x66])
    static let prefixLength = 12
    static let seenFor: TimeInterval = 30
    static let openTimeout: TimeInterval = 15
    static let powerTimeout: TimeInterval = 5

    private struct Seen {
        let peripheral: CBPeripheral
        let prefix: Data
        var at: Date
    }

    private struct Opening {
        let peripheral: CBPeripheral
        let token: UUID
        let continuation: CheckedContinuation<any KeepTalkingBluetoothPipe, Error>
    }

    private struct Snapshot {
        var isPoweredOn = false
        var nearby: [UUID: (prefix: Data, at: Date)] = [:]
    }

    private let queue = DispatchQueue(label: "KeepTalkingSDK.bluetooth")
    private let snapshot = NIOLockedValueBox(Snapshot())

    // Everything below is touched on `queue` only.
    private var central: CBCentralManager?
    private var peripheral: CBPeripheralManager?
    private var isActive = false
    private var prefix = Data()
    private var incoming: (@Sendable (any KeepTalkingBluetoothPipe) -> Void)?
    private var psm: CBL2CAPPSM?
    private var isPublishing = false
    private var isAddingService = false
    private var isServiceAdded = false
    private var seen: [UUID: Seen] = [:]
    private var openings: [UUID: Opening] = [:]
    private var starting: (token: UUID, continuation: CheckedContinuation<Void, Error>)?

    // MARK: - Medium

    var isPoweredOn: Bool { snapshot.withLockedValue(\.isPoweredOn) }

    func start(
        advertising prefix: Data,
        incoming: @escaping @Sendable (any KeepTalkingBluetoothPipe) -> Void
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                self.prefix = Data(prefix.prefix(Self.prefixLength))
                self.incoming = incoming
                self.isActive = true
                let quiet = [CBCentralManagerOptionShowPowerAlertKey: false]
                if self.central == nil {
                    self.central = CBCentralManager(delegate: self, queue: self.queue, options: quiet)
                }
                if self.peripheral == nil {
                    self.peripheral = CBPeripheralManager(
                        delegate: self, queue: self.queue,
                        options: [CBPeripheralManagerOptionShowPowerAlertKey: false])
                }
                self.starting?.continuation.resume(throwing: CancellationError())
                let token = UUID()
                self.starting = (token, continuation)
                self.queue.asyncAfter(deadline: .now() + Self.powerTimeout) {
                    guard self.starting?.token == token else { return }
                    self.settleStart(throwing: KeepTalkingBluetoothError.poweredOff)
                }
                self.refresh()
            }
        }
    }

    func stop() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.isActive = false
                self.settleStart(throwing: CancellationError())
                self.refresh()
                continuation.resume()
            }
        }
    }

    func nearby() -> [(deviceID: String, prefix: Data)] {
        let cutoff = Date().addingTimeInterval(-Self.seenFor)
        return snapshot.withLockedValue { snapshot in
            snapshot.nearby.filter { $0.value.at >= cutoff }.map { ($0.key.uuidString, $0.value.prefix) }
        }
    }

    func open(deviceID: String) async throws -> any KeepTalkingBluetoothPipe {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard let id = UUID(uuidString: deviceID), let central = self.central, central.state == .poweredOn,
                    self.openings[id] == nil,
                    let device = self.seen[id]?.peripheral
                        ?? central.retrievePeripherals(withIdentifiers: [id]).first
                else {
                    continuation.resume(throwing: KeepTalkingBluetoothError.deviceGone)
                    return
                }
                let token = UUID()
                self.openings[id] = Opening(peripheral: device, token: token, continuation: continuation)
                device.delegate = self
                if device.state == .connected {
                    device.discoverServices([Self.service])
                } else {
                    central.connect(device)
                }
                self.queue.asyncAfter(deadline: .now() + Self.openTimeout) {
                    guard self.openings[id]?.token == token else { return }
                    self.settleOpening(id, throwing: KeepTalkingBluetoothError.deviceGone)
                    central.cancelPeripheralConnection(device)
                }
            }
        }
    }

    // MARK: - State

    private var isUsable: Bool {
        central?.state == .poweredOn && peripheral?.state == .poweredOn
    }

    private func settleStart(throwing error: (any Error)? = nil) {
        guard let starting else { return }
        self.starting = nil
        if let error {
            starting.continuation.resume(throwing: error)
        } else {
            starting.continuation.resume()
        }
    }

    private func settleOpening(_ id: UUID, throwing error: any Error) {
        openings.removeValue(forKey: id)?.continuation.resume(throwing: error)
    }

    /// Brings scanning and advertising in line with `isActive` and the
    /// adapter's state, and answers a start that was waiting on the adapter.
    private func refresh() {
        guard let central, let peripheral else { return }
        snapshot.withLockedValue { $0.isPoweredOn = isUsable }
        if isActive, starting != nil {
            if isUsable {
                settleStart()
            } else if Self.isOff(central.state) || Self.isOff(peripheral.state) {
                settleStart(throwing: KeepTalkingBluetoothError.poweredOff)
            }
        }

        if central.state == .poweredOn {
            if isActive, !central.isScanning {
                central.scanForPeripherals(
                    withServices: [Self.service],
                    options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            } else if !isActive, central.isScanning {
                central.stopScan()
            }
        }

        guard peripheral.state == .poweredOn else {
            // A power cycle takes the published channel and the service away.
            psm = nil
            isPublishing = false
            isAddingService = false
            isServiceAdded = false
            return
        }
        guard isActive else {
            if peripheral.isAdvertising { peripheral.stopAdvertising() }
            return
        }
        guard let psm else {
            if !isPublishing {
                isPublishing = true
                peripheral.publishL2CAPChannel(withEncryption: false)
            }
            return
        }
        guard isServiceAdded else {
            guard !isAddingService else { return }
            isAddingService = true
            var number = psm.littleEndian
            let value = Data(bytes: &number, count: MemoryLayout<CBL2CAPPSM>.size)
            let characteristic = CBMutableCharacteristic(
                type: Self.channelNumber, properties: .read, value: value, permissions: .readable)
            let service = CBMutableService(type: Self.service, primary: true)
            service.characteristics = [characteristic]
            peripheral.removeAllServices()
            peripheral.add(service)
            return
        }
        if !peripheral.isAdvertising {
            peripheral.startAdvertising([
                CBAdvertisementDataServiceUUIDsKey: [Self.service, CBUUID(data: Self.prefixMarker + prefix)]
            ])
        }
    }

    private static func isOff(_ state: CBManagerState) -> Bool {
        state == .poweredOff || state == .unauthorized || state == .unsupported
    }

    /// A pipe we dialled drops its connection to the device when it closes.
    private func pipe(over channel: CBL2CAPChannel, dialled device: CBPeripheral?) -> ChannelPipe {
        let id = device?.identifier
        return ChannelPipe(channel: channel, queue: queue) { [weak self] in
            guard let self, let id, let central = self.central,
                let device = self.seen[id]?.peripheral ?? central.retrievePeripherals(withIdentifiers: [id]).first
            else { return }
            central.cancelPeripheralConnection(device)
        }
    }

    // MARK: - A pipe

    /// An L2CAP channel's two streams as a pipe. It keeps the channel alive:
    /// CoreBluetooth closes one nobody holds.
    private final class ChannelPipe: NSObject, KeepTalkingBluetoothPipe, StreamDelegate, @unchecked Sendable {
        private struct Outgoing {
            let bytes: Data
            var offset = 0
            let done: CheckedContinuation<Void, Error>
        }

        private let channel: CBL2CAPChannel
        private let queue: DispatchQueue
        private let onClose: @Sendable () -> Void
        private var inbox: [Data] = []
        private var reader: CheckedContinuation<Data?, Error>?
        private var outbox: [Outgoing] = []
        private var isEnded = false

        init(channel: CBL2CAPChannel, queue: DispatchQueue, onClose: @escaping @Sendable () -> Void) {
            self.channel = channel
            self.queue = queue
            self.onClose = onClose
            super.init()
            guard let input = channel.inputStream, let output = channel.outputStream else {
                isEnded = true
                return
            }
            input.delegate = self
            output.delegate = self
            CFReadStreamSetDispatchQueue(input, queue)
            CFWriteStreamSetDispatchQueue(output, queue)
            input.open()
            output.open()
        }

        func read() async throws -> Data? {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    if !self.inbox.isEmpty {
                        continuation.resume(returning: self.inbox.removeFirst())
                    } else if self.isEnded || self.reader != nil {
                        continuation.resume(returning: nil)
                    } else {
                        self.reader = continuation
                    }
                }
            }
        }

        func write(_ bytes: Data) async throws {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                queue.async {
                    guard !self.isEnded else {
                        done.resume(throwing: KeepTalkingBluetoothError.closed)
                        return
                    }
                    self.outbox.append(Outgoing(bytes: bytes, done: done))
                    self.flush()
                }
            }
        }

        func close() {
            queue.async { self.end() }
        }

        func stream(_ stream: Stream, handle event: Stream.Event) {
            switch event {
                case .hasBytesAvailable: drain()
                case .hasSpaceAvailable: flush()
                case .endEncountered, .errorOccurred: end()
                default: break
            }
        }

        private func drain() {
            guard !isEnded, let input = channel.inputStream else { return }
            var buffer = [UInt8](repeating: 0, count: 8192)
            while input.hasBytesAvailable {
                let count = input.read(&buffer, maxLength: buffer.count)
                guard count > 0 else {
                    if count < 0 { end() }
                    break
                }
                let bytes = Data(buffer[0..<count])
                if let reader {
                    self.reader = nil
                    reader.resume(returning: bytes)
                } else {
                    inbox.append(bytes)
                }
            }
        }

        private func flush() {
            guard !isEnded, let output = channel.outputStream else { return }
            while var next = outbox.first, output.hasSpaceAvailable {
                let written = next.bytes.withUnsafeBytes { raw -> Int in
                    guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return output.write(base + next.offset, maxLength: next.bytes.count - next.offset)
                }
                guard written >= 0 else {
                    end()
                    return
                }
                next.offset += written
                if next.offset == next.bytes.count {
                    outbox.removeFirst()
                    next.done.resume()
                } else {
                    outbox[0] = next
                    if written == 0 { return }
                }
            }
        }

        private func end() {
            guard !isEnded else { return }
            isEnded = true
            channel.inputStream?.close()
            channel.outputStream?.close()
            let waiting = outbox
            outbox = []
            waiting.forEach { $0.done.resume(throwing: KeepTalkingBluetoothError.closed) }
            reader?.resume(returning: nil)
            reader = nil
            onClose()
        }
    }
}

// MARK: - Central

extension KeepTalkingCoreBluetoothMedium: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn {
            seen = [:]
            snapshot.withLockedValue { $0.nearby = [:] }
            for id in Array(openings.keys) { settleOpening(id, throwing: KeepTalkingBluetoothError.poweredOff) }
        }
        refresh()
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let listed =
            (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
            + (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
        let carrier = listed.lazy.map(\.data).first {
            $0.count == Self.prefixMarker.count + Self.prefixLength
                && $0.prefix(Self.prefixMarker.count) == Self.prefixMarker
        }
        guard let carrier else { return }
        let prefix = Data(carrier.suffix(Self.prefixLength))
        let now = Date()
        seen[peripheral.identifier] = Seen(peripheral: peripheral, prefix: prefix, at: now)
        snapshot.withLockedValue { snapshot in
            snapshot.nearby[peripheral.identifier] = (prefix, now)
            if snapshot.nearby.count > 64 {
                let cutoff = now.addingTimeInterval(-Self.seenFor)
                snapshot.nearby = snapshot.nearby.filter { $0.value.at >= cutoff }
            }
        }
        if seen.count > 64 {
            let cutoff = now.addingTimeInterval(-Self.seenFor)
            seen = seen.filter { $0.value.at >= cutoff || openings[$0.key] != nil }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard openings[peripheral.identifier] != nil else { return }
        peripheral.discoverServices([Self.service])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        settleOpening(peripheral.identifier, throwing: KeepTalkingBluetoothError.deviceGone)
    }

    func centralManager(
        _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: (any Error)?
    ) {
        settleOpening(peripheral.identifier, throwing: KeepTalkingBluetoothError.deviceGone)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: (any Error)?) {
        guard openings[peripheral.identifier] != nil else { return }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.service }) else {
            return failOpening(of: peripheral)
        }
        peripheral.discoverCharacteristics([Self.channelNumber], for: service)
    }

    func peripheral(
        _ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: (any Error)?
    ) {
        guard openings[peripheral.identifier] != nil else { return }
        guard let number = service.characteristics?.first(where: { $0.uuid == Self.channelNumber }) else {
            return failOpening(of: peripheral)
        }
        peripheral.readValue(for: number)
    }

    func peripheral(
        _ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: (any Error)?
    ) {
        guard openings[peripheral.identifier] != nil, characteristic.uuid == Self.channelNumber else { return }
        guard let value = characteristic.value, value.count == MemoryLayout<CBL2CAPPSM>.size else {
            return failOpening(of: peripheral)
        }
        let psm = CBL2CAPPSM(value[value.startIndex]) | CBL2CAPPSM(value[value.startIndex + 1]) << 8
        peripheral.openL2CAPChannel(psm)
    }

    func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: (any Error)?) {
        guard let opening = openings.removeValue(forKey: peripheral.identifier) else { return }
        guard let channel, error == nil else {
            opening.continuation.resume(throwing: KeepTalkingBluetoothError.deviceGone)
            central?.cancelPeripheralConnection(peripheral)
            return
        }
        opening.continuation.resume(returning: pipe(over: channel, dialled: peripheral))
    }

    private func failOpening(of peripheral: CBPeripheral) {
        settleOpening(peripheral.identifier, throwing: KeepTalkingBluetoothError.deviceGone)
        central?.cancelPeripheralConnection(peripheral)
    }
}

// MARK: - Peripheral

extension KeepTalkingCoreBluetoothMedium: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        refresh()
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager, didPublishL2CAPChannel PSM: CBL2CAPPSM, error: (any Error)?
    ) {
        isPublishing = false
        guard error == nil else { return }
        psm = PSM
        refresh()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: (any Error)?) {
        isAddingService = false
        guard error == nil else { return }
        isServiceAdded = true
        refresh()
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager, didOpen channel: CBL2CAPChannel?, error: (any Error)?
    ) {
        guard let channel, error == nil else { return }
        let pipe = pipe(over: channel, dialled: nil)
        guard isActive, let incoming else { return pipe.close() }
        incoming(pipe)
    }
}
#endif
