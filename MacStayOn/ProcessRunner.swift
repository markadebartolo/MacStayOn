import Foundation

/// Runs short helper tools (`pmset`, `ps`, `system_profiler`) with a hard timeout.
///
/// MacStayOn runs `pmset` every few seconds for as long as it is open, so
/// anything that goes wrong once in a thousand runs goes wrong every day. So far:
/// - A hung `pmset` froze the menu bar through `waitUntilExit` on the main
///   run loop (MSO-7).
/// - Every run left its pipe open. After a day the app was out of file
///   descriptors and Turn On failed with AppleScript error -1757 (fixed in 1.5.7).
/// - Foundation's `Process.waitUntilExit()` on a background thread sometimes
///   never returned for a helper that had already exited (seen on a Mac that
///   sleeps and dark-wakes a lot). Each one parked a dispatch thread for good.
///   With the pool full, later runs never got to close their pipes, the app ran
///   out of descriptors again, and Turn On failed after Touch ID with "error of
///   type 100024" (fixed in 1.5.9).
///
/// So this type owns the helper's whole life and never waits on anything it
/// cannot bound:
/// - `posix_spawn` instead of `Process`: no run loop, no notification to miss.
/// - Output is read with `poll` and the exit is checked with
///   `waitpid(WNOHANG)`, both against one deadline on the uptime clock. That
///   clock stops while the Mac sleeps, so a helper frozen by sleep isn't
///   killed for it on wake.
/// - No dispatch queues. Off the main thread, the caller's own thread does the
///   work. On the main thread a short-lived thread does it while the run loop
///   keeps turning, because blocking the run loop freezes the menu bar.
/// - The pipe is closed, and the helper stopped and reaped, on every path.
enum ProcessRunner {
    struct Output {
        /// Same meaning as `Process.terminationStatus`: the exit code, or the
        /// number of the signal that ended the helper.
        let status: Int32
        let stdout: Data
    }

    /// Runs the helper and returns its exit status and output, or nil if it
    /// could not start or did not finish within `timeout` (it is then stopped).
    static func run(
        executable: String,
        arguments: [String],
        timeout: TimeInterval
    ) -> Output? {
        guard let helper = spawn(executable: executable, arguments: arguments) else { return nil }
        guard Thread.isMainThread else {
            return collect(helper, timeout: timeout)
        }

        let box = ResultBox()
        let thread = Thread { box.finish(collect(helper, timeout: timeout)) }
        thread.name = "MacStayOn helper"
        thread.qualityOfService = .userInitiated
        thread.start()
        // `collect` ends by itself within `timeout` plus the stop allowance. The
        // extra second only makes sure the main thread can never wait forever.
        let giveUp = uptime() + timeout + stopAllowance + 1
        while !box.isFinished, uptime() < giveUp {
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return box.output
    }

    // MARK: Start

    private struct Helper {
        let pid: pid_t
        /// Our end of the pipe carrying the helper's standard output.
        let output: Int32
    }

    private static func spawn(executable: String, arguments: [String]) -> Helper? {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return nil }
        let readEnd = ends[0]
        let writeEnd = ends[1]
        // Keep both ends out of anything else the app starts in the meantime.
        _ = fcntl(readEnd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writeEnd, F_SETFD, FD_CLOEXEC)

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else {
            close(readEnd)
            close(writeEnd)
            return nil
        }
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else {
            close(readEnd)
            close(writeEnd)
            return nil
        }
        defer { posix_spawnattr_destroy(&attributes) }

        // The helper gets exactly three descriptors: its output is our pipe, and
        // its input and errors are /dev/null. Output first, in case the pipe
        // happens to sit on descriptor 0 or 2.
        if writeEnd == STDOUT_FILENO {
            posix_spawn_file_actions_addinherit_np(&actions, STDOUT_FILENO)
        } else {
            posix_spawn_file_actions_adddup2(&actions, writeEnd, STDOUT_FILENO)
        }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        // Nothing else of ours is inherited, signals start at their defaults,
        // and the helper leads its own process group so a timeout can also stop
        // anything it started.
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setpgroup(&attributes, 0)
        let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP
            | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        posix_spawnattr_setflags(&attributes, Int16(flags))

        var argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) }
        argv.append(nil)
        var envp: [UnsafeMutablePointer<CChar>?] = ProcessInfo.processInfo.environment.map {
            strdup("\($0.key)=\($0.value)")
        }
        envp.append(nil)
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        // The helper has its own copy. Ours would keep the output from ever ending.
        close(writeEnd)
        guard result == 0 else {
            close(readEnd)
            return nil
        }
        return Helper(pid: pid, output: readEnd)
    }

    // MARK: Collect

    /// Reads the helper's output to the end and collects its exit status, all
    /// within `timeout`. Always closes the pipe; stops the helper if time runs out.
    private static func collect(_ helper: Helper, timeout: TimeInterval) -> Output? {
        let deadline = uptime() + max(0, timeout)
        var data = Data()
        var reachedEnd = false
        var buffer = [UInt8](repeating: 0, count: 65_536)

        while true {
            let left = deadline - uptime()
            guard left > 0 else { break }
            var descriptor = pollfd(fd: helper.output, events: Int16(POLLIN), revents: 0)
            // Wake at least twice a second to look at the clock again.
            let ready = poll(&descriptor, 1, Int32(min(left, 0.5) * 1000) + 1)
            if ready == 0 { continue }
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            let count = buffer.withUnsafeMutableBytes { read(helper.output, $0.baseAddress, $0.count) }
            if count > 0 {
                buffer.withUnsafeBufferPointer { data.append($0.baseAddress!, count: count) }
            } else if count == 0 {
                reachedEnd = true
                break
            } else if errno != EINTR && errno != EAGAIN {
                break
            }
        }
        close(helper.output)

        switch reachedEnd ? reap(helper.pid, until: deadline) : .running {
        case .exited(let status):
            return Output(status: status, stdout: data)
        case .running:
            // Out of time, or it closed its output and kept running.
            stop(helper.pid)
            return nil
        case .lost:
            return nil
        }
    }

    // MARK: Exit

    private enum Reaped {
        case exited(Int32)
        case running
        /// Something else collected the helper's status; nothing more to learn or signal.
        case lost
    }

    /// Checks for the helper's exit until `deadline`. Asks the kernel directly
    /// and never blocks, so there is no wake-up to lose.
    private static func reap(_ pid: pid_t, until deadline: TimeInterval) -> Reaped {
        var pause: useconds_t = 500
        while true {
            var raw: Int32 = 0
            let result = waitpid(pid, &raw, WNOHANG)
            if result == pid {
                let signal = raw & 0x7f
                return .exited(signal == 0 ? (raw >> 8) & 0xff : signal)
            }
            if result < 0 {
                if errno == EINTR { continue }
                return .lost
            }
            if uptime() >= deadline { return .running }
            usleep(pause)
            pause = min(pause * 2, 10_000)
        }
    }

    /// The longest `stop` can take: a second for SIGTERM, then two for SIGKILL.
    private static let stopAllowance: TimeInterval = 3

    /// SIGTERM, then SIGKILL for a helper that ignores it, then collect it so
    /// nothing is left behind. Only called while the helper is still ours.
    private static func stop(_ pid: pid_t) {
        signalGroup(pid, SIGTERM)
        guard case .running = reap(pid, until: uptime() + 1) else { return }
        signalGroup(pid, SIGKILL)
        _ = reap(pid, until: uptime() + 2)
    }

    private static func signalGroup(_ pid: pid_t, _ signal: Int32) {
        if kill(-pid, signal) != 0 {
            kill(pid, signal)
        }
    }

    /// Seconds since boot, not counting time asleep.
    private static func uptime() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    /// Carries the result from the helper thread to the main thread.
    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var stored: Output?

        var isFinished: Bool {
            lock.lock(); defer { lock.unlock() }
            return finished
        }

        var output: Output? {
            lock.lock(); defer { lock.unlock() }
            return stored
        }

        func finish(_ output: Output?) {
            lock.lock()
            stored = output
            finished = true
            lock.unlock()
        }
    }
}
