//
//  PreviewViewController.swift
//  Quick Look preview for Google Drive for Desktop files (.gdoc, .gsheet, .gslides, .gdraw, .gform).
//
//  Quick Look extensions have no network access, so this only shows cached PDFs.
//  It asks the agent (GDriveQL --serve, started by launchd) to fetch new ones.
//

import Cocoa
import Quartz

class PreviewViewController: NSViewController, QLPreviewingController {
    private let pdfView = PDFView()
    private var link: URL?

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 816, height: 1056))
        pdfView.frame = view.bounds
        pdfView.autoresizingMask = [.width, .height]
        pdfView.autoScales = true
        pdfView.backgroundColor = .windowBackgroundColor
        view.addSubview(pdfView)
    }

    func preparePreviewOfFile(at url: URL) async throws {
        let id: String, resourceKey: String?
        do {
            (id, resourceKey) = try Self.readLocalFile(url)
        } catch {
            return showMessage("Can't read this file", detail: error.localizedDescription)
        }
        if url.pathExtension == "gform" {
            return showMessage("Google Forms can't be previewed", detail: "Google can't export Forms.",
                               link: URL(string: "https://drive.google.com/open?id=\(id)"))
        }

        let cache = Cache(id: id)
        let oldStamp = cache.stamp
        do {
            try cache.request(resourceKey: resourceKey)
        } catch {
            return showMessage("Preview failed", detail: error.localizedDescription)
        }

        if let cached = cache.pdf {
            // Show the saved copy now; replace it if the agent finds a newer version.
            show(cached)
            Task {
                if (try? await Self.waitForResult(cache, timeout: 30)) == "", cache.stamp != oldStamp, let pdf = cache.pdf {
                    show(pdf)
                }
            }
            return
        }

        switch try? await Self.waitForResult(cache, timeout: 60) {
        case "":
            if let pdf = cache.pdf { show(pdf) } else { showMessage("Preview failed", detail: "No PDF was saved.") }
        case let message?:
            showMessage("Preview failed", detail: message)
        case nil:
            showMessage("Preview failed",
                        detail: "The GDrive Preview agent did not answer. Reinstall with ./build.sh install.")
        }
    }

    /// Polls for the agent's result file. Returns nil on timeout.
    static func waitForResult(_ cache: Cache, timeout: TimeInterval) async throws -> String? {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let result = cache.result { return result }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    /// Reads the Drive file ID from the JSON stub, or from the xattr Drive for Desktop sets.
    static func readLocalFile(_ url: URL) throws -> (String, String?) {
        if let data = try? Data(contentsOf: url),
           let info = try? JSONDecoder().decode(GDocLocalInfo.self, from: data) {
            return (info.doc_id, info.resource_key)
        }
        var buf = [UInt8](repeating: 0, count: 256)
        let len = getxattr(url.path, "com.google.drivefs.item-id#S", &buf, buf.count, 0, 0)
        if len > 0 { return (String(decoding: buf[0..<len], as: UTF8.self), nil) }
        throw CocoaError(.fileReadCorruptFile)
    }

    // MARK: Views

    private func show(_ pdf: Data) {
        view.subviews.filter { $0 is NSStackView }.forEach { $0.removeFromSuperview() }
        pdfView.isHidden = false
        pdfView.document = PDFDocument(data: pdf)
    }

    private func showMessage(_ title: String, detail: String, link: URL? = nil) {
        pdfView.isHidden = true
        self.link = link
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .boldSystemFont(ofSize: 18)
        let detailLabel = NSTextField(wrappingLabelWithString: detail)
        detailLabel.alignment = .center
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.isSelectable = true
        var views: [NSView] = [titleLabel, detailLabel]
        if link != nil {
            views.append(NSButton(title: "Open in Google Drive", target: self, action: #selector(openLink)))
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -48),
        ])
    }

    @objc private func openLink() {
        if let link { NSWorkspace.shared.open(link) }
    }
}
