// SPDX-License-Identifier: Apache-2.0
// Document and text/code file attachments for the Ask AI bar.
// PDF, DOCX, and PPTX files are sent as OpenAI `file` content parts for
// oMLX's built-in MarkItDown converter; plain-text, code, CSV, and JSON files
// are read locally as UTF-8 text.

import AppKit
import Foundation
import UniformTypeIdentifiers

struct AskAIFile: Identifiable, Equatable, Sendable {
    enum Payload: Equatable, Sendable {
        case document(mimeType: String, data: Data)
        case text(String)
    }

    enum LoadResult: Equatable, Sendable {
        case loaded(AskAIFile)
        case tooLarge(filename: String, limitMB: Int)
        case unsupported(filename: String)
        case unreadable(filename: String)
    }

    static let maxCount = 5
    static let maxDocumentBytes = 25 * 1024 * 1024
    static let maxTextBytes = 2 * 1024 * 1024

    let id: UUID
    let filename: String
    let byteCount: Int
    let payload: Payload

    init(id: UUID = UUID(), filename: String, byteCount: Int, payload: Payload) {
        self.id = id
        self.filename = filename
        self.byteCount = byteCount
        self.payload = payload
    }

    var chatFilePart: ChatFilePart {
        switch payload {
        case let .document(mimeType, data):
            .document(filename: filename, dataURL: "data:\(mimeType);base64,\(data.base64EncodedString())")
        case .text(let content):
            .text("## Attached file: \(filename)\n\n\(content)")
        }
    }

    var rawStorageData: Data {
        switch payload {
        case .document(_, let data): data
        case .text(let content): Data(content.utf8)
        }
    }

    var mimeType: String? {
        if case .document(let mime, _) = payload { return mime }
        return nil
    }

    var isText: Bool {
        if case .text = payload { return true }
        return false
    }

    var symbolName: String {
        switch Self.extension(of: filename) {
        case "pdf": "doc.richtext"
        case "docx": "doc.text"
        case "pptx": "doc.on.doc"
        case "csv", "tsv": "tablecells"
        case "json", "jsonl", "ndjson", "yaml", "yml", "toml", "xml": "curlybraces"
        case let ext where Self.codeExtensions.contains(ext): "chevron.left.forwardslash.chevron.right"
        default: "doc.plaintext"
        }
    }

    private static let documentMimeTypes: [String: String] = [
        "pdf": "application/pdf",
        "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    ]

    private static let textExtensions: Set<String> = [
        "txt", "md", "markdown", "rst", "org", "tex",
        "csv", "tsv", "json", "jsonl", "ndjson", "yaml", "yml", "toml", "xml",
        "html", "htm", "css", "scss", "less", "svg",
        "log", "ini", "cfg", "conf", "env", "properties", "diff", "patch",
    ]

    private static let codeExtensions: Set<String> = [
        "swift", "py", "js", "mjs", "cjs", "ts", "tsx", "jsx",
        "rs", "go", "c", "h", "cc", "cpp", "cxx", "hpp", "m", "mm",
        "java", "kt", "kts", "rb", "php", "sh", "bash", "zsh", "fish",
        "sql", "graphql", "proto", "r", "lua", "pl", "scala", "zig", "cmake", "gradle",
    ]

    private static let excludedTextExtensions: Set<String> = [
        "rtf", "rtfd", "plist", "xls", "xlsx", "doc", "ppt",
    ]

    private static let textContentTypes: [UTType] = [
        .plainText, .sourceCode, .json, .commaSeparatedText, .yaml, .xml,
    ]

    /// Content types offered by the file picker. Extensions are listed too,
    /// because macOS knows many of them as no text type or as another format.
    static var openPanelContentTypes: [UTType] {
        let extensions = textExtensions.union(codeExtensions).union(documentMimeTypes.keys)
        return [.image] + textContentTypes + extensions.compactMap { UTType(filenameExtension: $0) }
    }

    /// SVG counts as text: ImageIO cannot decode it.
    static func isImageURL(_ url: URL) -> Bool {
        guard url.isFileURL,
              let values = try? url.resourceValues(forKeys: [.contentTypeKey, .isDirectoryKey]),
              values.isDirectory != true
        else { return false }
        guard let type = values.contentType ?? UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .image) && !type.conforms(to: .svg)
    }

    static func isSupportedFileURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        if let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory, isDir {
            return false
        }
        let ext = Self.extension(of: url.lastPathComponent)
        if documentMimeTypes[ext] != nil { return true }
        if excludedTextExtensions.contains(ext) { return false }
        if textExtensions.contains(ext) || codeExtensions.contains(ext) { return true }
        if let type = UTType(filenameExtension: ext) {
            return textContentTypes.contains(where: type.conforms(to:))
        }
        return false
    }

    /// File URLs on a pasteboard split into images and supported non-image files.
    static func fileURLs(on pasteboard: NSPasteboard) -> (images: [URL], files: [URL]) {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL],
              !urls.isEmpty
        else { return ([], []) }
        var images: [URL] = []
        var files: [URL] = []
        for url in urls {
            if isImageURL(url) {
                images.append(url)
            } else if isSupportedFileURL(url) {
                files.append(url)
            }
        }
        return (images, files)
    }

    static func canAttach(pasteboard: NSPasteboard) -> Bool {
        let urls = fileURLs(on: pasteboard)
        if !urls.images.isEmpty || !urls.files.isEmpty { return true }
        return !AskAIImage.sources(on: pasteboard).isEmpty
    }

    static func load(from url: URL) async -> LoadResult {
        await Task.detached(priority: .userInitiated) {
            loadSync(from: url)
        }.value
    }

    static func loadStored(id: UUID, filename: String, mimeType: String?, isText: Bool, data: Data) -> AskAIFile? {
        if isText {
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            return AskAIFile(id: id, filename: filename, byteCount: data.count, payload: .text(text))
        }
        let resolvedMime = mimeType ?? documentMimeTypes[Self.extension(of: filename)] ?? "application/octet-stream"
        return AskAIFile(id: id, filename: filename, byteCount: data.count,
                         payload: .document(mimeType: resolvedMime, data: data))
    }

    private static func loadSync(from url: URL) -> LoadResult {
        let filename = url.lastPathComponent
        let ext = Self.extension(of: filename)
        guard isSupportedFileURL(url) else {
            return .unsupported(filename: filename)
        }
        let isDocument = documentMimeTypes[ext] != nil
        let limit = isDocument ? maxDocumentBytes : maxTextBytes
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > limit {
            return .tooLarge(filename: filename, limitMB: max(1, limit / (1024 * 1024)))
        }
        guard let data = try? Data(contentsOf: url) else {
            return .unreadable(filename: filename)
        }
        if data.count > limit {
            return .tooLarge(filename: filename, limitMB: max(1, limit / (1024 * 1024)))
        }
        if let mimeType = documentMimeTypes[ext] {
            return .loaded(AskAIFile(filename: filename, byteCount: data.count,
                                     payload: .document(mimeType: mimeType, data: data)))
        }
        // Reject binary data misnamed with a text extension.
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) else {
            return .unreadable(filename: filename)
        }
        return .loaded(AskAIFile(filename: filename, byteCount: data.count, payload: .text(text)))
    }

    private static func `extension`(of filename: String) -> String {
        URL(fileURLWithPath: filename).pathExtension.lowercased()
    }
}
