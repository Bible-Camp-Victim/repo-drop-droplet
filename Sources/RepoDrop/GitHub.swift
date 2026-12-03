//
//  GitHub.swift
//  RepoDrop
//
//  The few things this droplet asks GitHub: who the token belongs to, which
//  repositories it may push to, and to make a new one. The token itself
//  lives in the Keychain.
//

import Foundation
import LocalAuthentication
import Security

struct GitHubAccount: Codable, Equatable, Sendable {
    let id: Int
    let login: String
    let name: String?

    /// The address GitHub gives every account for commits, so the user's own
    /// address is never written into one.
    var commitEmail: String { "\(id)+\(login)@users.noreply.github.com" }
    var commitName: String { (name?.isEmpty == false ? name : nil) ?? login }
}

struct GitHubRepository: Codable, Equatable, Identifiable, Sendable {
    let id: Int
    let name: String
    let fullName: String
    let isPrivate: Bool
    let defaultBranch: String
    let htmlURL: URL

    enum CodingKeys: String, CodingKey {
        case id, name
        case fullName = "full_name"
        case isPrivate = "private"
        case defaultBranch = "default_branch"
        case htmlURL = "html_url"
    }
}

enum GitHubError: Error, Equatable {
    /// The token is wrong, expired or revoked.
    case unauthorized
    /// The token is fine but may not do this.
    case forbidden
    case nameTaken
    case invalidName
    case offline
    case unexpected(Int)
}

struct GitHubClient: Sendable {
    let token: String

    func account() async throws -> GitHubAccount {
        try await send("GET", "/user", as: GitHubAccount.self)
    }

    /// The repositories the account can push to, the most recently pushed
    /// first; the first hundred.
    func repositories() async throws -> [GitHubRepository] {
        struct Listed: Decodable {
            struct Permissions: Decodable { let push: Bool? }
            let id: Int
            let name: String
            let full_name: String
            let `private`: Bool
            let default_branch: String?
            let html_url: URL
            let archived: Bool?
            let permissions: Permissions?
        }
        let listed = try await send(
            "GET",
            "/user/repos?per_page=100&sort=pushed&affiliation=owner,collaborator,organization_member",
            as: [Listed].self
        )
        return listed
            .filter { $0.archived != true && $0.permissions?.push != false }
            .map {
                GitHubRepository(
                    id: $0.id, name: $0.name, fullName: $0.full_name, isPrivate: $0.private,
                    defaultBranch: $0.default_branch ?? "main", htmlURL: $0.html_url
                )
            }
    }

    func createRepository(name: String, isPrivate: Bool) async throws -> GitHubRepository {
        struct Body: Encodable {
            let name: String
            let `private`: Bool
            let auto_init = false
        }
        return try await send("POST", "/user/repos", body: Body(name: name, private: isPrivate), as: GitHubRepository.self)
    }

    /// A folder's name as a repository name: GitHub takes letters, digits,
    /// full stops, hyphens and underscores.
    static func repositoryName(for folder: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        var name = String(folder.map { allowed.contains($0) ? $0 : "-" })
        while name.contains("--") { name = name.replacingOccurrences(of: "--", with: "-") }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        if name.count > 100 { name = String(name.prefix(100)) }
        return name.isEmpty ? "new-repository" : name
    }

    // MARK: Requests

    private func send<Response: Decodable>(_ method: String, _ path: String, as type: Response.Type) async throws -> Response {
        try await send(method, path, bodyData: nil, as: type)
    }

    private func send<Body: Encodable, Response: Decodable>(_ method: String, _ path: String, body: Body, as type: Response.Type) async throws -> Response {
        try await send(method, path, bodyData: JSONEncoder().encode(body), as: type)
    }

    private func send<Response: Decodable>(_ method: String, _ path: String, bodyData: Data?, as type: Response.Type) async throws -> Response {
        guard let url = URL(string: "https://api.github.com" + path) else { throw GitHubError.unexpected(0) }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = method
        request.httpBody = bodyData
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("RepoDrop", forHTTPHeaderField: "User-Agent")
        if bodyData != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Self.session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw GitHubError.offline
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200..<300:
            do {
                return try JSONDecoder().decode(Response.self, from: data)
            } catch {
                throw GitHubError.unexpected(status)
            }
        case 401:
            throw GitHubError.unauthorized
        case 403, 404:
            throw GitHubError.forbidden
        case 422:
            let text = String(decoding: data, as: UTF8.self)
            throw text.contains("already exists") ? GitHubError.nameTaken : GitHubError.invalidName
        default:
            throw GitHubError.unexpected(status)
        }
    }

    /// Keeps nothing: no cache, no cookies, no stored credentials.
    private static let session = URLSession(configuration: .ephemeral)
}

/// The token, in the Keychain.
enum Secrets {
    private static let service = "droplet.repo-drop"
    private static let account = "github-token"

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func token() -> String? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        // Never a password prompt in Droppy's name: an item this copy of
        // Droppy may not read counts as no token.
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        let token = String(decoding: data, as: UTF8.self)
        return token.isEmpty ? nil : token
    }

    @discardableResult
    static func save(_ token: String) -> Bool {
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = Data(token.utf8)
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func remove() {
        SecItemDelete(query as CFDictionary)
    }
}
