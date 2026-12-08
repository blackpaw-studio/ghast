import Foundation
import SwiftUI
import os

/// Protocol for GitHub API operations to enable testing
@MainActor
protocol GitHubAPIServiceProtocol {
    func setAccessToken(_ token: String)
    func fetchCurrentUser(token: String?) async throws -> AuthenticatedUser
    func fetchRepositories() async throws -> [GitHubRepository]
    func fetchAdminOrganizations() async throws -> [GitHubOrganization]
    func fetchRunners(in scope: RunnerScope) async throws -> [GitHubRunner]
    func createRegistrationToken(for scope: RunnerScope) async throws -> GitHubRunnerRegistrationToken
    func createRemoveToken(for scope: RunnerScope) async throws -> GitHubRunnerRemoveToken
    func deleteRunner(runnerId: Int, from scope: RunnerScope) async throws
    func fetchRunnerApplications(for scope: RunnerScope) async throws -> [GitHubRunnerApplication]
    func fetchRunnerGroups(org: String) async throws -> [GitHubRunnerGroup]
    /// Registers a one-job runner without `config.sh`. `runnerGroupID` is 1 (Default) for a
    /// repository; `labels` must hold at least one entry.
    func generateJITConfig(
        for scope: RunnerScope,
        name: String,
        runnerGroupID: Int,
        labels: [String],
        workFolder: String
    ) async throws -> GitHubJITConfig
    /// The first page (100) of a repository's runs with `status`, sent with `If-None-Match`
    /// when `etag` is given; 304 is `.notModified`, not an error.
    func fetchWorkflowRuns(repo: String, status: String, etag: String?) async throws -> Conditional<[GitHubWorkflowRun]>
    /// The first page (100) of a run's jobs, conditional like `fetchWorkflowRuns`.
    func fetchJobs(repo: String, runID: Int, etag: String?) async throws -> Conditional<[GitHubWorkflowJob]>
    /// An Actions variable's value, conditional like `fetchWorkflowRuns`; a missing variable
    /// is `.fresh(nil)`.
    func fetchActionsVariable(scope: RunnerScope, name: String, etag: String?) async throws -> Conditional<String?>
    /// Creates or overwrites an Actions variable.
    func setActionsVariable(scope: RunnerScope, name: String, value: String) async throws
    /// Deletes an Actions variable; already gone is fine.
    func deleteActionsVariable(scope: RunnerScope, name: String) async throws
}

/// Inert default for the environment key: never touches the network or a token.
/// Every call throws `GitHubAPIError.notConfigured` and logs a fault, so a view that
/// was never given a real service shows an error state instead of crashing.
struct UnconfiguredGitHubAPIService: GitHubAPIServiceProtocol {
    private static let logger = Logger(subsystem: "net.evancoleman.ghast", category: "api")

    nonisolated init() {}

    private func unconfigured(_ operation: String) -> GitHubAPIError {
        Self.logger.fault("GitHubAPIService not injected; \(operation, privacy: .public) called on the unconfigured default")
        return .notConfigured
    }

    func setAccessToken(_ token: String) {
        Self.logger.fault("GitHubAPIService not injected; setAccessToken called on the unconfigured default")
    }
    func fetchCurrentUser(token: String?) async throws -> AuthenticatedUser { throw unconfigured("fetchCurrentUser") }
    func fetchRepositories() async throws -> [GitHubRepository] { throw unconfigured("fetchRepositories") }
    func fetchAdminOrganizations() async throws -> [GitHubOrganization] { throw unconfigured("fetchAdminOrganizations") }
    func fetchRunners(in scope: RunnerScope) async throws -> [GitHubRunner] { throw unconfigured("fetchRunners") }
    func createRegistrationToken(for scope: RunnerScope) async throws -> GitHubRunnerRegistrationToken { throw unconfigured("createRegistrationToken") }
    func createRemoveToken(for scope: RunnerScope) async throws -> GitHubRunnerRemoveToken { throw unconfigured("createRemoveToken") }
    func deleteRunner(runnerId: Int, from scope: RunnerScope) async throws { throw unconfigured("deleteRunner") }
    func fetchRunnerApplications(for scope: RunnerScope) async throws -> [GitHubRunnerApplication] { throw unconfigured("fetchRunnerApplications") }
    func fetchRunnerGroups(org: String) async throws -> [GitHubRunnerGroup] { throw unconfigured("fetchRunnerGroups") }
    func generateJITConfig(
        for scope: RunnerScope,
        name: String,
        runnerGroupID: Int,
        labels: [String],
        workFolder: String
    ) async throws -> GitHubJITConfig { throw unconfigured("generateJITConfig") }
    func fetchWorkflowRuns(repo: String, status: String, etag: String?) async throws -> Conditional<[GitHubWorkflowRun]> {
        throw unconfigured("fetchWorkflowRuns")
    }
    func fetchJobs(repo: String, runID: Int, etag: String?) async throws -> Conditional<[GitHubWorkflowJob]> {
        throw unconfigured("fetchJobs")
    }
    func fetchActionsVariable(scope: RunnerScope, name: String, etag: String?) async throws -> Conditional<String?> {
        throw unconfigured("fetchActionsVariable")
    }
    func setActionsVariable(scope: RunnerScope, name: String, value: String) async throws { throw unconfigured("setActionsVariable") }
    func deleteActionsVariable(scope: RunnerScope, name: String) async throws { throw unconfigured("deleteActionsVariable") }
}

/// Environment key for injecting API service
struct GitHubAPIServiceKey: EnvironmentKey {
    // Computed so each read builds a fresh instance; avoids a non-Sendable `static let`.
    static var defaultValue: any GitHubAPIServiceProtocol { UnconfiguredGitHubAPIService() }
}

extension EnvironmentValues {
    var gitHubAPIService: any GitHubAPIServiceProtocol {
        get { self[GitHubAPIServiceKey.self] }
        set { self[GitHubAPIServiceKey.self] = newValue }
    }
}