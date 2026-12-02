import AppKit
import Observation
import SkilliCore
import Synchronization

/// Read-only access to the signed-in Workspace directory. Calendar invitations supply
/// the group address, while Cloud Identity supplies the people in the group.
@MainActor
@Observable
final class GoogleGroupBook {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    private struct ClientFile: Decodable {
        struct Client: Codable {
            let clientID: String
            let clientSecret: String
            enum CodingKeys: String, CodingKey {
                case clientID = "client_id", clientSecret = "client_secret"
            }
        }
        let installed: Client
    }

    private struct Login: Codable {
        let client: ClientFile.Client
        let domain: String
        let refresh: String
    }

    private static let keychainAccount = "calendar-google-groups"
    private static let scope = "https://www.googleapis.com/auth/cloud-identity.groups.readonly"
    @ObservationIgnored private lazy var login: Login? = Keychain.read(account: Self.keychainAccount)
        .flatMap { try? JSONDecoder().decode(Login.self, from: Data($0.utf8)) }
    private(set) var domain: String?
    private(set) var signingIn = false
    @ObservationIgnored private var access: (token: String, expires: Date)?
    @ObservationIgnored private var refresh: Task<String?, Never>?
    @ObservationIgnored private var generation = 0

    var isConnected: Bool {
        domain != nil || login != nil
    }

    func readConnection() {
        domain = login?.domain
    }

    func disconnect() {
        generation += 1
        refresh?.cancel()
        refresh = nil
        access = nil
        login = nil
        domain = nil
        Keychain.delete(account: Self.keychainAccount)
    }

    private static var bundledClient: ClientFile.Client? {
        guard let id = Bundle.main.object(forInfoDictionaryKey: "SkilliGoogleGroupsClientID") as? String,
              let secret = Bundle.main.object(forInfoDictionaryKey: "SkilliGoogleGroupsClientSecret") as? String,
              id.hasSuffix(".apps.googleusercontent.com"), !secret.isEmpty else { return nil }
        return ClientFile.Client(clientID: id, clientSecret: secret)
    }

    var hasBundledClient: Bool { Self.bundledClient != nil }

    func connect(clientFile: Data? = nil, domain entered: String) async throws {
        guard !signingIn else { return }
        let domain = entered.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard domain.wholeMatch(of: /[a-z0-9-]+(?:\.[a-z0-9-]+)+/) != nil else {
            throw Failure("Enter your Google Workspace domain, such as example.com.")
        }
        let client = clientFile.flatMap { try? JSONDecoder().decode(ClientFile.self, from: $0).installed } ?? Self.bundledClient
        guard let client, client.clientID.hasSuffix(".apps.googleusercontent.com"), !client.clientSecret.isEmpty else {
            throw Failure("Choose the JSON file for a Google Desktop app OAuth client.")
        }
        signingIn = true
        defer { signingIn = false }
        let state = MCPOAuth.makeVerifier()
        let verifier = MCPOAuth.makeVerifier()
        let callback = Mutex<(code: String?, error: String?)?>(nil)
        guard let server = LoopbackServer(handler: { request in
            guard request.target.hasPrefix("/callback?") else { return .init(status: 404) }
            let candidate = MCPOAuth.callback(request.target)
            guard candidate.state == state else { return .init(status: 400) }
            callback.withLock { if $0 == nil { $0 = (candidate.code, candidate.error) } }
            return .html("<!doctype html><meta charset=utf-8><title>skil.li</title>Return to skil.li to finish connecting Google Workspace.")
        }), let port = await server.port() else { throw Failure("Couldn’t open the local sign-in callback.") }
        defer { server.stop() }
        let redirect = "http://127.0.0.1:\(port)/callback"
        var authorization = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        authorization.queryItems = [
            .init(name: "client_id", value: client.clientID), .init(name: "redirect_uri", value: redirect),
            .init(name: "response_type", value: "code"), .init(name: "scope", value: Self.scope),
            .init(name: "code_challenge", value: MCPOAuth.challenge(for: verifier)), .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state), .init(name: "access_type", value: "offline"),
            .init(name: "prompt", value: "consent select_account"), .init(name: "hd", value: domain)
        ]
        guard let url = authorization.url, NSWorkspace.shared.open(url) else { throw Failure("Couldn’t open Google sign-in.") }
        let deadline = ContinuousClock.now + .seconds(180)
        while ContinuousClock.now < deadline {
            if let result = callback.withLock({ $0 }) {
                guard let code = result.code, result.error == nil else { throw Failure("Google sign-in was declined.") }
                let tokens = try await Self.tokens(client: client, grant: [
                    ("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirect), ("code_verifier", verifier)
                ])
                guard let refreshToken = tokens.refresh else { throw Failure("Google did not grant offline access. Connect again.") }
                let login = Login(client: client, domain: domain, refresh: refreshToken)
                try Keychain.save(String(decoding: try JSONEncoder().encode(login), as: UTF8.self), account: Self.keychainAccount)
                generation += 1
                refresh?.cancel()
                refresh = nil
                self.login = login
                self.domain = domain
                access = (tokens.access, tokens.expiresAt ?? .now)
                return
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw Failure("Google sign-in timed out.")
    }

    func members(for attendees: [AgendaEvent.Attendee]) async -> (groups: [String: [String]], complete: Bool) {
        guard let domain = login?.domain else { return ([:], false) }
        let candidates = Set(attendees.compactMap { $0.email?.lowercased() }
            .filter { $0.hasSuffix("@\(domain)") || $0.hasSuffix("@googlegroups.com") })
        let knownGroups = Set(attendees.filter(\.isGroup).compactMap { $0.email?.lowercased() })
        let generation = self.generation
        guard !candidates.isEmpty, let token = await token(), generation == self.generation else { return ([:], false) }
        let lookup: @Sendable (String) async -> (String, [String]?) = { [weak self] address in
            guard let self else { return (address, nil) }
            let members = try? await self.members(of: address, token: token, generation: generation, knownGroup: knownGroups.contains(address))
            return (address, members)
        }
        return await withTaskGroup(of: (String, [String]?).self) { tasks in
            var remaining = candidates.makeIterator()
            for address in candidates.prefix(4) {
                _ = remaining.next()
                tasks.addTask { await lookup(address) }
            }
            var memberships: [String: [String]] = [:]
            var complete = true
            for await (address, members) in tasks {
                guard generation == self.generation, !Task.isCancelled else {
                    tasks.cancelAll()
                    return ([:], false)
                }
                if let members {
                    if !members.isEmpty { memberships[address] = members }
                } else {
                    complete = false
                }
                if let next = remaining.next() {
                    tasks.addTask { await lookup(next) }
                }
            }
            return (memberships, complete)
        }
    }

    private func token() async -> String? {
        if let access, access.expires.timeIntervalSinceNow > 60 { return access.token }
        if let refresh { return await refresh.value }
        guard let login else { return nil }
        let generation = self.generation
        let task = Task { [weak self] () -> String? in
            guard let self else { return nil }
            let tokens = try? await Self.tokens(client: login.client, grant: [
                ("grant_type", "refresh_token"), ("refresh_token", login.refresh)
            ])
            guard generation == self.generation else { return nil }
            self.refresh = nil
            guard let tokens else { return nil }
            self.access = (tokens.access, tokens.expiresAt ?? .now)
            return tokens.access
        }
        refresh = task
        return await task.value
    }

    private nonisolated static func tokens(client: ClientFile.Client, grant: [(String, String)]) async throws
        -> (access: String, refresh: String?, expiresAt: Date?) {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!, timeoutInterval: 12)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = MCPOAuth.form(grant + [("client_id", client.clientID), ("client_secret", client.clientSecret)])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let tokens = MCPOAuth.tokens(data) else {
            throw Failure("Google rejected the Groups connection. Check that the Workspace app allows the Cloud Identity Groups read-only scope.")
        }
        return tokens
    }

    private struct Group: Decodable { let name: String }
    private struct Page: Decodable {
        struct Member: Decodable {
            struct Key: Decodable { let id: String }
            let preferredMemberKey: Key?
            let type: String?
        }
        let memberships: [Member]?
        let nextPageToken: String?
    }

    private func members(of address: String, token: String, generation: Int, knownGroup: Bool) async throws -> [String] {
        let group: Group? = try await get("/v1/groups:lookup", query: [.init(name: "groupKey.id", value: address)],
                                          token: token, generation: generation, allowNotFound: !knownGroup)
        guard let group else { return [] }
        guard group.name.wholeMatch(of: /groups\/[A-Za-z0-9_-]+/) != nil else { throw Failure("Invalid Google group ID.") }
        var members: [String] = []
        var cursor: String?
        var visited = Set<String>()
        repeat {
            var query = [URLQueryItem(name: "view", value: "FULL"), .init(name: "pageSize", value: "500")]
            if let cursor, !cursor.isEmpty {
                guard visited.insert(cursor).inserted else { throw Failure("Google repeated a membership page.") }
                query.append(.init(name: "pageToken", value: cursor))
            }
            let fetched: Page? = try await get("/v1/\(group.name)/memberships", query: query, token: token, generation: generation)
            guard let page = fetched else { throw Failure("The Google group is unavailable.") }
            members += (page.memberships ?? []).filter { $0.type == "USER" }.compactMap { $0.preferredMemberKey?.id }
            cursor = page.nextPageToken
        } while cursor?.isEmpty == false
        return members
    }

    private func get<Response: Decodable>(_ path: String, query: [URLQueryItem], token: String, generation: Int,
                                           allowNotFound: Bool = false) async throws -> Response? {
        try Task.checkCancellation()
        guard generation == self.generation else { throw CancellationError() }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "cloudidentity.googleapis.com"
        components.path = path
        components.queryItems = query
        guard let url = components.url else { throw Failure("Invalid Groups request.") }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 404, allowNotFound { return nil }
        guard status == 200 else { throw Failure("The Google group is unavailable.") }
        return try JSONDecoder().decode(Response.self, from: data)
    }
}
