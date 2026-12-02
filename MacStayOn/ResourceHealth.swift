import Foundation

/// A safety net for slow leaks, whatever causes them.
///
/// MacStayOn stays open for days, and twice it wore down until Turn On failed:
/// open files piled up until macOS refused to start anything. Those causes are
/// fixed (see `ProcessRunner`). This is for the one nobody has found yet: the
/// app watches its own open files and threads, and if they ever climb far past
/// normal it restarts itself, long before anything stops working, and only
/// while Stay Awake is off and nothing is going on.
enum ResourceHealth {
    struct Reading: Equatable {
        var openFiles: Int
        var threads: Int
    }

    /// Normal is about 40 open files; trouble started near 4,900.
    static let openFileLimit = 500
    /// Normal is about 10 threads; the stuck app had over 120.
    static let threadLimit = 100
    /// Readings in a row (a minute apart) before acting, so a brief burst doesn't count.
    static let readingsNeeded = 2
    /// Never restart a fresh launch: if the numbers are high from the start, restarting won't help.
    static let minimumUptime: TimeInterval = 30 * 60
    /// And at most once in a while, so nothing can turn this into a restart loop.
    static let minimumGapBetweenRestarts: TimeInterval = 6 * 3600

    static let lastRestartKey = "macStayOnLastSelfRestart"
    static let lastRestartReasonKey = "macStayOnLastSelfRestartReason"

    static func isUnhealthy(_ reading: Reading) -> Bool {
        reading.openFiles > openFileLimit || reading.threads > threadLimit
    }

    /// Restart only when it's clearly needed and can't interrupt anything.
    /// `isBusy`: Stay Awake is on, a Turn On is in progress, or the menu or guide is open.
    static func shouldRestart(
        unhealthyReadingsInARow: Int,
        isBusy: Bool,
        uptime: TimeInterval,
        sinceLastRestart: TimeInterval?
    ) -> Bool {
        guard unhealthyReadingsInARow >= readingsNeeded, !isBusy, uptime >= minimumUptime else { return false }
        if let sinceLastRestart, sinceLastRestart < minimumGapBetweenRestarts { return false }
        return true
    }

    // MARK: Measuring (cheap: no helper processes)

    static func currentReading() -> Reading {
        Reading(openFiles: openFileCount(), threads: threadCount())
    }

    static func openFileCount() -> Int {
        (0..<Int32(8192)).reduce(0) { $0 + (fcntl($1, F_GETFD) != -1 ? 1 : 0) }
    }

    static func threadCount() -> Int {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return 0 }
        vm_deallocate(
            mach_task_self_,
            vm_address_t(UInt(bitPattern: list)),
            vm_size_t(count) * vm_size_t(MemoryLayout<thread_t>.size)
        )
        return Int(count)
    }
}
