import Foundation

/// The current time and one-shot timers, behind a protocol so tests don't have to wait.
@MainActor
protocol Scheduling: AnyObject {
    var now: TimeInterval { get }
    /// Like `now`, but it also counts the time the Mac spends asleep. Never for timers.
    var nowIncludingSleep: TimeInterval { get }
    /// Runs `action` once after `delay`, unless the returned token is released or cancelled.
    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> ScheduledAction
}

final class ScheduledAction {
    private let onCancel: () -> Void
    init(onCancel: @escaping () -> Void) { self.onCancel = onCancel }
    func cancel() { onCancel() }
    deinit { onCancel() }
}

@MainActor
final class SystemScheduler: Scheduling {
    /// Keeps counting while the Mac is awake only, like the timers themselves.
    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    var nowIncludingSleep: TimeInterval { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }

    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> ScheduledAction {
        let timer = Timer(timeInterval: delay, repeats: false) { _ in MainActor.assumeIsolated { action() } }
        timer.tolerance = delay * 0.1
        RunLoop.main.add(timer, forMode: .common)
        nonisolated(unsafe) let unsafeTimer = timer
        return ScheduledAction { unsafeTimer.invalidate() }
    }
}

/// Merges bursts of notifications into a single call.
@MainActor
final class Coalescer {
    private let scheduler: any Scheduling
    private let delay: TimeInterval
    private let action: @MainActor () -> Void
    private var pending: ScheduledAction?

    init(scheduler: any Scheduling, delay: TimeInterval, action: @escaping @MainActor () -> Void) {
        self.scheduler = scheduler
        self.delay = delay
        self.action = action
    }

    func trigger() {
        guard pending == nil else { return }
        pending = scheduler.schedule(after: delay) { [weak self] in
            self?.pending = nil
            self?.action()
        }
    }
}
