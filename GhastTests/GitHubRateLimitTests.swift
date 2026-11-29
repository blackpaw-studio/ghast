import Testing
import Foundation
@testable import Ghast

@MainActor @Suite struct GitHubRateLimitTests {
    let clock = FakeClock()
    let sleeps = InstantSleeper()

    private func makeService(_ replies: [FakeTransport.Reply]) -> (GitHubAPIService, FakeTransport) {
        let transport = FakeTransport(replies)
        let service = GitHubAPIService(transport: transport, clock: clock, sleeper: sleeps.sleeper)
        service.setAccessToken("tok")
        return (service, transport)
    }

    private func at(_ seconds: TimeInterval) -> Date { clock.now().addingTimeInterval(seconds) }

    @Test("a 429 with Retry-After inside the cap waits, then retries once and succeeds")
    func retriesOnceAfterShortWait() async throws {
        let (service, transport) = makeService([
            .json("{}", status: 429, headers: ["Retry-After": "30"]),
            .json(GitHubAPIServiceRequestTests.userJSON),
        ])

        let user = try await service.fetchCurrentUser(token: nil)

        #expect(user.user.login == "octocat")
        #expect(sleeps.requested == [.seconds(30)])
        #expect(await transport.requests.count == 2)
    }

    @Test("a second rate limit after the retry is thrown, not retried again")
    func retriesOnlyOnce() async {
        let (service, transport) = makeService([
            .json("{}", status: 429, headers: ["Retry-After": "5"]),
            .json("{}", status: 429, headers: ["Retry-After": "5"]),
            .json(GitHubAPIServiceRequestTests.userJSON),
        ])

        await #expect(throws: GitHubAPIError.self) { try await service.fetchCurrentUser(token: nil) }
        #expect(await transport.requests.count == 2)
    }

    @Test("an exhausted quota that resets beyond the cap throws with the reset date and does not sleep")
    func longWaitThrowsImmediately() async {
        let reset = at(3_600)
        let (service, transport) = makeService([
            .json("{}", status: 403, headers: [
                "X-RateLimit-Remaining": "0",
                "X-RateLimit-Reset": String(Int(reset.timeIntervalSince1970)),
            ]),
        ])

        await #expect {
            try await service.fetchRepositories()
        } throws: { error in
            guard case let .rateLimited(403, _, resetAt) = error as? GitHubAPIError else { return false }
            return resetAt == reset
        }
        #expect(sleeps.requested.isEmpty)
        #expect(await transport.requests.count == 1)
    }

    @Test("Retry-After is resolved to a resume date against the injected clock")
    func retryAfterBecomesResumeDate() async {
        let (service, _) = makeService([.json("{}", status: 429, headers: ["Retry-After": "300"])])

        await #expect {
            try await service.fetchRepositories()
        } throws: { error in
            guard case let .rateLimited(429, 300, resetAt) = error as? GitHubAPIError else { return false }
            return resetAt == self.at(300)
        }
    }

    @Test("a plain 403 stays a permission error and is not retried")
    func plainForbiddenIsNotRateLimited() async {
        let (service, transport) = makeService([.json("{}", status: 403)])

        await #expect {
            try await service.fetchRepositories()
        } throws: { error in
            guard case .httpStatus(403) = error as? GitHubAPIError else { return false }
            return true
        }
        #expect(sleeps.requested.isEmpty)
        #expect(await transport.requests.count == 1)
    }

    @Test("a POST is never retried, even for a short wait")
    func postIsNotRetried() async {
        let (service, transport) = makeService([
            .json("{}", status: 429, headers: ["Retry-After": "1"]),
            .json(GitHubAPIServiceRequestTests.tokenJSON),
        ])

        await #expect(throws: GitHubAPIError.self) {
            try await service.createRegistrationToken(for: .repository(fullName: "octo/ghast"))
        }
        #expect(sleeps.requested.isEmpty)
        #expect(await transport.requests.count == 1)
    }

    @Test("a conditional GET is retried too")
    func conditionalGetRetries() async throws {
        let (service, transport) = makeService([
            .json("{}", status: 429, headers: ["Retry-After": "10"]),
            .json("", status: 304),
        ])

        let result = try await service.fetchWorkflowRuns(repo: "octo/ghast", status: "queued", etag: "e1")

        guard case .notModified = result else { Issue.record("expected notModified"); return }
        #expect(sleeps.requested == [.seconds(10)])
        #expect(await transport.requests.count == 2)
    }

    @Test("the error text names when GitHub will accept requests again")
    func errorTextCarriesResumeTime() {
        let resume = at(600)
        let error = GitHubAPIError.rateLimited(status: 429, retryAfter: 600, resetAt: resume)

        #expect(error.errorDescription?.contains(GitHubAPIError.resumeTimeText(resume)) == true)
    }

    @Test("without a known reset the error text still reads as a rate limit")
    func errorTextWithoutResumeTime() {
        let error = GitHubAPIError.rateLimited(status: 429, retryAfter: nil, resetAt: nil)

        #expect(error.errorDescription?.contains("rate limit") == true)
    }
}
