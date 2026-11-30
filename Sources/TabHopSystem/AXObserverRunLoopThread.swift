import Foundation
import os

/// Dedicated background thread hosting a sleeping CFRunLoop for AXObserver sources.
/// Idle CPU usage is effectively zero because CFRunLoopRun blocks in the kernel until an event arrives.
public final class AXObserverRunLoopThread: @unchecked Sendable {
    private struct RunLoopState: @unchecked Sendable {
        var runLoop: CFRunLoop?
    }

    private struct RunLoopBox: @unchecked Sendable {
        let runLoop: CFRunLoop
    }

    private var thread: Thread?
    private let runLoopLock = OSAllocatedUnfairLock(initialState: RunLoopState())
    private let readySemaphore = DispatchSemaphore(value: 0)

    public init() {}

    public func start() {
        guard runLoopLock.withLock({ $0.runLoop == nil }) else { return }

        let thread = Thread { [weak self] in
            guard let self else { return }
            let rl = CFRunLoopGetCurrent()!

            // Attach a dummy source so the RunLoop stays alive without polling.
            var context = CFRunLoopSourceContext()
            if let keepAliveSource = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context) {
                CFRunLoopAddSource(rl, keepAliveSource, .defaultMode)
            }

            let box = RunLoopBox(runLoop: rl)
            self.runLoopLock.withLock { $0.runLoop = box.runLoop }
            self.readySemaphore.signal()
            CFRunLoopRun()
        }
        thread.name = "com.tabhop.ax-observer-runloop"
        thread.qualityOfService = .userInteractive
        self.thread = thread
        thread.start()
        readySemaphore.wait()
    }

    public func stop() {
        let box = runLoopLock.withLock { state -> RunLoopBox? in
            guard let rl = state.runLoop else { return nil }
            state.runLoop = nil
            return RunLoopBox(runLoop: rl)
        }
        if let box {
            CFRunLoopPerformBlock(box.runLoop, CFRunLoopMode.defaultMode.rawValue) {
                CFRunLoopStop(box.runLoop)
            }
            CFRunLoopWakeUp(box.runLoop)
        }
        thread = nil
    }

    public func perform(_ block: @escaping @Sendable () -> Void) {
        let box = runLoopLock.withLock { state -> RunLoopBox? in
            state.runLoop.map(RunLoopBox.init(runLoop:))
        }
        guard let box else { return }
        CFRunLoopPerformBlock(box.runLoop, CFRunLoopMode.defaultMode.rawValue) {
            block()
        }
        CFRunLoopWakeUp(box.runLoop)
    }

    public func performSync(_ block: @escaping @Sendable () -> Void) {
        let box = runLoopLock.withLock { state -> RunLoopBox? in
            state.runLoop.map(RunLoopBox.init(runLoop:))
        }
        guard let box else { return }
        if CFRunLoopGetCurrent() === box.runLoop {
            block()
            return
        }
        let semaphore = DispatchSemaphore(value: 0)
        CFRunLoopPerformBlock(box.runLoop, CFRunLoopMode.defaultMode.rawValue) {
            block()
            semaphore.signal()
        }
        CFRunLoopWakeUp(box.runLoop)
        semaphore.wait()
    }
}
