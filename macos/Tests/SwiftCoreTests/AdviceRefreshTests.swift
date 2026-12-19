import Foundation
import Testing
@testable import FuckingAdviceCore

@MainActor
private final class FakeConnectivity {
    var isConnected: Bool
    private(set) var waitCalls = 0
    private var waiter: CheckedContinuation<Void, Never>?

    init(isConnected: Bool) { self.isConnected = isConnected }

    func waitUntilConnected() async {
        waitCalls += 1
        guard !isConnected else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func connect() {
        isConnected = true
        waiter?.resume()
        waiter = nil
    }

    func disconnect() { isConnected = false }
}

private enum FetchFailure: LocalizedError {
    case offline
    var errorDescription: String? { "The Internet connection appears to be offline." }
}

private let testAdvice = AdviceRecord(id: 42, text: "Keep going.", fetchedAt: Date(timeIntervalSince1970: 1_800_000_000))

@Test func retryPolicyUsesBoundedExponentialDelays() {
    let policy = AdviceRetryPolicy.advice
    #expect(policy.maximumAttempts == 7)
    #expect(policy.delay(afterFailedAttempt: 0) == nil)
    #expect(policy.delay(afterFailedAttempt: 1) == 1)
    #expect(policy.delay(afterFailedAttempt: 2) == 2)
    #expect(policy.delay(afterFailedAttempt: 3) == 4)
    #expect(policy.delay(afterFailedAttempt: 4) == 8)
    #expect(policy.delay(afterFailedAttempt: 5) == 16)
    #expect(policy.delay(afterFailedAttempt: 6) == 32)
    #expect(policy.delay(afterFailedAttempt: 7) == nil)
}

@Test @MainActor func offlineStartupWaitsForConnectionBeforeFetching() async {
    let connectivity = FakeConnectivity(isConnected: false)
    var events: [AdviceRefreshEvent] = []
    var fetchCalls = 0
    var connectedAtFetch: [Bool] = []
    let refresher = AdviceRefresher(
        isConnected: { connectivity.isConnected },
        waitUntilConnected: { await connectivity.waitUntilConnected() },
        fetch: {
            fetchCalls += 1
            connectedAtFetch.append(connectivity.isConnected)
            return testAdvice
        },
        sleep: { _ in Issue.record("A connected retry sleep is unexpected") },
        onEvent: { events.append($0) }
    )

    let task = Task { await refresher.run() }
    while connectivity.waitCalls == 0 { await Task.yield() }
    #expect(fetchCalls == 0)
    #expect(connectivity.isConnected == false)
    #expect(events == [.waitingForConnection])

    connectivity.connect()
    let outcome = await task.value

    #expect(outcome == .updated(testAdvice))
    #expect(fetchCalls == 1)
    #expect(connectedAtFetch == [true])
    #expect(events == [.waitingForConnection, .fetching(attempt: 1)])
}

@Test @MainActor func failedRequestRetriesWithBackoffUntilSuccess() async {
    var attempts = 0
    var sleeps: [TimeInterval] = []
    var events: [AdviceRefreshEvent] = []
    let refresher = AdviceRefresher(
        policy: AdviceRetryPolicy(delays: [1, 2, 4]),
        isConnected: { true },
        waitUntilConnected: {},
        fetch: {
            attempts += 1
            if attempts < 3 { throw FetchFailure.offline }
            return testAdvice
        },
        sleep: { sleeps.append($0) },
        onEvent: { events.append($0) }
    )

    let outcome = await refresher.run()

    #expect(outcome == .updated(testAdvice))
    #expect(attempts == 3)
    #expect(sleeps == [1, 2])
    #expect(events.count == 5)
    #expect(events.first == .fetching(attempt: 1))
    if events.count == 5, case .retrying(let attempt, let delay, let message) = events[1] {
        #expect(attempt == 2)
        #expect(delay == 1)
        #expect(message == FetchFailure.offline.localizedDescription)
    } else {
        Issue.record("Expected a scheduled retry")
    }
    #expect(events.last == .fetching(attempt: 3))
}

@Test @MainActor func failedRequestStopsAfterRetryBudget() async {
    var attempts = 0
    var sleeps: [TimeInterval] = []
    var events: [AdviceRefreshEvent] = []
    let refresher = AdviceRefresher(
        policy: AdviceRetryPolicy(delays: [1, 2]),
        isConnected: { true },
        waitUntilConnected: {},
        fetch: {
            attempts += 1
            throw FetchFailure.offline
        },
        sleep: { sleeps.append($0) },
        onEvent: { events.append($0) }
    )

    let outcome = await refresher.run()

    #expect(outcome == .failed(FetchFailure.offline.localizedDescription))
    #expect(attempts == 3)
    #expect(sleeps == [1, 2])
    #expect(events.count == 5)
    #expect(events.last == .fetching(attempt: 3))
    if events.count == 5, case .retrying(let attempt, let delay, _) = events[3] {
        #expect(attempt == 3)
        #expect(delay == 2)
    } else {
        Issue.record("Expected the final retry to be scheduled")
    }
}

@Test @MainActor func restoredConnectionResetsRetryBudget() async {
    let connectivity = FakeConnectivity(isConnected: true)
    var attempts = 0
    var sleeps: [TimeInterval] = []
    var events: [AdviceRefreshEvent] = []
    let refresher = AdviceRefresher(
        policy: AdviceRetryPolicy(delays: [1]),
        isConnected: { connectivity.isConnected },
        waitUntilConnected: { await connectivity.waitUntilConnected() },
        fetch: {
            attempts += 1
            if attempts == 1 {
                connectivity.disconnect()
                throw FetchFailure.offline
            }
            return testAdvice
        },
        sleep: { sleeps.append($0) },
        onEvent: { events.append($0) }
    )

    let task = Task { await refresher.run() }
    while connectivity.waitCalls == 0 { await Task.yield() }
    #expect(attempts == 1)
    #expect(sleeps == [1])

    connectivity.connect()
    let outcome = await task.value

    #expect(outcome == .updated(testAdvice))
    #expect(attempts == 2)
    #expect(sleeps == [1])
    #expect(events == [
        .fetching(attempt: 1),
        .retrying(attempt: 2, delay: 1, message: FetchFailure.offline.localizedDescription),
        .waitingForConnection,
        .fetching(attempt: 1),
    ])
}
