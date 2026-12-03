import Foundation

/// PIN을 여러 번 틀리면 잠시 연결을 막는다.
///
/// 세션은 PIN이 틀리면 끊기고, 상대는 새 연결로 다시 시도할 수 있다.
/// 그래서 실패 횟수는 세션이 아니라 앱 전체(HostController)에서 하나로 센다.
/// 어느 스레드에서 불러도 된다.
final class PINGuard: @unchecked Sendable {
    /// 이 횟수만큼 연달아 틀리면 잠근다.
    let maxFailures: Int
    /// 첫 잠금 시간. 잠길 때마다 두 배로 늘어나고 `maxLockout`에서 멈춘다.
    let baseLockout: TimeInterval
    let maxLockout: TimeInterval

    private let lock = NSLock()
    private let now: () -> Date
    private var failures = 0
    private var lockouts = 0
    private var lockedUntil: Date?

    init(maxFailures: Int = 5, baseLockout: TimeInterval = 30, maxLockout: TimeInterval = 600,
         now: @escaping () -> Date = Date.init) {
        self.maxFailures = maxFailures
        self.baseLockout = baseLockout
        self.maxLockout = maxLockout
        self.now = now
    }

    /// 잠겨 있으면 남은 시간(초), 아니면 nil.
    func remainingLockout() -> TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        guard let until = lockedUntil else { return nil }
        let left = until.timeIntervalSince(now())
        if left <= 0 {
            lockedUntil = nil
            return nil
        }
        return left
    }

    /// PIN을 확인하고 결과를 기록한다. 잠겨 있으면 PIN이 맞아도 거절한다.
    func verify(_ candidate: String, against pin: String) -> Result {
        if let left = remainingLockout() { return .locked(seconds: Int(left.rounded(.up))) }
        lock.lock(); defer { lock.unlock() }
        if Self.constantTimeEquals(candidate, pin) {
            failures = 0
            lockouts = 0
            return .accepted
        }
        failures += 1
        guard failures >= maxFailures else { return .wrong(remaining: maxFailures - failures) }
        let duration = min(maxLockout, baseLockout * pow(2, Double(lockouts)))
        lockouts += 1
        failures = 0
        lockedUntil = now().addingTimeInterval(duration)
        return .locked(seconds: Int(duration.rounded(.up)))
    }

    /// PIN을 새로 만들면 기록을 지운다.
    func reset() {
        lock.lock(); defer { lock.unlock() }
        failures = 0
        lockouts = 0
        lockedUntil = nil
    }

    enum Result: Equatable {
        case accepted
        /// 틀림. 잠기기 전까지 남은 시도 횟수.
        case wrong(remaining: Int)
        /// 잠김. 다시 시도할 수 있을 때까지 남은 초.
        case locked(seconds: Int)
    }

    /// 앞부분이 맞는지에 따라 걸리는 시간이 달라지지 않게 끝까지 비교한다.
    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        var diff = UInt8(truncatingIfNeeded: x.count ^ y.count)
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0
            let q = i < y.count ? y[i] : 0
            diff |= p ^ q
        }
        return diff == 0
    }
}
