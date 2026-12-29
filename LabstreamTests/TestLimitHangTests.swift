// Tests that hang on purpose, so scripts/check-test-limits.py can prove the time limits work. Only
// that script defines this condition, so no ordinary run compiles or skips them.
#if LABSTREAM_HANGING_TESTS
import Testing
import XCTest

@Suite struct TestLimitSwiftTestingHang {
    /// It has no `.timeLimit`, because Xcode would then end it before the limits this proves.
    @Test func swiftTestingHangsOnPurpose() async {
        await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
    }
}

final class TestLimitXCTestHang: XCTestCase {
    func testXCTestHangsOnPurpose() {
        DispatchSemaphore(value: 0).wait()
    }
}
#endif
