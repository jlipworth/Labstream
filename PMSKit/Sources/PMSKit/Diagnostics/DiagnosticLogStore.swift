import Foundation
#if canImport(Synchronization)
import Synchronization
#endif

/// Bounded in-memory ring buffer for opt-in diagnostics.
public final class DiagnosticLogStore: @unchecked Sendable {
    public let capacity: Int

    private let lock = NSLock()
    private var buffer: [DiagnosticEvent] = []
    private var head = 0
    private var enabled: Bool
    private var clearGeneration: UInt64 = 0
    #if canImport(Synchronization)
    private let enabledAtomic: Atomic<Bool>
    private let clearGenerationAtomic = Atomic<UInt64>(0)
    #endif
    private let clock: @Sendable () -> Date

    public init(capacity: Int = 300,
                enabled: Bool = false,
                clock: @escaping @Sendable () -> Date = Date.init) {
        self.capacity = max(1, capacity)
        self.enabled = enabled
        #if canImport(Synchronization)
        self.enabledAtomic = Atomic<Bool>(enabled)
        #endif
        self.clock = clock
    }

    public var isEnabled: Bool {
        #if canImport(Synchronization)
        enabledAtomic.load(ordering: .acquiring)
        #else
        lock.lock()
        defer { lock.unlock() }
        return enabled
        #endif
    }

    public func setEnabled(_ enabled: Bool) {
        lock.lock()
        self.enabled = enabled
        #if canImport(Synchronization)
        enabledAtomic.store(enabled, ordering: .releasing)
        #endif
        lock.unlock()
    }

    /// Record an event if diagnostics are enabled.
    ///
    /// Field evaluation, sanitization, and redaction run outside `lock` so concurrent callers do
    /// not contend on redaction work. Concurrent records are appended in lock-acquisition order;
    /// if `clear()` runs while a record is in flight, the pre-clear record is discarded and returns
    /// `nil` rather than surviving or displacing post-clear events.
    @discardableResult
    public func record(category: DiagnosticCategory,
                       name: String,
                       fields: @autoclosure () -> [String: DiagnosticFieldValue] = [:]) -> DiagnosticEvent? {
        guard isEnabled else { return nil }
        let capturedClearGeneration = currentClearGeneration()
        let event = DiagnosticEvent(timestamp: clock(), category: category, name: name, fields: fields())
        lock.lock()
        guard enabled, capturedClearGeneration == clearGeneration else {
            lock.unlock()
            return nil
        }
        if buffer.count < capacity {
            buffer.append(event)
        } else {
            buffer[head] = event
            head += 1
            if head == capacity { head = 0 }
        }
        lock.unlock()
        return event
    }

    public var count: Int { lock.withLock { buffer.count } }

    public func snapshot(limit: Int? = nil) -> [DiagnosticEvent] {
        lock.lock()
        let current: [DiagnosticEvent]
        if head == 0 {
            current = buffer
        } else {
            var ordered: [DiagnosticEvent] = []
            ordered.reserveCapacity(buffer.count)
            ordered.append(contentsOf: buffer[head...])
            ordered.append(contentsOf: buffer[..<head])
            current = ordered
        }
        lock.unlock()
        guard let limit, limit >= 0, current.count > limit else { return current }
        return Array(current.suffix(limit))
    }

    public func clear() {
        lock.lock()
        clearGeneration &+= 1
        #if canImport(Synchronization)
        clearGenerationAtomic.store(clearGeneration, ordering: .releasing)
        #endif
        buffer.removeAll(keepingCapacity: true)
        head = 0
        lock.unlock()
    }

    private func currentClearGeneration() -> UInt64 {
        #if canImport(Synchronization)
        clearGenerationAtomic.load(ordering: .acquiring)
        #else
        lock.lock()
        defer { lock.unlock() }
        return clearGeneration
        #endif
    }
}
