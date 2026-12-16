#if canImport(IrohLib)
import Foundation
import IrohLib
#if canImport(Network)
import Network
#endif

/// Network changes. iroh notices few by itself on Apple platforms, so the
/// host watches the system's network path and tells it. Off Apple platforms
/// there is no path monitor: iroh's own watcher reads the kernel's interface
/// and route changes there (netlink on Linux), and `networkChanged()` is
/// still the way to say the app came back. iroh then rebinds
/// its sockets, reconnects to the relay and finds new paths for every
/// connection, which carry on across the switch. What the host waits on
/// itself is cut short: the SFU retries now, and links that failed on the
/// old network redial.
extension KeepTalkingIrohTransportHost {
    static let networkChangeSettle: Duration = .milliseconds(500)

    /// Tells the host the network may have changed. The host watches the
    /// system's network path itself; call this when the app returns from the
    /// background, which no path update announces. Harmless when nothing
    /// changed.
    public func networkChanged() {
        noteNetworkChange("app resumed")
    }

    #if canImport(Network)
    func startPathMonitor() -> NWPathMonitor {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            self?.pathUpdated(path)
        }
        monitor.start(queue: DispatchQueue(label: "KeepTalkingIrohTransportHost.path"))
        return monitor
    }

    private func pathUpdated(_ path: NWPath) {
        let interfaces = path.availableInterfaces.map(\.name).joined(separator: ", ")
        let description = interfaces.isEmpty ? "\(path.status)" : "\(path.status) via \(interfaces)"
        let first = state.withLockedValue { state -> Bool in
            defer {
                state.path = description
                state.pathSatisfied = path.status == .satisfied
            }
            return state.path == nil
        }
        // The first update is the path the endpoint was bound on.
        guard !first else { return }
        noteNetworkChange(description)
    }
    #endif

    /// Acts on the last of a burst of changes, once they settle.
    private func noteNetworkChange(_ reason: String) {
        let change = state.withLockedValue { state -> Int? in
            guard !state.isShutDown, state.endpoint != nil || !state.networkObservers.isEmpty else { return nil }
            state.networkChanges += 1
            return state.networkChanges
        }
        guard let change else { return }
        Task {
            try? await Task.sleep(for: Self.networkChangeSettle, clock: clock)
            await recoverFromNetworkChange(change, reason: reason)
        }
    }

    func observeNetworkChanges(_ id: UUID, _ observer: (@Sendable () async -> Void)?) {
        state.withLockedValue { $0.networkObservers[id] = observer }
    }

    private func recoverFromNetworkChange(_ change: Int, reason: String) async {
        let observers = state.withLockedValue { state in
            state.isShutDown || state.networkChanges != change ? [] : Array(state.networkObservers.values)
        }
        for observer in observers { Task { await observer() } }
        let recovery = state.withLockedValue { state -> (Endpoint, AsyncStream<Void>.Continuation?)? in
            guard !state.isShutDown, state.networkChanges == change, let endpoint = state.endpoint else {
                return nil
            }
            state.table.clearBackoff()
            state.bluetooth.discovery.lookSoon()
            let bell = state.sfu.retryBell
            if bell == nil, case .connecting = state.sfu.status { state.sfu.retryNow = true }
            return (endpoint, bell)
        }
        guard let recovery else { return }
        let (endpoint, bell) = recovery
        log("network changed (\(reason)): rebinding")
        await endpoint.networkChange()
        bell?.yield()
        keepMeshLinks(now: clock.now)
        notifyAllContexts { $0.routeMayHaveChanged() }
    }
}
#endif
