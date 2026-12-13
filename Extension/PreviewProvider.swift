//
//  PreviewProvider.swift
//  Quick Look preview for Google Drive for Desktop files (.gdoc, .gsheet, .gslides, .gdraw, .gform).
//

import Cocoa
import Quartz
import UniformTypeIdentifiers
import os

private let log = Logger(subsystem: "com.toto1384.gdrive-ql.preview", category: "preview")

class PreviewProvider: QLPreviewProvider, QLPreviewingController {

    func providePreview(for request: QLFilePreviewRequest) async throws -> QLPreviewReply {
        let url = request.fileURL
        let id: String
        let resourceKey: String?
        do {
            (id, resourceKey) = try Self.readLocalFile(url)
        } catch {
            return Self.message("Can't read this file", detail: error.localizedDescription)
        }

        do {
            let pdf = try await Self.pdf(id: id, resourceKey: resourceKey, fileExtension: url.pathExtension)
            return Self.pdfReply(pdf)
        } catch GDriveError.unsupported(let what) {
            return Self.message("\(what) can't be previewed",
                                detail: "Open it in the browser instead.",
                                link: "https://drive.google.com/open?id=\(id)")
        } catch {
            log.error("Preview failed for \(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return Self.message("Preview failed", detail: error.localizedDescription)
        }
    }

    // MARK: Data

    /// Reads the Drive file ID from the JSON stub, or from the xattr Drive for Desktop sets.
    static func readLocalFile(_ url: URL) throws -> (String, String?) {
        if let data = try? Data(contentsOf: url),
           let info = try? JSONDecoder().decode(GDocLocalInfo.self, from: data) {
            return (info.doc_id, info.resource_key)
        }
        let name = "com.google.drivefs.item-id#S"
        var buf = [UInt8](repeating: 0, count: 256)
        let len = getxattr(url.path, name, &buf, buf.count, 0, 0)
        if len > 0 { return (String(decoding: buf[0..<len], as: UTF8.self), nil) }
        throw CocoaError(.fileReadCorruptFile)
    }

    /// Returns the cached PDF when the file is unchanged, else exports a new one.
    static func pdf(id: String, resourceKey: String?, fileExtension: String) async throws -> Data {
        if fileExtension == "gform" { throw GDriveError.unsupported("Google Forms") }

        let pdfURL = GDrive.cacheDir.appendingPathComponent("\(id).pdf")
        let stampURL = GDrive.cacheDir.appendingPathComponent("\(id).modified")
        let cached = try? Data(contentsOf: pdfURL)
        let cachedStamp = try? String(contentsOf: stampURL, encoding: .utf8)

        let file: DriveFile
        do {
            // Short timeout: when offline or slow, a cached copy is better than waiting.
            file = try await GDrive.metadata(id, resourceKey: resourceKey, timeout: cached == nil ? 30 : 3)
        } catch {
            if let cached { return cached }
            throw error
        }
        if let cached, cachedStamp == file.modifiedTime { return cached }

        guard file.mimeType.hasPrefix("application/vnd.google-apps."),
              ["document", "spreadsheet", "presentation", "drawing"].contains(file.mimeType.split(separator: ".").last.map(String.init) ?? "")
        else { throw GDriveError.unsupported("This file type (\(file.mimeType))") }

        let pdf = try await GDrive.exportPDF(id, resourceKey: resourceKey, file: file)
        try? FileManager.default.createDirectory(at: GDrive.cacheDir, withIntermediateDirectories: true)
        try? pdf.write(to: pdfURL, options: .atomic)
        try? file.modifiedTime.write(to: stampURL, atomically: true, encoding: .utf8)
        return pdf
    }

    // MARK: Replies

    static func pdfReply(_ pdf: Data) -> QLPreviewReply {
        var size = CGSize(width: 816, height: 1056)
        if let page = PDFDocument(data: pdf)?.page(at: 0) {
            size = page.bounds(for: .mediaBox).size
        }
        return QLPreviewReply(dataOfContentType: .pdf, contentSize: size) { _ in pdf }
    }

    static func message(_ title: String, detail: String, link: String? = nil) -> QLPreviewReply {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        }
        let linkHTML = link.map { "<p><a href=\"\($0)\">Open in Google Drive</a></p>" } ?? ""
        let html = """
        <!doctype html><meta charset="utf-8">
        <style>
          :root { color-scheme: light dark; }
          body { font: 14px -apple-system, sans-serif; display: flex; align-items: center;
                 justify-content: center; height: 90vh; text-align: center; margin: 0 24px; }
          h2 { font-weight: 600; } p { opacity: .75; }
        </style>
        <div><h2>\(esc(title))</h2><p>\(esc(detail))</p>\(linkHTML)</div>
        """
        return QLPreviewReply(dataOfContentType: .html, contentSize: CGSize(width: 600, height: 400)) { _ in
            Data(html.utf8)
        }
    }
}
