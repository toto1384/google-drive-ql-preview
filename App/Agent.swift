//
//  Agent.swift
//  `GDriveQL --serve`: started by launchd when the extension drops a request.
//  Exports the PDFs, then quits after a minute without requests.
//

import Foundation

enum Agent {
    static let idleTimeout: TimeInterval = 60

    static func run() -> Never {
        Task {
            var lastRequest = Date()
            while Date().timeIntervalSince(lastRequest) < idleTimeout {
                let files = (try? FileManager.default.contentsOfDirectory(
                    at: GDrive.requestsDir, includingPropertiesForKeys: nil)) ?? []
                let requests = files.filter { $0.pathExtension == "json" }
                if requests.isEmpty {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    continue
                }
                lastRequest = Date()
                await withTaskGroup(of: Void.self) { group in
                    for url in requests {
                        guard let data = try? Data(contentsOf: url) else { continue }
                        try? FileManager.default.removeItem(at: url)
                        guard let req = try? JSONDecoder().decode(PreviewRequest.self, from: data) else { continue }
                        group.addTask { await handle(req) }
                    }
                }
            }
            exit(0)
        }
        dispatchMain()
    }

    private static func handle(_ req: PreviewRequest) async {
        let cache = Cache(id: req.id)
        do {
            try await cache.update(resourceKey: req.resourceKey)
            cache.writeResult("")
        } catch {
            FileHandle.standardError.write(Data("\(req.id): \(error.localizedDescription)\n".utf8))
            cache.writeResult(error.localizedDescription)
        }
    }
}
