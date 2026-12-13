//
//  Cache.swift
//  Exported PDFs, shared by the agent (writes) and the extension (reads).
//

import Foundation

/// A preview request from the extension to the agent.
struct PreviewRequest: Codable {
    let id: String
    let resourceKey: String?
}

struct Cache {
    let id: String
    let pdfURL: URL, stampURL: URL, resultURL: URL

    init(id: String) {
        self.id = id
        pdfURL = GDrive.cacheDir.appendingPathComponent("\(id).pdf")
        stampURL = GDrive.cacheDir.appendingPathComponent("\(id).modified")
        resultURL = GDrive.cacheDir.appendingPathComponent("\(id).result")
    }

    var pdf: Data? { try? Data(contentsOf: pdfURL) }
    var stamp: String? { try? String(contentsOf: stampURL, encoding: .utf8) }

    /// Written by the agent when it is done: empty on success, else the error message.
    var result: String? { try? String(contentsOf: resultURL, encoding: .utf8) }

    func writeResult(_ message: String) {
        try? FileManager.default.createDirectory(at: GDrive.cacheDir, withIntermediateDirectories: true)
        try? message.write(to: resultURL, atomically: true, encoding: .utf8)
    }

    func clearResult() {
        try? FileManager.default.removeItem(at: resultURL)
    }

    /// Asks the agent to check the file and export it again if it changed.
    func request(resourceKey: String?) throws {
        clearResult()
        try FileManager.default.createDirectory(at: GDrive.requestsDir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(PreviewRequest(id: id, resourceKey: resourceKey))
        try data.write(to: GDrive.requestsDir.appendingPathComponent("\(id).json"), options: .atomic)
    }

    /// Exports a new PDF when the Drive file changed since the cached copy.
    func update(resourceKey: String?) async throws {
        let file = try await GDrive.metadata(id, resourceKey: resourceKey)
        if pdf != nil, stamp == file.modifiedTime { return }

        let kind = file.mimeType.replacingOccurrences(of: "application/vnd.google-apps.", with: "")
        guard ["document", "spreadsheet", "presentation", "drawing"].contains(kind) else {
            throw GDriveError.unsupported("This file type (\(file.mimeType))")
        }
        let pdf = try await GDrive.exportPDF(id, resourceKey: resourceKey, file: file)
        try FileManager.default.createDirectory(at: GDrive.cacheDir, withIntermediateDirectories: true)
        try pdf.write(to: pdfURL, options: .atomic)
        try file.modifiedTime.write(to: stampURL, atomically: true, encoding: .utf8)
    }
}
