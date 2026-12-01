#if canImport(IrohLib)
import Foundation
import IrohLib
import NIOConcurrencyHelpers

/// The process's one Bluetooth endpoint, lent to one transport host at a time.
///
/// `iroh-ble-transport` can't be torn down: closing the iroh endpoint leaves
/// its BLE stack — advertising, scanning, serving its GATT service — running
/// until the process exits, and blew can't remove services, so a rebound
/// endpoint would stack a second GATT table that a peer's subscribe could
/// land on (the pipe connected, carried nothing, drained after 45 s).
///
/// So the endpoint is bound once, with a key fixed for the process, and never
/// closed. A host `claim`s it while it wants Bluetooth and `release`s it
/// after; incoming connections go to the current holder and are refused
/// otherwise. With no holder the radio is paused — no scanning, no
/// advertising — and the next claim resumes it.
final class KeepTalkingIrohBluetoothRadio: @unchecked Sendable {
    static let shared = KeepTalkingIrohBluetoothRadio()

    enum RadioError: LocalizedError {
        case inUse

        var errorDescription: String? {
            switch self {
                case .inUse: return "Bluetooth is in use by another transport host in this process."
            }
        }
    }

    /// Endpoint id of the Bluetooth endpoint, fixed for the process so the id
    /// a host announces in presence never goes stale.
    let endpointID: Data
    private let secret: Data
    private let state = NIOLockedValueBox(State())

    private struct State {
        var bind: Task<Endpoint, Error>?
        var bindToken: UUID?
        weak var holder: KeepTalkingIrohTransportHost?
        /// The last pause/resume and its error; each one waits for the one
        /// before.
        var radioSwitch: Task<(any Error)?, Never>?
        #if canImport(CoreBluetooth)
        var identityReader: KeepTalkingIrohBluetoothIdentityReader?
        #endif
    }

    private init() {
        let key = SecretKey.generate()
        secret = key.toBytes()
        endpointID = key.public().toBytes()
    }

    /// Lends the endpoint to `host`, binding it on first use and resuming the
    /// radio. Fails while another live host holds it.
    func claim(for host: KeepTalkingIrohTransportHost) async throws -> Endpoint {
        let (bind, bindToken) = try state.withLockedValue { state -> (Task<Endpoint, Error>, UUID) in
            if let holder = state.holder, holder !== host { throw RadioError.inUse }
            state.holder = host
            if let bind = state.bind, let token = state.bindToken { return (bind, token) }
            let token = UUID()
            let bind = Task { try await self.bindEndpoint() }
            state.bind = bind
            state.bindToken = token
            return (bind, token)
        }
        let endpoint: Endpoint
        do {
            endpoint = try await bind.value
        } catch {
            state.withLockedValue { state in
                if state.bindToken == bindToken {
                    state.bind = nil
                    state.bindToken = nil
                }
                if state.holder === host { state.holder = nil }
            }
            throw error
        }
        guard state.withLockedValue({ $0.holder === host }) else {
            throw CancellationError()
        }
        // A radio that didn't come back (adapter not on yet) fails the claim,
        // so the host says so and claims again; the bound endpoint stays.
        if let failure = await switchRadio(endpoint, active: true, expectedHolder: host).value {
            state.withLockedValue { state in
                if state.holder === host { state.holder = nil }
            }
            throw failure
        }
        guard state.withLockedValue({ $0.holder === host }) else {
            _ = switchRadio(endpoint, active: false)
            throw CancellationError()
        }
        return endpoint
    }

    /// The full Bluetooth endpoint id a nearby device serves (see
    /// `KeepTalkingIrohBluetoothIdentityReader`); nil before the radio is up.
    func readIdentity(deviceID: String) async -> Data? {
        #if canImport(CoreBluetooth)
        guard let reader = state.withLockedValue({ $0.identityReader }) else { return nil }
        return await reader.read(deviceID: deviceID)
        #else
        return nil
        #endif
    }

    /// Gives the endpoint back; with no holder left the radio pauses.
    func release(from host: KeepTalkingIrohTransportHost) {
        let endpoint = state.withLockedValue { state -> Task<Endpoint, Error>? in
            guard state.holder === host else { return nil }
            state.holder = nil
            return state.bind
        }
        guard let endpoint else { return }
        Task {
            guard let endpoint = try? await endpoint.value else { return }
            _ = self.switchRadio(endpoint, active: false)
        }
    }

    /// Queues a pause or resume behind the previous one, so a release then
    /// claim can't end with the radio paused while held or active without a holder.
    private func switchRadio(
        _ endpoint: Endpoint,
        active: Bool,
        expectedHolder: KeepTalkingIrohTransportHost? = nil
    ) -> Task<(any Error)?, Never> {
        state.withLockedValue { state in
            let previous = state.radioSwitch
            let task = Task { () -> (any Error)? in
                _ = await previous?.value
                let shouldRun = self.state.withLockedValue { state -> Bool in
                    if active {
                        guard let expectedHolder else { return state.holder != nil }
                        return state.holder === expectedHolder
                    } else {
                        return state.holder == nil
                    }
                }
                guard shouldRun else { return nil }
                do {
                    try await endpoint.bleSetRadioActive(active: active)
                    return nil
                } catch {
                    return error
                }
            }
            state.radioSwitch = task
            return task
        }
    }

    private func bindEndpoint() async throws -> Endpoint {
        let endpoint = try await Endpoint.bind(
            options: EndpointOptions(
                preset: presetMinimal(),
                secretKey: secret,
                alpns: [KeepTalkingIrohTransportHost.peerALPN],
                relayMode: RelayMode.disabled(),
                ble: true,
                clearIpTransports: true
            )
        )
        #if canImport(CoreBluetooth)
        let reader = KeepTalkingIrohBluetoothIdentityReader()
        state.withLockedValue { $0.identityReader = reader }
        #endif
        Task { await self.acceptLoop(endpoint) }
        return endpoint
    }

    private func acceptLoop(_ endpoint: Endpoint) async {
        while let incoming = await endpoint.acceptNext() {
            if let holder = state.withLockedValue({ $0.holder }) {
                holder.acceptBluetooth(incoming)
            } else {
                Task { try? await incoming.refuse() }
            }
        }
    }
}
#endif
