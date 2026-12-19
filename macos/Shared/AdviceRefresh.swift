import Foundation

struct AdviceRetryPolicy: Equatable, Sendable {
    let delays: [TimeInterval]

    static let advice = AdviceRetryPolicy(delays: [1, 2, 4, 8, 16, 32])

    var maximumAttempts: Int { delays.count + 1 }

    func delay(afterFailedAttempt attempt: Int) -> TimeInterval? {
        guard attempt >= 1, attempt <= delays.count else { return nil }
        return delays[attempt - 1]
    }
}

enum AdviceRefreshEvent: Equatable {
    case waitingForConnection
    case fetching(attempt: Int)
    case retrying(attempt: Int, delay: TimeInterval, message: String)
}

enum AdviceRefreshOutcome: Equatable {
    case updated(AdviceRecord)
    case failed(String)
    case cancelled
}

@MainActor
struct AdviceRefresher {
    typealias Sleep = @MainActor (TimeInterval) async throws -> Void

    let policy: AdviceRetryPolicy
    let isConnected: @MainActor () -> Bool
    let waitUntilConnected: @MainActor () async -> Void
    let fetch: @MainActor () async throws -> AdviceRecord
    let sleep: Sleep
    let onEvent: @MainActor (AdviceRefreshEvent) -> Void

    init(
        policy: AdviceRetryPolicy = .advice,
        isConnected: @escaping @MainActor () -> Bool,
        waitUntilConnected: @escaping @MainActor () async -> Void,
        fetch: @escaping @MainActor () async throws -> AdviceRecord,
        sleep: @escaping Sleep = { delay in try await Task.sleep(for: .seconds(delay)) },
        onEvent: @escaping @MainActor (AdviceRefreshEvent) -> Void = { _ in }
    ) {
        self.policy = policy
        self.isConnected = isConnected
        self.waitUntilConnected = waitUntilConnected
        self.fetch = fetch
        self.sleep = sleep
        self.onEvent = onEvent
    }

    func run() async -> AdviceRefreshOutcome {
        var attempt = 0
        while !Task.isCancelled {
            guard isConnected() else {
                onEvent(.waitingForConnection)
                await waitUntilConnected()
                if Task.isCancelled { return .cancelled }
                attempt = 0
                continue
            }
            attempt += 1
            onEvent(.fetching(attempt: attempt))
            do {
                let advice = try await fetch()
                guard !Task.isCancelled else { return .cancelled }
                return .updated(advice)
            } catch {
                if Task.isCancelled { return .cancelled }
                guard let delay = policy.delay(afterFailedAttempt: attempt) else {
                    return .failed(error.localizedDescription)
                }
                onEvent(.retrying(attempt: attempt + 1, delay: delay, message: error.localizedDescription))
                do {
                    try await sleep(delay)
                } catch {
                    return .cancelled
                }
            }
        }
        return .cancelled
    }
}
