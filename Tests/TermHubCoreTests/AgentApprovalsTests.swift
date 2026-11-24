import Foundation
import Testing
@testable import TermHubCore

@Suite struct AgentApprovalsTests {
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date(timeIntervalSince1970: 1_000_000)
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
    }

    let fingerprint = "SHA256:abc"
    let ssh = "/usr/bin/ssh"

    @Test func onceIsNotRemembered() {
        let approvals = AgentApprovals()
        approvals.approve(fingerprint: fingerprint, client: ssh, for: .once)
        #expect(!approvals.isApproved(fingerprint: fingerprint, client: ssh))
        #expect(approvals.count == 0)
    }

    @Test func timedApprovalsExpire() {
        let clock = Clock()
        let approvals = AgentApprovals(now: { clock.now })
        approvals.approve(fingerprint: fingerprint, client: ssh, for: .hour1)
        clock.advance(59 * 60)
        #expect(approvals.isApproved(fingerprint: fingerprint, client: ssh))
        clock.advance(61)
        #expect(!approvals.isApproved(fingerprint: fingerprint, client: ssh))

        approvals.approve(fingerprint: fingerprint, client: ssh, for: .minutes15)
        clock.advance(15 * 60)
        #expect(!approvals.isApproved(fingerprint: fingerprint, client: ssh))
        #expect(approvals.count == 0)
    }

    @Test func scopedToKeyAndClient() {
        let approvals = AgentApprovals()
        approvals.approve(fingerprint: fingerprint, client: ssh, for: .untilQuit)
        #expect(approvals.isApproved(fingerprint: fingerprint, client: ssh))
        #expect(!approvals.isApproved(fingerprint: fingerprint, client: "/opt/homebrew/bin/ssh"))
        #expect(!approvals.isApproved(fingerprint: "SHA256:otra", client: ssh))
    }

    @Test func sleepClearsOnlyUntilSleep() {
        let approvals = AgentApprovals()
        approvals.approve(fingerprint: fingerprint, client: ssh, for: .untilSleep)
        approvals.approve(fingerprint: "SHA256:otra", client: ssh, for: .untilQuit)
        approvals.clearOnSleep()
        #expect(!approvals.isApproved(fingerprint: fingerprint, client: ssh))
        #expect(approvals.isApproved(fingerprint: "SHA256:otra", client: ssh))
        #expect(approvals.count == 1)
        approvals.clearAll()
        #expect(approvals.count == 0)
    }
}
