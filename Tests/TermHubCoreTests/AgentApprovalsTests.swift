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

    @Test func remembersOnlyBoundDirectConnections() {
        func can(bound: Bool = true, forwarded: Bool = false, at: String? = "/usr/bin/ssh", now: String? = "/usr/bin/ssh") -> Bool {
            AgentApprovals.canRemember(bound: bound, forwarded: forwarded, executableAtConnect: at, executableNow: now)
        }
        #expect(can())
        // ssh -A cuyo cliente remoto no manda session-bind: llega por el ssh local sin bind.
        #expect(!can(bound: false))
        #expect(!can(forwarded: true))
        #expect(!can(at: nil))
        // exec de otro binario después de conectar.
        #expect(!can(now: "/tmp/otro"))
        #expect(!can(at: "/bin/zsh", now: "/bin/zsh"))
        #expect(!can(at: "/usr/bin/python3", now: "/usr/bin/python3"))
        #expect(!can(at: "/usr/bin/perl5.34", now: "/usr/bin/perl5.34"))
        #expect(can(at: "/opt/homebrew/bin/ssh", now: "/opt/homebrew/bin/ssh"))
    }
}
