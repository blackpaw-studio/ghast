import XCTest
@testable import Ghast

@MainActor
final class GitHubAuthServiceTests: XCTestCase {
    
    var authService: GitHubAuthService!
    var apiService: MockGitHubAPIService!
    
    override func setUp() async throws {
        apiService = MockGitHubAPIService()
        authService = GitHubAuthService(apiService: apiService, tokenStore: InMemoryTokenStore())
    }

    override func tearDown() async throws {
        authService = nil
    }
    
    // MARK: - Initialization Tests
    
    func testInitialState() {
        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertNil(authService.currentUser)
        XCTAssertFalse(authService.isLoading)
        XCTAssertFalse(authService.isAuthenticating)
        XCTAssertTrue(authService.isCheckingStoredAuth) // Should start as true
    }
    
    // MARK: - Stored Authentication Tests
    
    func testCheckStoredAuthenticationWithNoTokenStaysSignedOut() async {
        await authService.checkStoredAuthentication()
        
        XCTAssertFalse(authService.isCheckingStoredAuth)
        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertNil(authService.currentUser)
    }

    func testCheckStoredAuthenticationRestoresStoredToken() async {
        let service = GitHubAuthService(apiService: apiService, tokenStore: InMemoryTokenStore(token: "stored-token"))
        
        await service.checkStoredAuthentication()
        
        XCTAssertFalse(service.isCheckingStoredAuth)
        XCTAssertTrue(service.isAuthenticated)
    }
    
    func testStoredTokenIsHandedToInjectedAPIService() async {
        let service = GitHubAuthService(apiService: apiService, tokenStore: InMemoryTokenStore(token: "stored-token"))
        
        await service.checkExistingAuth()
        
        XCTAssertEqual(apiService.accessTokens, ["stored-token"])
        XCTAssertTrue(service.isAuthenticated)
        XCTAssertEqual(service.currentUser?.login, "testuser")
    }
    
    // MARK: - Sign Out Tests
    
    func testSignOut() {
        // Set up authenticated state
        let mockUser = GitHubUser(
            id: 123,
            login: "testuser",
            avatarURL: "https://example.com/avatar.png",
            name: "Test User",
            email: "test@example.com"
        )
        authService.currentUser = mockUser
        authService.isAuthenticated = true
        
        // Sign out
        authService.signOut()
        
        // Verify state is cleared
        XCTAssertFalse(authService.isAuthenticated)
        XCTAssertNil(authService.currentUser)
    }
    
    // MARK: - Test Helper Methods
    
    func testSimulateSuccessfulAuth() {
        let mockUser = GitHubUser(
            id: 456,
            login: "simulateduser",
            avatarURL: "https://example.com/avatar2.png",
            name: "Simulated User",
            email: "simulated@example.com"
        )
        
        authService.simulateSuccessfulAuth(user: mockUser)
        
        XCTAssertTrue(authService.isAuthenticated)
        XCTAssertNotNil(authService.currentUser)
        XCTAssertEqual(authService.currentUser?.login, "simulateduser")
        XCTAssertFalse(authService.isLoading)
        XCTAssertFalse(authService.isAuthenticating)
    }
}
