import Foundation

/// A reliable, ordered stream of bytes to one nearby device.
protocol KeepTalkingBluetoothPipe: AnyObject, Sendable {
    /// The next bytes in order, or nil once the other side closed.
    func read() async throws -> Data?
    func write(_ bytes: Data) async throws
    func close()
}

/// What finds nearby devices and opens pipes to them: CoreBluetooth on a
/// device (`KeepTalkingCoreBluetoothMedium`), memory in tests.
///
/// It knows nothing about who a device is. Adverts carry a prefix of the
/// radio's key so the two sides can agree who opens the pipe; the key itself
/// is proven by the session's handshake (`KeepTalkingBluetoothSession`).
protocol KeepTalkingBluetoothMedium: AnyObject, Sendable {
    var isPoweredOn: Bool { get }

    /// Advertises `prefix`, scans, and hands every pipe a nearby device
    /// opens to `incoming`.
    func start(
        advertising prefix: Data,
        incoming: @escaping @Sendable (any KeepTalkingBluetoothPipe) -> Void
    ) async throws

    /// Stops advertising and scanning. Pipes already open stay up.
    func stop() async

    /// Devices seen lately whose advert carried a prefix.
    func nearby() -> [(deviceID: String, prefix: Data)]

    func open(deviceID: String) async throws -> any KeepTalkingBluetoothPipe
}

enum KeepTalkingBluetoothError: LocalizedError {
    case unavailable
    case poweredOff
    case deviceGone
    case closed
    case handshakeFailed
    case wrongDevice
    case malformed
    case frameTooLarge
    case timedOut(Duration)

    var errorDescription: String? {
        switch self {
            case .unavailable: return "This device has no Bluetooth."
            case .poweredOff: return "Bluetooth is off or not allowed."
            case .deviceGone: return "The device is no longer nearby."
            case .closed: return "The Bluetooth link closed."
            case .handshakeFailed: return "The device failed the Bluetooth handshake."
            case .wrongDevice: return "Another device answered than the one dialled."
            case .malformed: return "The device sent something that isn't a KeepTalking frame."
            case .frameTooLarge: return "The device sent a frame over the size limit."
            case .timedOut(let timeout): return "No Bluetooth link within \(timeout)."
        }
    }
}

/// Where Bluetooth doesn't exist: nothing nearby, nothing to open.
final class KeepTalkingNoBluetoothMedium: KeepTalkingBluetoothMedium {
    var isPoweredOn: Bool { false }

    func start(
        advertising prefix: Data,
        incoming: @escaping @Sendable (any KeepTalkingBluetoothPipe) -> Void
    ) async throws {
        throw KeepTalkingBluetoothError.unavailable
    }

    func stop() async {}

    func nearby() -> [(deviceID: String, prefix: Data)] { [] }

    func open(deviceID: String) async throws -> any KeepTalkingBluetoothPipe {
        throw KeepTalkingBluetoothError.unavailable
    }
}
