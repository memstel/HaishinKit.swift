import Foundation
import Testing

@testable import HaishinKit

@Suite struct CaptureRuntimeErrorRestartPolicyTests {
    @Test func firstRestartRunsAtOnce() {
        let policy = CaptureRuntimeErrorRestartPolicy()

        #expect(policy.nextRestartDelay(now: 100) == 0)
    }

    @Test func anErrorThatEveryStartRepeatsStopsRestarting() {
        var policy = CaptureRuntimeErrorRestartPolicy()

        let delays = (0..<6).map { second -> TimeInterval? in
            let now = 100 + Double(second)
            let delay = policy.nextRestartDelay(now: now)
            if let delay {
                policy.recordRestart(now: now + delay)
            }
            return delay
        }

        #expect(delays == [0, 1, 2, nil, nil, nil])
    }

    @Test func aQuietPeriodStartsANewSeries() {
        var policy = CaptureRuntimeErrorRestartPolicy()
        // Restarts at 100, 102 and 104.
        for now in [100.0, 102, 104] {
            policy.recordRestart(now: now)
        }
        #expect(policy.nextRestartDelay(now: 104 + CaptureRuntimeErrorRestartPolicy.quietPeriod) == nil)

        #expect(policy.nextRestartDelay(now: 105 + CaptureRuntimeErrorRestartPolicy.quietPeriod) == 0)
    }

    @Test func rareErrorsAlwaysRestartAtOnce() {
        var policy = CaptureRuntimeErrorRestartPolicy()

        for now in [100.0, 200, 300] {
            #expect(policy.nextRestartDelay(now: now) == 0)
            policy.recordRestart(now: now)
        }
    }

    @Test func aRestartThatDidNotRunIsNotCounted() {
        var policy = CaptureRuntimeErrorRestartPolicy()
        policy.recordRestart(now: 100)

        // Asked again and again, e.g. after restarts skipped because capture ran again.
        for now in [101.0, 102, 103, 104] {
            #expect(policy.nextRestartDelay(now: now) == 1)
        }
        #expect(policy.restartsInARow == 1)
    }
}
