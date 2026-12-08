import Testing
import Foundation
@testable import Ghast

@MainActor @Suite struct GitHubAPIServiceRequestTests {
    static let userJSON = #"{"id":1,"login":"octocat","avatar_url":"https://a/1","name":null,"email":null}"#
    static let repoJSON = """
    {"id":7,"name":"ghast","full_name":"octo/ghast","description":null,"private":false,"owner":\(userJSON),"html_url":"https://github.com/octo/ghast"}
    """
    static let runnerJSON = #"{"id":42,"name":"r1","os":"macOS","status":"online","busy":false,"labels":[{"id":1,"name":"self-hosted","type":"read-only"}]}"#
    static let tokenJSON = #"{"token":"AAA","expires_at":"2026-01-01T00:00:00Z"}"#

    func makeService(_ replies: [FakeTransport.Reply], token: String? = "tok") -> (GitHubAPIService, FakeTransport) {
        let transport = FakeTransport(replies)
        let service = GitHubAPIService(transport: transport, sleeper: InstantSleeper().sleeper)
        if let token { service.setAccessToken(token) }
        return (service, transport)
    }

    func query(_ request: URLRequest) -> [String: String] {
        let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    func expectStandardHeaders(_ request: URLRequest, token: String = "tok") {
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(token)")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.value(forHTTPHeaderField: "X-GitHub-Api-Version") == "2022-11-28")
    }

    // MARK: Endpoints

    @Test func fetchCurrentUserUsesStoredToken() async throws {
        let (service, transport) = makeService([.json(Self.userJSON)])

        let authenticated = try await service.fetchCurrentUser(token: nil)

        let request = try #require(await transport.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.absoluteString == "https://api.github.com/user")
        expectStandardHeaders(request)
        #expect(authenticated.user.login == "octocat")
    }

    @Test func fetchCurrentUserParsesGrantedScopesHeader() async throws {
        let (service, _) = makeService([.json(Self.userJSON, headers: ["X-OAuth-Scopes": "repo, user:email, admin:org"])])

        let authenticated = try await service.fetchCurrentUser(token: nil)

        #expect(authenticated.grantedScopes == ["repo", "user:email", "admin:org"])
    }

    @Test func fetchCurrentUserWithoutScopesHeaderReportsUnknownScopes() async throws {
        let (service, _) = makeService([.json(Self.userJSON)])

        let authenticated = try await service.fetchCurrentUser(token: nil)

        #expect(authenticated.grantedScopes == nil)
    }

    @Test func fetchCurrentUserWithExplicitTokenSendsThatToken() async throws {
        let (service, transport) = makeService([.json(Self.userJSON)], token: nil)

        _ = try await service.fetchCurrentUser(token: "x")

        expectStandardHeaders(try #require(await transport.requests.first), token: "x")
    }

    @Test func fetchRepositoriesSendsListQuery() async throws {
        let (service, transport) = makeService([.json("[\(Self.repoJSON)]")])

        let repos = try await service.fetchRepositories()

        let request = try #require(await transport.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.path == "/user/repos")
        #expect(query(request) == ["type": "all", "sort": "updated", "direction": "desc", "page": "1", "per_page": "100"])
        expectStandardHeaders(request)
        #expect(repos.map(\.fullName) == ["octo/ghast"])
    }

    @Test func fetchRepositoriesPaginatesUntilShortPage() async throws {
        let fullPage = "[" + Array(repeating: Self.repoJSON, count: 100).joined(separator: ",") + "]"
        let (service, transport) = makeService([.json(fullPage), .json("[\(Self.repoJSON)]")])

        let repos = try await service.fetchRepositories()

        let requests = await transport.requests
        #expect(requests.count == 2)
        #expect(query(requests[1])["page"] == "2")
        #expect(repos.count == 101)
    }

    nonisolated static let scopes: [RunnerScope] = [.repository(fullName: "octo/ghast"), .organization(login: "acme")]

    func base(_ scope: RunnerScope) -> String {
        switch scope {
        case .repository: "https://api.github.com/repos/octo/ghast"
        case .organization: "https://api.github.com/orgs/acme"
        }
    }

    @Test(arguments: scopes)
    func fetchRunnersUnwrapsRunnersList(scope: RunnerScope) async throws {
        let (service, transport) = makeService([.json(#"{"total_count":1,"runners":[\#(Self.runnerJSON)]}"#)])

        let runners = try await service.fetchRunners(in: scope)

        let request = try #require(await transport.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.url.map { "\($0.scheme!)://\($0.host!)\($0.path)" } == "\(base(scope))/actions/runners")
        #expect(query(request) == ["per_page": "100", "page": "1"])
        expectStandardHeaders(request)
        #expect(runners.map(\.id) == [42])
        #expect(await transport.requests.count == 1)
    }

    @Test(arguments: scopes)
    func fetchRunnersPaginatesUntilShortPage(scope: RunnerScope) async throws {
        let fullPage = Array(repeating: Self.runnerJSON, count: 100).joined(separator: ",")
        let (service, transport) = makeService([
            .json(#"{"total_count":101,"runners":[\#(fullPage)]}"#),
            .json(#"{"total_count":101,"runners":[\#(Self.runnerJSON)]}"#),
        ])

        let runners = try await service.fetchRunners(in: scope)

        let requests = await transport.requests
        #expect(requests.count == 2)
        #expect(requests.map { query($0)["page"] } == ["1", "2"])
        #expect(requests.allSatisfy { $0.url?.path.hasSuffix("/actions/runners") == true })
        #expect(runners.count == 101)
    }

    @Test(arguments: scopes)
    func createRegistrationTokenPosts(scope: RunnerScope) async throws {
        let (service, transport) = makeService([.json(Self.tokenJSON, status: 201)])

        let token = try await service.createRegistrationToken(for: scope)

        let request = try #require(await transport.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "\(base(scope))/actions/runners/registration-token")
        expectStandardHeaders(request)
        #expect(token.token == "AAA")
    }

    @Test(arguments: scopes)
    func createRemoveTokenPosts(scope: RunnerScope) async throws {
        let (service, transport) = makeService([.json(Self.tokenJSON, status: 201)])

        let token = try await service.createRemoveToken(for: scope)

        let request = try #require(await transport.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "\(base(scope))/actions/runners/remove-token")
        expectStandardHeaders(request)
        #expect(token.token == "AAA")
    }

    @Test(arguments: scopes)
    func deleteRunnerSendsDeleteAndAcceptsEmptyBody(scope: RunnerScope) async throws {
        let (service, transport) = makeService([.json("", status: 204)])

        try await service.deleteRunner(runnerId: 42, from: scope)

        let request = try #require(await transport.requests.first)
        #expect(request.httpMethod == "DELETE")
        #expect(request.url?.absoluteString == "\(base(scope))/actions/runners/42")
        expectStandardHeaders(request)
    }

    @Test(arguments: scopes)
    func fetchRunnerApplicationsDecodesList(scope: RunnerScope) async throws {
        let body = #"[{"os":"osx","architecture":"arm64","download_url":"https://d/x.tar.gz","filename":"x.tar.gz"}]"#
        let (service, transport) = makeService([.json(body)])

        let apps = try await service.fetchRunnerApplications(for: scope)

        let request = try #require(await transport.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.absoluteString == "\(base(scope))/actions/runners/downloads")
        expectStandardHeaders(request)
        #expect(apps.map(\.architecture) == ["arm64"])
    }

    // MARK: Runner groups

    @Test func fetchRunnerGroupsListsTheOrganizationsGroups() async throws {
        let body = #"{"total_count":2,"runner_groups":[{"id":1,"name":"Default","default":true},{"id":4,"name":"macOS builders","default":false}]}"#
        let (service, transport) = makeService([.json(body)])

        let groups = try await service.fetchRunnerGroups(org: "acme")

        let request = try #require(await transport.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.path == "/orgs/acme/actions/runner-groups")
        #expect(query(request) == ["page": "1", "per_page": "100"])
        expectStandardHeaders(request)
        #expect(groups == [
            GitHubRunnerGroup(id: 1, name: "Default", isDefault: true),
            GitHubRunnerGroup(id: 4, name: "macOS builders", isDefault: false),
        ])
    }

    // MARK: Organizations

    static func membershipJSON(login: String, id: Int, role: String) -> String {
        #"{"state":"active","role":"\#(role)","organization":{"login":"\#(login)","id":\#(id),"avatar_url":"https://a/\#(id)"}}"#
    }

    @Test func fetchAdminOrganizationsKeepsOnlyAdminMemberships() async throws {
        let body = "[" + [
            Self.membershipJSON(login: "acme", id: 1, role: "admin"),
            Self.membershipJSON(login: "other", id: 2, role: "member"),
            Self.membershipJSON(login: "zeta", id: 3, role: "admin"),
        ].joined(separator: ",") + "]"
        let (service, transport) = makeService([.json(body)])

        let orgs = try await service.fetchAdminOrganizations()

        let request = try #require(await transport.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.path == "/user/memberships/orgs")
        #expect(query(request) == ["state": "active", "per_page": "100", "page": "1"])
        expectStandardHeaders(request)
        #expect(orgs == [
            GitHubOrganization(login: "acme", id: 1, avatarURL: "https://a/1"),
            GitHubOrganization(login: "zeta", id: 3, avatarURL: "https://a/3"),
        ])
    }

    @Test func fetchAdminOrganizationsPaginatesUntilShortPage() async throws {
        let membership = Self.membershipJSON(login: "acme", id: 1, role: "admin")
        let fullPage = "[" + Array(repeating: membership, count: 100).joined(separator: ",") + "]"
        let (service, transport) = makeService([.json(fullPage), .json("[\(membership)]")])

        let orgs = try await service.fetchAdminOrganizations()

        let requests = await transport.requests
        #expect(requests.count == 2)
        #expect(query(requests[1])["page"] == "2")
        #expect(orgs.count == 101)
    }

    @Test func requestWithoutTokenOmitsAuthorizationButKeepsOtherHeaders() async throws {
        let (service, transport) = makeService([.json(Self.userJSON)], token: nil)

        _ = try await service.fetchCurrentUser(token: nil)

        let request = try #require(await transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.value(forHTTPHeaderField: "X-GitHub-Api-Version") == "2022-11-28")
    }

    // MARK: Errors

    @Test(arguments: [401, 404, 503, 403, 422])
    func non2xxStatusMapsToTypedErrorCarryingCode(status: Int) async {
        let (service, _) = makeService([.json("{}", status: status)])

        await #expect {
            try await service.fetchCurrentUser(token: nil)
        } throws: { error in
            guard let error = error as? GitHubAPIError, error.statusCode == status else { return false }
            switch (status, error) {
            case (401, .unauthorized), (404, .notFound), (503, .serverError(503)): return true
            case (403, .httpStatus(403)), (422, .httpStatus(422)): return true
            default: return false
            }
        }
    }

    @Test func tooManyRequestsCarriesRetryAfter() async {
        let (service, _) = makeService([.json("{}", status: 429, headers: ["Retry-After": "30"]), .json("{}", status: 429, headers: ["Retry-After": "30"])])

        await #expect {
            try await service.fetchRepositories()
        } throws: { error in
            guard case let .rateLimited(status, retryAfter, resetAt) = error as? GitHubAPIError else { return false }
            return status == 429 && retryAfter == 30 && resetAt != nil
        }
    }

    @Test func exhaustedRateLimitCarriesResetTime() async {
        let (service, _) = makeService([.json("{}", status: 403, headers: [
            "X-RateLimit-Remaining": "0",
            "X-RateLimit-Reset": "1800000900",
        ])])

        await #expect {
            try await service.fetchRepositories()
        } throws: { error in
            guard case let .rateLimited(status, retryAfter, resetAt) = error as? GitHubAPIError else { return false }
            return status == 403 && retryAfter == nil && resetAt == Date(timeIntervalSince1970: 1_800_000_900)
        }
    }

    @Test func secondaryRateLimitForbiddenCarriesRetryAfter() async {
        let (service, _) = makeService([.json("{}", status: 403, headers: ["Retry-After": "60", "X-RateLimit-Remaining": "4000"]), .json("{}", status: 403, headers: ["Retry-After": "60", "X-RateLimit-Remaining": "4000"])])

        await #expect {
            try await service.fetchRepositories()
        } throws: { error in
            guard case let .rateLimited(403, retryAfter, _) = error as? GitHubAPIError else { return false }
            return retryAfter == 60
        }
    }

    @Test func forbiddenWithRemainingQuotaIsNotARateLimit() async {
        let (service, _) = makeService([.json("{}", status: 403, headers: ["X-RateLimit-Remaining": "4999", "X-RateLimit-Reset": "1800000900"])])

        await #expect {
            try await service.fetchRepositories()
        } throws: { error in
            guard case .httpStatus(403) = error as? GitHubAPIError else { return false }
            return true
        }
    }

    @Test func undecodableSuccessBodyIsDecodingError() async {
        let (service, _) = makeService([.json("not json")])

        await #expect {
            try await service.fetchCurrentUser(token: nil)
        } throws: { error in
            guard case .decodingError = error as? GitHubAPIError else { return false }
            return true
        }
    }

    @Test func transportFailureIsNetworkError() async {
        let (service, _) = makeService([.failure(URLError(.notConnectedToInternet))])

        await #expect {
            try await service.fetchRepositories()
        } throws: { error in
            guard case .networkError = error as? GitHubAPIError else { return false }
            return true
        }
    }

    @Test func cancelledTransportPropagatesCancellation() async {
        let (service, _) = makeService([.failure(URLError(.cancelled))])

        await #expect {
            try await service.fetchRepositories()
        } throws: { error in
            error.isCancellation
        }
    }

    // MARK: Cancellation mapping (views must not surface these)

    @Test func cancellationErrorsAreRecognised() {
        #expect(CancellationError().isCancellation)
        #expect(URLError(.cancelled).isCancellation)
        #expect(!URLError(.timedOut).isCancellation)
        #expect(!GitHubAPIError.unauthorized.isCancellation)
    }
}

// MARK: - Actions variables (queue take-over channel)

extension GitHubAPIServiceRequestTests {
    private func body(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("a variable read sends If-None-Match and returns the value with its ETag")
    func fetchVariable() async throws {
        let (service, transport) = makeService([.json(#"{"name":"GHAST_QUEUE_MAC_VM","value":"hello"}"#, headers: ["ETag": "e1"])])

        let result = try await service.fetchActionsVariable(scope: .repository(fullName: "octo/ghast"), name: "GHAST_QUEUE_MAC_VM", etag: "e0")

        guard case let .fresh(value, etag) = result else { Issue.record("expected fresh"); return }
        #expect(value == "hello")
        #expect(etag == "e1")
        let request = try #require(await transport.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.path == "/repos/octo/ghast/actions/variables/GHAST_QUEUE_MAC_VM")
        #expect(request.value(forHTTPHeaderField: "If-None-Match") == "e0")
        expectStandardHeaders(request)
    }

    @Test("a variable read maps 304 to not modified and 404 to no value")
    func fetchVariableConditional() async throws {
        let (service, _) = makeService([.json("", status: 304), .json(#"{"message":"Not Found"}"#, status: 404)])
        let scope = RunnerScope.organization(login: "blackpaw")

        guard case .notModified = try await service.fetchActionsVariable(scope: scope, name: "V", etag: "e") else {
            Issue.record("expected notModified"); return
        }
        guard case let .fresh(value, etag) = try await service.fetchActionsVariable(scope: scope, name: "V", etag: nil) else {
            Issue.record("expected fresh"); return
        }
        #expect(value == nil)
        #expect(etag == nil)
    }

    @Test("a repo variable write tries PATCH, then creates it with POST on 404")
    func setRepoVariable() async throws {
        let (service, transport) = makeService([.json(#"{"message":"Not Found"}"#, status: 404), .json("", status: 201)])

        try await service.setActionsVariable(scope: .repository(fullName: "octo/ghast"), name: "V", value: "x")

        let requests = await transport.requests
        #expect(requests.map(\.httpMethod) == ["PATCH", "POST"])
        #expect(requests[0].url?.path == "/repos/octo/ghast/actions/variables/V")
        #expect(requests[1].url?.path == "/repos/octo/ghast/actions/variables")
        #expect(try body(requests[0]) as NSDictionary == ["name": "V", "value": "x"])
        #expect(try body(requests[1]) as NSDictionary == ["name": "V", "value": "x"])
        #expect(requests[1].value(forHTTPHeaderField: "Content-Type") == "application/json")
    }

    @Test("an existing variable is updated with PATCH alone")
    func setVariablePatchOnly() async throws {
        let (service, transport) = makeService([.json("", status: 204)])
        try await service.setActionsVariable(scope: .repository(fullName: "octo/ghast"), name: "V", value: "x")
        #expect(await transport.requests.map(\.httpMethod) == ["PATCH"])
    }

    @Test("an org variable is created visible to no repository")
    func setOrgVariable() async throws {
        let (service, transport) = makeService([.json("", status: 404), .json("", status: 201)])

        try await service.setActionsVariable(scope: .organization(login: "blackpaw"), name: "V", value: "x")

        let post = await transport.requests[1]
        #expect(post.url?.path == "/orgs/blackpaw/actions/variables")
        let json = try body(post)
        #expect(json["visibility"] as? String == "selected")
        #expect((json["selected_repository_ids"] as? [Int]) == [])
        #expect(json["name"] as? String == "V")
        #expect(json["value"] as? String == "x")
    }

    @Test("a refused write throws")
    func setVariableForbidden() async {
        let (service, _) = makeService([.json(#"{"message":"Forbidden"}"#, status: 403)])
        await #expect(throws: GitHubAPIError.self) {
            try await service.setActionsVariable(scope: .repository(fullName: "octo/ghast"), name: "V", value: "x")
        }
    }

    @Test("deleting a variable that is already gone succeeds")
    func deleteVariable() async throws {
        let (service, transport) = makeService([.json("", status: 204), .json(#"{"message":"Not Found"}"#, status: 404)])
        try await service.deleteActionsVariable(scope: .repository(fullName: "octo/ghast"), name: "V")
        try await service.deleteActionsVariable(scope: .repository(fullName: "octo/ghast"), name: "V")
        let requests = await transport.requests
        #expect(requests.map(\.httpMethod) == ["DELETE", "DELETE"])
        #expect(requests[0].url?.path == "/repos/octo/ghast/actions/variables/V")
    }
}
