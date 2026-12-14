import AppLock
import Foundation
import Testing

/// features.md X37 (T-M4-25): when the app's pages lock.
@Suite struct AppLockTests {
    let t0 = Date(timeIntervalSince1970: 1_765_500_000)

    @Test func locksAtLaunchOnlyWhenOn() {
        #expect(AppLockState(enabled: true).isLocked)
        #expect(!AppLockState(enabled: false).isLocked)
    }

    @Test func locksAgainOnlyAfterTheGrace() {
        var state = AppLockState(enabled: true)
        state.unlock()
        state.left(at: t0)
        state.returned(at: t0.addingTimeInterval(59), enabled: true, grace: .oneMinute)
        #expect(!state.isLocked)
        state.left(at: t0)
        state.returned(at: t0.addingTimeInterval(60), enabled: true, grace: .oneMinute)
        #expect(state.isLocked)
    }

    @Test func immediatelyLocksOnAnyReturn() {
        var state = AppLockState(enabled: true)
        state.unlock()
        state.left(at: t0)
        state.returned(at: t0, enabled: true, grace: .immediately)
        #expect(state.isLocked)
    }

    @Test func theFirstDepartureCountsAndAClockSetBackLocks() {
        var state = AppLockState(enabled: true)
        state.unlock()
        state.left(at: t0)
        state.left(at: t0.addingTimeInterval(290))
        state.returned(at: t0.addingTimeInterval(300), enabled: true, grace: .fiveMinutes)
        #expect(state.isLocked)
        state.unlock()
        state.left(at: t0)
        state.returned(at: t0.addingTimeInterval(-3600), enabled: true, grace: .fifteenMinutes)
        #expect(state.isLocked)
    }

    @Test func offNeverLocksAndUnlocksAtOnce() {
        var state = AppLockState(enabled: true)
        state.turnedOff()
        #expect(!state.isLocked)
        state.left(at: t0)
        state.returned(at: t0.addingTimeInterval(10_000), enabled: false, grace: .immediately)
        #expect(!state.isLocked)
    }

    @Test func returningWithoutLeavingChangesNothing() {
        var state = AppLockState(enabled: true)
        state.unlock()
        state.returned(at: t0, enabled: true, grace: .immediately)
        #expect(!state.isLocked)
    }
}
