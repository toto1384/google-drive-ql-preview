//
//  GDriveQLApp.swift
//  Host app: holds the Quick Look extension and does the one-time Google sign-in.
//

import SwiftUI
import AppKit
import Network
import CryptoKit
import UniformTypeIdentifiers

@main
enum Main {
    static func main() {
        if CommandLine.arguments.contains("--serve") {
            Agent.run()
        }
        GDriveQLApp.main()
    }
}

struct GDriveQLApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        WindowGroup("GDrive Preview") {
            ContentView().frame(width: 460)
        }
        .windowResizability(.contentSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@MainActor
final class Model: ObservableObject {
    @Published var hasClient = GDrive.loadClient() != nil
    @Published var email = GDrive.loadToken().map { $0.email ?? "signed in" }
    @Published var busy = false
    @Published var error: String?

    private var server: LoopbackServer?

    func chooseClientJSON() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = "Choose the OAuth client JSON you downloaded from Google Cloud"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = try? Data(contentsOf: url), let client = GDrive.parseClient(data) else {
            error = "That file has no client_id and client_secret."
            return
        }
        do {
            try GDrive.saveClient(client)
            hasClient = true
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func saveClient(id: String, secret: String) {
        let id = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id.hasSuffix(".apps.googleusercontent.com"), !secret.isEmpty else {
            error = "The client ID ends in .apps.googleusercontent.com, and the secret can't be empty."
            return
        }
        do {
            try GDrive.saveClient(OAuthClient(client_id: id, client_secret: secret))
            hasClient = true
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func signIn() {
        guard let client = GDrive.loadClient() else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                try await runOAuth(client)
                email = try await GDrive.userEmail() ?? "signed in"
                if var token = GDrive.loadToken() {
                    token.email = email
                    try GDrive.saveToken(token)
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func signOut() {
        GDrive.signOut()
        email = nil
    }

    /// OAuth for installed apps: browser sign-in, loopback redirect, PKCE.
    private func runOAuth(_ client: OAuthClient) async throws {
        let verifier = Self.randomURLSafe(32)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = Self.randomURLSafe(16)

        let server = LoopbackServer()
        self.server = server
        defer { server.stop(); self.server = nil }
        let port = try await server.start()
        let redirect = "http://127.0.0.1:\(port)"

        var comps = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: client.client_id),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: GDrive.scope),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        NSWorkspace.shared.open(comps.url!)

        let params = try await server.waitForRedirect()
        NSApp.activate(ignoringOtherApps: true)
        if let err = params["error"] { throw GDriveError.http(400, err) }
        guard params["state"] == state, let code = params["code"] else { throw GDriveError.http(400, "bad redirect") }

        let json = try await GDrive.postForm("https://oauth2.googleapis.com/token", [
            "client_id": client.client_id,
            "client_secret": client.client_secret,
            "code": code,
            "code_verifier": verifier,
            "redirect_uri": redirect,
            "grant_type": "authorization_code",
        ])
        guard let refresh = json["refresh_token"] as? String else {
            throw GDriveError.http(200, "Google sent no refresh token")
        }
        GDrive.clearCache()
        try GDrive.saveToken(Token(
            refresh_token: refresh,
            access_token: json["access_token"] as? String,
            expiry: Date().addingTimeInterval(json["expires_in"] as? Double ?? 3600)))
    }

    private static func randomURLSafe(_ bytes: Int) -> String {
        Data((0..<bytes).map { _ in UInt8.random(in: 0...255) }).base64URL
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Tiny HTTP server on 127.0.0.1 that catches the OAuth redirect.
final class LoopbackServer {
    private var listener: NWListener?
    private var redirect: CheckedContinuation<[String: String], Error>?

    func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        return try await withCheckedThrowingContinuation { cont in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    cont.resume(returning: listener.port!.rawValue)
                case .failed(let e):
                    listener.stateUpdateHandler = nil
                    cont.resume(throwing: e)
                default: break
                }
            }
            listener.start(queue: .main)
        }
    }

    func waitForRedirect() async throws -> [String: String] {
        try await withCheckedThrowingContinuation { redirect = $0 }
    }

    func stop() {
        listener?.cancel()
        redirect?.resume(throwing: CancellationError())
        redirect = nil
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: .main)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            let request = String(decoding: data ?? Data(), as: UTF8.self)
            let path = request.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            let items = URLComponents(string: "http://x\(path)")?.queryItems ?? []
            let params = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })

            let isRedirect = params["code"] != nil || params["error"] != nil
            let body = isRedirect
                ? "<!doctype html><meta charset=utf-8><body style='font:16px -apple-system;text-align:center;padding-top:20vh'>"
                  + (params["code"] != nil ? "Signed in. You can close this tab." : "Sign-in failed: \(params["error"]!)")
                : ""
            let status = isRedirect ? "200 OK" : "404 Not Found"
            let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in conn.cancel() })

            if isRedirect, let self, let redirect = self.redirect {
                self.redirect = nil
                redirect.resume(returning: params)
            }
        }
    }
}

struct ContentView: View {
    @StateObject private var model = Model()
    @State private var editingClient = false
    @State private var clientID = ""
    @State private var clientSecret = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Quick Look for Google Drive").font(.title2.bold())

            step(1, done: model.hasClient,
                 title: model.hasClient ? "OAuth client set" : "Add your OAuth client",
                 detail: "Desktop app client from Google Cloud Console: JSON file, or paste the ID and secret.") {
                Button(model.hasClient ? "Replace…" : "Choose JSON…") { model.chooseClientJSON() }
            }

            if !model.hasClient || editingClient {
                VStack(alignment: .trailing, spacing: 8) {
                    TextField("Client ID", text: $clientID)
                    SecureField("Client secret", text: $clientSecret)
                    Button("Save") {
                        model.saveClient(id: clientID, secret: clientSecret)
                        if model.hasClient { editingClient = false; clientSecret = "" }
                    }
                    .disabled(clientID.isEmpty || clientSecret.isEmpty)
                }
                .textFieldStyle(.roundedBorder)
                .padding(.leading, 36)
            } else {
                Button("Paste ID and secret instead…") { editingClient = true }
                    .buttonStyle(.link)
                    .padding(.leading, 36)
            }

            step(2, done: model.email != nil,
                 title: model.email.map { "Signed in as \($0)" } ?? "Sign in with Google",
                 detail: "Read-only access, used only to render previews.") {
                if model.email != nil {
                    Button("Sign out") { model.signOut() }
                } else {
                    Button(model.busy ? "Waiting for browser…" : "Sign in…") { model.signIn() }
                        .disabled(!model.hasClient || model.busy)
                }
            }

            if let error = model.error {
                Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            HStack {
                Text("Select a .gdoc, .gsheet, .gslides or .gdraw file in Finder and press Space.")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Clear cache") { GDrive.clearCache() }
            }
        }
        .padding(24)
    }

    private func step<A: View>(_ n: Int, done: Bool, title: String, detail: String,
                               @ViewBuilder action: () -> A) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: done ? "checkmark.circle.fill" : "\(n).circle")
                .font(.title2)
                .foregroundStyle(done ? .green : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            action()
        }
    }
}
