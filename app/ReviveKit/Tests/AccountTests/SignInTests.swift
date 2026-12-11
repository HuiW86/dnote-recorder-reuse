import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import Account

// Each login is its own sign-in (#150, product-spec.md §7.3b): what the user agreed to send the
// account holds for one sign-in, so the app needs a name for it that a refresh keeps and another
// login, even to the same account, does not.

private func decoded(_ json: String) throws -> AccountTokens {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(AccountTokens.self, from: Data(json.utf8))
}

struct SignInTests {
    @Test func eachLoginIsItsOwnSignIn() async throws {
        let clock = TestClock()
        let store = InMemorySessionStore()
        let stub = StubTransport([.json(200, tokens(2)), .json(200, userJSON), .json(200, tokens(3))])
        let session = AccountSession(client: AccountClient(baseURL: base, transport: stub), store: store,
                                     now: { clock.now })
        #expect(await session.signIn == nil)

        try await session.adopt(try decoded(tokens(1)))
        let first = try #require(await session.signIn)
        // A refresh keeps it, also on disk.
        clock.advance(1_000)
        _ = try await session.reloadUser()
        let afterRefresh = await session.signIn
        let stored = try store.load()?.signIn
        #expect(afterRefresh == first && stored == first)
        #expect(stub.requests.first?.url?.path == "/v1/auth/refresh")
        // So does a password change.
        try await session.changePassword(current: "old-password", new: "new-password")
        let afterPassword = await session.signIn
        #expect(afterPassword == first)

        // The same account logging in again (its sign-in ran out) is another sign-in.
        try await session.adopt(try decoded(tokens(4)))
        let again = await session.signIn
        #expect(again != nil && again != first)
        await session.signOut()
        let signedOut = await session.signIn
        #expect(signedOut == nil)
    }

    /// A session stored before sign-ins had names gets one when loaded, and keeps it.
    @Test func anEarlierStoredSessionIsNamedOnce() async throws {
        let user = AccountUser(id: UUID(), phone: "+8613812345678", email: nil, emailVerified: false, hasPassword: false)
        let store = InMemorySessionStore(SavedSession(refreshToken: "r1", user: user, signIn: nil))
        let session = AccountSession(client: AccountClient(baseURL: base, transport: StubTransport([])), store: store)
        let named = try #require(await session.signIn)
        let stored = try store.load()?.signIn
        #expect(stored == named)
        let reopened = AccountSession(client: AccountClient(baseURL: base, transport: StubTransport([])), store: store)
        let same = await reopened.signIn
        #expect(same == named)
    }
}
