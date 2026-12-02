import XCTest

final class ProcessRunnerTests: XCTestCase {
    func testReturnsStatusAndOutput() {
        let result = ProcessRunner.run(executable: "/bin/sh", arguments: ["-c", "printf hello; exit 3"], timeout: 5)
        XCTAssertEqual(result?.status, 3)
        XCTAssertEqual(result.map { String(decoding: $0.stdout, as: UTF8.self) }, "hello")
    }

    func testMissingExecutableReturnsNil() {
        XCTAssertNil(ProcessRunner.run(executable: "/nonexistent/tool", arguments: [], timeout: 1))
    }

    /// A hung helper must cost at most its timeout — this is what froze the menu bar.
    func testHungProcessIsAbandonedAtTheTimeoutOnTheMainThread() {
        XCTAssertTrue(Thread.isMainThread)
        let started = Date()
        let result = ProcessRunner.run(executable: "/bin/sleep", arguments: ["30"], timeout: 0.5)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertNil(result)
        XCTAssertLessThan(elapsed, 3)
    }

    func testHungProcessIsAbandonedAtTheTimeoutOffTheMainThread() {
        let finished = expectation(description: "background run finished")
        var result: ProcessRunner.Output? = ProcessRunner.Output(status: 0, stdout: Data())
        var elapsed: TimeInterval = 0
        DispatchQueue.global().async {
            let started = Date()
            result = ProcessRunner.run(executable: "/bin/sleep", arguments: ["30"], timeout: 0.5)
            elapsed = Date().timeIntervalSince(started)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 10)
        XCTAssertNil(result)
        XCTAssertLessThan(elapsed, 3)
    }

    func testProcessThatIgnoresSigtermIsStillAbandoned() {
        let started = Date()
        let result = ProcessRunner.run(
            executable: "/bin/sh",
            arguments: ["-c", "trap '' TERM; while :; do sleep 1; done"],
            timeout: 0.5
        )
        XCTAssertNil(result)
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
    }

    /// Output larger than the pipe buffer used to be able to deadlock (wait-then-read).
    func testLargeOutputDoesNotDeadlock() {
        let result = ProcessRunner.run(
            executable: "/bin/sh",
            arguments: ["-c", "head -c 400000 /dev/zero | tr '\\0' 'x'"],
            timeout: 10
        )
        XCTAssertEqual(result?.status, 0)
        XCTAssertEqual(result?.stdout.count, 400_000)
    }

    /// Each run used to leave one pipe open. pmset runs every few seconds, so after
    /// about two days the app had thousands open and Turn On failed (-1757).
    func testRunsDoNotLeakFileDescriptors() {
        func openDescriptors() -> Int {
            (0..<Int32(8192)).filter { fcntl($0, F_GETFD) != -1 }.count
        }
        _ = ProcessRunner.run(executable: "/usr/bin/true", arguments: [], timeout: 5)
        let before = openDescriptors()
        for _ in 0..<40 {
            _ = ProcessRunner.run(executable: "/bin/echo", arguments: ["hi"], timeout: 5)
        }
        let finished = expectation(description: "background runs finished")
        DispatchQueue.global().async {
            for _ in 0..<40 {
                _ = ProcessRunner.run(executable: "/bin/echo", arguments: ["hi"], timeout: 5)
            }
            finished.fulfill()
        }
        wait(for: [finished], timeout: 30)
        _ = ProcessRunner.run(executable: "/nonexistent/tool", arguments: [], timeout: 1)
        // A timed-out run closes its pipe too.
        for _ in 0..<3 {
            _ = ProcessRunner.run(executable: "/bin/sleep", arguments: ["30"], timeout: 0.2)
        }
        let settle = Date().addingTimeInterval(3)
        while openDescriptors() > before + 2, Date() < settle {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertLessThanOrEqual(openDescriptors(), before + 2, "80+ runs should leave no pipes open")
    }

    // MARK: Nothing left behind (the app runs helpers every few seconds, for days)

    private func threadCount() -> Int {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return -1 }
        vm_deallocate(
            mach_task_self_,
            vm_address_t(UInt(bitPattern: list)),
            vm_size_t(count) * vm_size_t(MemoryLayout<thread_t>.size)
        )
        return Int(count)
    }

    private func openDescriptorCount() -> Int {
        (0..<Int32(8192)).filter { fcntl($0, F_GETFD) != -1 }.count
    }

    /// Lets short-lived helper threads finish before counting.
    private func settle(_ condition: () -> Bool) {
        let end = Date().addingTimeInterval(3)
        while !condition(), Date() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    /// Waits on Foundation's `Process` used to get stuck for good now and then,
    /// one parked thread each, until no helper could run at all. Every run
    /// must come back, and none may leave a thread or a descriptor behind.
    func testManyRunsFromSeveralThreadsAllReturnAndLeaveNothingBehind() {
        _ = ProcessRunner.run(executable: "/usr/bin/true", arguments: [], timeout: 5)
        let threadsBefore = threadCount()
        let descriptorsBefore = openDescriptorCount()
        let lock = NSLock()
        var failures = 0
        let finished = expectation(description: "all runs finished")
        finished.expectedFulfillmentCount = 4
        for worker in 0..<4 {
            Thread.detachNewThread {
                for _ in 0..<150 {
                    let result = worker % 2 == 0
                        ? ProcessRunner.run(executable: "/usr/bin/true", arguments: [], timeout: 5)
                        : ProcessRunner.run(executable: "/bin/echo", arguments: ["hi"], timeout: 5)
                    if result?.status != 0 {
                        lock.lock(); failures += 1; lock.unlock()
                    }
                }
                finished.fulfill()
            }
        }
        // The main thread runs helpers too, as the app does.
        for _ in 0..<40 {
            if ProcessRunner.run(executable: "/usr/bin/true", arguments: [], timeout: 5)?.status != 0 {
                lock.lock(); failures += 1; lock.unlock()
            }
        }
        wait(for: [finished], timeout: 120)
        XCTAssertEqual(failures, 0, "every one of the 640 runs should return status 0")
        settle { self.threadCount() <= threadsBefore + 2 }
        XCTAssertLessThanOrEqual(threadCount(), threadsBefore + 2, "no thread may stay parked after a run")
        XCTAssertLessThanOrEqual(openDescriptorCount(), descriptorsBefore + 2)
    }

    func testTimeoutsLeaveNoThreadsDescriptorsOrChildren() {
        let threadsBefore = threadCount()
        let descriptorsBefore = openDescriptorCount()
        for _ in 0..<3 {
            XCTAssertNil(ProcessRunner.run(executable: "/bin/sleep", arguments: ["30"], timeout: 0.2))
        }
        let background = expectation(description: "background timeouts")
        DispatchQueue.global().async {
            for _ in 0..<3 {
                _ = ProcessRunner.run(executable: "/bin/sleep", arguments: ["30"], timeout: 0.2)
            }
            background.fulfill()
        }
        wait(for: [background], timeout: 20)
        settle { self.threadCount() <= threadsBefore + 2 }
        XCTAssertLessThanOrEqual(threadCount(), threadsBefore + 2)
        XCTAssertLessThanOrEqual(openDescriptorCount(), descriptorsBefore + 2)
        // Timed-out helpers are stopped and collected, not left running.
        let children = ProcessRunner.run(
            executable: "/usr/bin/pgrep", arguments: ["-P", String(getpid()), "-x", "sleep"], timeout: 5
        )
        XCTAssertEqual(children.map { String(decoding: $0.stdout, as: UTF8.self) }, "")
    }

    /// A helper that closes its output but keeps running still ends at the timeout.
    func testHelperThatClosesItsOutputButKeepsRunningIsStopped() {
        let started = Date()
        let result = ProcessRunner.run(executable: "/bin/sh", arguments: ["-c", "exec >&-; sleep 30"], timeout: 0.5)
        XCTAssertNil(result)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func testHelperEndedByASignalReportsTheSignal() {
        let result = ProcessRunner.run(executable: "/bin/sh", arguments: ["-c", "kill -9 $$"], timeout: 5)
        XCTAssertEqual(result?.status, 9)
    }

    /// Only its output, input and errors: none of the app's own descriptors.
    func testHelperInheritsNoOtherDescriptors() {
        let extra = open("/dev/null", O_RDONLY)   // not close-on-exec
        defer { close(extra) }
        let result = ProcessRunner.run(
            executable: "/bin/sh",
            arguments: ["-c", "( : <&\(extra) ) 2>/dev/null && printf leaked || printf clean"],
            timeout: 5
        )
        XCTAssertEqual(result.map { String(decoding: $0.stdout, as: UTF8.self) }, "clean")
    }

    func testHelperGetsTheEnvironment() {
        let result = ProcessRunner.run(executable: "/bin/sh", arguments: ["-c", "printf %s \"$HOME\""], timeout: 5)
        XCTAssertEqual(result.map { String(decoding: $0.stdout, as: UTF8.self) }, NSHomeDirectory())
    }

    func testMainThreadKeepsServicingItsQueueWhileWaiting() {
        var mainQueueRan = false
        DispatchQueue.main.async { mainQueueRan = true }
        _ = ProcessRunner.run(executable: "/bin/sleep", arguments: ["0.3"], timeout: 5)
        XCTAssertTrue(mainQueueRan, "the main thread was blocked instead of spinning its run loop")
    }
}
