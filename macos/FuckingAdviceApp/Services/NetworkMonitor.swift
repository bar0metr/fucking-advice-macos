import Foundation
import Network

@MainActor
final class NetworkMonitor {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.nikitaparfenovich.FuckingAdvice.network-monitor")
    private(set) var isConnected = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let connected = path.status == .satisfied
            Task { @MainActor [weak self] in self?.setConnected(connected) }
        }
        monitor.start(queue: queue)
    }

    func waitUntilConnected() async {
        guard !isConnected, !Task.isCancelled else { return }
        let id = UUID()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiters[id] = continuation
        }
    }

    private func setConnected(_ connected: Bool) {
        isConnected = connected
        guard connected else { return }
        let continuations = waiters.values
        waiters.removeAll()
        continuations.forEach { $0.resume() }
    }
}
