//
//  GDrive.swift
//  Shared by the app (sign-in) and the Quick Look extension (preview).
//

import Foundation

enum GDriveError: LocalizedError {
    case notConfigured
    case notSignedIn
    case unsupported(String)
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "No Google OAuth client is set up. Open the GDrive Preview app."
        case .notSignedIn: return "Not signed in to Google. Open the GDrive Preview app and sign in."
        case .unsupported(let what): return "\(what) can't be previewed."
        case .http(let code, let body):
            // Google errors look like {"error": {"message": ...}} or {"error": "...", "error_description": ...}
            let json = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any]
            let message = ((json?["error"] as? [String: Any])?["message"] as? String)
                ?? json?["error_description"] as? String
                ?? body
            return "Google returned HTTP \(code): \(message)"
        }
    }
}

struct OAuthClient: Codable {
    let client_id: String
    let client_secret: String
}

struct Token: Codable {
    var refresh_token: String
    var access_token: String?
    var expiry: Date?
    var email: String?
}

struct DriveFile: Decodable {
    let name: String
    let mimeType: String
    let modifiedTime: String
    let exportLinks: [String: String]?
}

/// Contents of a .gdoc/.gsheet/... file written by Google Drive for Desktop.
struct GDocLocalInfo: Decodable {
    let doc_id: String
    let resource_key: String?
    let email: String?
}

enum GDrive {
    static let scope = "https://www.googleapis.com/auth/drive.readonly"

    // The real home folder, also from inside the sandboxed extension
    // (its entitlements allow this one folder).
    static let supportDir: URL = {
        let home = String(cString: getpwuid(getuid())!.pointee.pw_dir)
        return URL(fileURLWithPath: home)
            .appendingPathComponent("Library/Application Support/GDriveQL", isDirectory: true)
    }()
    static let clientURL = supportDir.appendingPathComponent("client.json")
    static let tokenURL = supportDir.appendingPathComponent("token.json")
    static let cacheDir = supportDir.appendingPathComponent("cache", isDirectory: true)
    /// The extension drops one file per preview here; launchd starts the agent to handle it.
    static let requestsDir = supportDir.appendingPathComponent("requests", isDirectory: true)

    // MARK: Storage

    static func loadClient() -> OAuthClient? {
        guard let data = try? Data(contentsOf: clientURL) else { return nil }
        return parseClient(data)
    }

    /// Accepts the JSON downloaded from Google Cloud ({"installed": {...}}) or a flat one.
    static func parseClient(_ data: Data) -> OAuthClient? {
        struct Wrapped: Decodable { let installed: OAuthClient?; let web: OAuthClient? }
        if let w = try? JSONDecoder().decode(Wrapped.self, from: data), let c = w.installed ?? w.web { return c }
        return try? JSONDecoder().decode(OAuthClient.self, from: data)
    }

    static func saveClient(_ client: OAuthClient) throws {
        try write(JSONEncoder().encode(client), to: clientURL)
    }

    static func loadToken() -> Token? {
        guard let data = try? Data(contentsOf: tokenURL) else { return nil }
        return try? decoder.decode(Token.self, from: data)
    }

    static func saveToken(_ token: Token) throws {
        try write(encoder.encode(token), to: tokenURL)
    }

    static func signOut() {
        try? FileManager.default.removeItem(at: tokenURL)
        clearCache()
    }

    static func clearCache() {
        try? FileManager.default.removeItem(at: cacheDir)
    }

    private static func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }()

    // MARK: Network

    static func send(_ req: URLRequest) async throws -> (Data, Int) {
        let (data, resp) = try await URLSession.shared.data(for: req)
        return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }

    // MARK: OAuth

    static func postForm(_ url: String, _ fields: [String: String]) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: allowed)! }
        req.httpBody = fields.map { "\(enc($0.key))=\(enc($0.value))" }
            .joined(separator: "&")
            .data(using: .utf8)
        let (data, code) = try await send(req)
        guard code == 200 else { throw GDriveError.http(code, String(decoding: data, as: UTF8.self)) }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    /// Returns a valid access token, refreshing it when needed.
    static func accessToken(forceRefresh: Bool = false) async throws -> String {
        guard var token = loadToken() else { throw GDriveError.notSignedIn }
        if !forceRefresh, let t = token.access_token, let e = token.expiry, e > Date().addingTimeInterval(60) {
            return t
        }
        guard let client = loadClient() else { throw GDriveError.notConfigured }
        let json: [String: Any]
        do {
            json = try await postForm("https://oauth2.googleapis.com/token", [
                "client_id": client.client_id,
                "client_secret": client.client_secret,
                "refresh_token": token.refresh_token,
                "grant_type": "refresh_token",
            ])
        } catch GDriveError.http(400, let body) where body.contains("invalid_grant") {
            throw GDriveError.notSignedIn
        }
        guard let access = json["access_token"] as? String else { throw GDriveError.notSignedIn }
        token.access_token = access
        token.expiry = Date().addingTimeInterval(json["expires_in"] as? Double ?? 3600)
        try? saveToken(token)
        return access
    }

    // MARK: Drive API

    /// Authorized GET. Retries once with a fresh token on 401.
    static func get(_ url: URL, resourceKey: (id: String, key: String)? = nil,
                    timeout: TimeInterval = 30) async throws -> Data {
        for attempt in 0..<2 {
            var req = URLRequest(url: url, timeoutInterval: timeout)
            req.setValue("Bearer \(try await accessToken(forceRefresh: attempt > 0))", forHTTPHeaderField: "Authorization")
            if let rk = resourceKey, !rk.key.isEmpty {
                req.setValue("\(rk.id)/\(rk.key)", forHTTPHeaderField: "X-Goog-Drive-Resource-Keys")
            }
            let (data, code) = try await send(req)
            if code == 200 { return data }
            if code == 401 && attempt == 0 { continue }
            throw GDriveError.http(code, String(decoding: data, as: UTF8.self))
        }
        throw GDriveError.notSignedIn
    }

    static func metadata(_ id: String, resourceKey: String?, timeout: TimeInterval = 30) async throws -> DriveFile {
        var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files/\(id)")!
        comps.queryItems = [
            URLQueryItem(name: "fields", value: "name,mimeType,modifiedTime,exportLinks"),
            URLQueryItem(name: "supportsAllDrives", value: "true"),
        ]
        let data = try await get(comps.url!, resourceKey: (id, resourceKey ?? ""), timeout: timeout)
        return try JSONDecoder().decode(DriveFile.self, from: data)
    }

    /// Exports a Google Docs/Sheets/Slides/Drawings file as PDF.
    static func exportPDF(_ id: String, resourceKey: String?, file: DriveFile) async throws -> Data {
        var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files/\(id)/export")!
        comps.queryItems = [URLQueryItem(name: "mimeType", value: "application/pdf")]
        do {
            return try await get(comps.url!, resourceKey: (id, resourceKey ?? ""), timeout: 60)
        } catch GDriveError.http(403, let body) where body.contains("exportSizeLimitExceeded") {
            // The API export stops at 10 MB; the export link has no such limit.
            guard let link = file.exportLinks?["application/pdf"], let url = URL(string: link) else { throw GDriveError.http(403, body) }
            return try await get(url, resourceKey: (id, resourceKey ?? ""), timeout: 120)
        }
    }

    static func userEmail() async throws -> String? {
        let data = try await get(URL(string: "https://www.googleapis.com/drive/v3/about?fields=user(emailAddress)")!)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (json?["user"] as? [String: Any])?["emailAddress"] as? String
    }
}
