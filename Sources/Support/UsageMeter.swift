import Foundation

/// Counts, by the second, how long a session listens and acts today, against the user's daily
/// budget. Notices at 10–40 % and 60–90 %; at 50 % and 100 % it pauses and asks to continue,
/// and a "continue" holds until the day resets. Local only: there is no billing server.
@MainActor
final class UsageMeter {
    enum Event: Equatable {
        case notice(percent: Int)
        case askToContinue(percent: Int)
    }

    var onEvent: (Event) -> Void = { _ in }

    private let defaults = UserDefaults.standard
    private var timer: Timer?
    private var day: String { Self.dayFormatter.string(from: Date()) }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// Seconds used today.
    private(set) var secondsToday: Int {
        get { defaults.string(forKey: "usageDay") == day ? defaults.integer(forKey: "usageSeconds") : 0 }
        set {
            if defaults.string(forKey: "usageDay") != day {
                defaults.set(day, forKey: "usageDay")
                defaults.set([Int](), forKey: "usageAnnounced")
                defaults.set([Int](), forKey: "usageContinued")
            }
            defaults.set(newValue, forKey: "usageSeconds")
        }
    }

    var budgetSeconds: Int { Settings.shared.usageBudgetMinutes * 60 }

    var percent: Int {
        guard budgetSeconds > 0 else { return 0 }
        return min(999, secondsToday * 100 / budgetSeconds)
    }

    /// Whether the user already said "continue" at this pause point today.
    private func continued(_ p: Int) -> Bool { (defaults.array(forKey: "usageContinued") as? [Int] ?? []).contains(p) }

    func start() {
        stop()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// The user chose to keep going past a pause point.
    func allowContinue() {
        let p = percent >= 100 ? 100 : 50
        var list = defaults.array(forKey: "usageContinued") as? [Int] ?? []
        list.append(p)
        defaults.set(list, forKey: "usageContinued")
    }

    /// True if a pause point is waiting for the user's "continue".
    var mustAsk: Bool {
        guard budgetSeconds > 0 else { return false }
        if percent >= 100 { return !continued(100) }
        if percent >= 50 { return !continued(50) }
        return false
    }

    private func tick() {
        secondsToday += 1
        guard budgetSeconds > 0 else { return }
        let p = percent
        var announced = defaults.array(forKey: "usageAnnounced") as? [Int] ?? []
        for mark in [10, 20, 30, 40, 50, 60, 70, 80, 90, 100] where p >= mark && !announced.contains(mark) {
            announced.append(mark)
            defaults.set(announced, forKey: "usageAnnounced")
            if (mark == 50 && !continued(50)) || (mark == 100 && !continued(100)) {
                onEvent(.askToContinue(percent: mark))
            } else {
                onEvent(.notice(percent: mark))
            }
        }
    }
}
