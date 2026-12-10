// SPDX-License-Identifier: Apache-2.0
// Local conversation history for Ask AI, stored under Application Support
// (`ask-ai-history/`). Each session lives in its own JSON file with attached
// JPEGs beside it, backed by a lightweight index for fast listing.

import Foundation
import Observation

struct AskAIHistoryFile: Codable, Equatable, Sendable {
    var id: UUID
    var filename: String
    var mimeType: String?
    var isText: Bool
    var byteCount: Int
    var storageFile: String
}

struct AskAIHistoryTurn: Codable, Equatable, Sendable {
    var id: UUID
    var question: String
    var answer: String
    var reasoning: String
    var replyStart: Int
    var wasStopped: Bool
    var error: String?
    var usage: ChatStreamUsage?
    var imageFiles: [String]
    var generatedImageFiles: [String]?
    var files: [AskAIHistoryFile]?
    var activities: [AskAIToolActivity]?
    var exchanges: [ChatMessage]?
}

struct AskAIHistorySession: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var title: String
    let createdAt: Date
    var updatedAt: Date
    var model: String
    var command: String?
    var allowThinking: Bool
    var systemPrompt: String
    var turns: [AskAIHistoryTurn]
}

struct AskAIHistorySummary: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var title: String
    var snippet: String
    let createdAt: Date
    var updatedAt: Date
    var model: String
    var command: String?
    var turnCount: Int
}

@MainActor
@Observable
final class AskAIHistoryStore {
    typealias LoadedSession = (
        session: AskAIHistorySession,
        imagesByTurn: [UUID: [AskAIImage]],
        generatedImagesByTurn: [UUID: [AskAIImage]],
        filesByTurn: [UUID: [AskAIFile]]
    )

    static let maxSessions = 100

    private(set) var summaries: [AskAIHistorySummary] = []

    @ObservationIgnored private let directory: URL

    init(directory: URL = AppConfig.appSupportURL().appendingPathComponent("ask-ai-history", isDirectory: true)) {
        self.directory = directory
        self.summaries = Self.loadIndex(in: directory)
    }

    func save(
        id: UUID,
        createdAt: Date,
        model: String,
        command: String?,
        allowThinking: Bool,
        systemPrompt: String,
        turns: [AskAIConversation.Turn],
        now: Date = Date()
    ) throws {
        guard !turns.isEmpty else { return }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        var historyTurns: [AskAIHistoryTurn] = []
        let imagesDir = imagesDirectory(for: id)
        let filesDir = filesDirectory(for: id)

        for turn in turns {
            var savedFiles: [AskAIHistoryFile] = []
            if !turn.files.isEmpty {
                try fm.createDirectory(at: filesDir, withIntermediateDirectories: true)
                for file in turn.files {
                    let storageName = "\(file.id.uuidString).dat"
                    let fileURL = filesDir.appendingPathComponent(storageName)
                    if !fm.fileExists(atPath: fileURL.path) {
                        try file.rawStorageData.write(to: fileURL, options: [.atomic])
                    }
                    savedFiles.append(AskAIHistoryFile(
                        id: file.id,
                        filename: file.filename,
                        mimeType: file.mimeType,
                        isText: file.isText,
                        byteCount: file.byteCount,
                        storageFile: storageName
                    ))
                }
            }
            historyTurns.append(AskAIHistoryTurn(
                id: turn.id,
                question: turn.question,
                answer: turn.answer,
                reasoning: turn.reasoning,
                replyStart: turn.replyStart,
                wasStopped: turn.wasStopped,
                error: turn.error,
                usage: turn.usage,
                imageFiles: try saveImages(turn.images, to: imagesDir),
                generatedImageFiles: try saveImages(turn.generatedImages, to: imagesDir),
                files: savedFiles,
                activities: turn.activities,
                exchanges: turn.exchanges
            ))
        }

        let session = AskAIHistorySession(
            id: id,
            title: Self.title(for: turns),
            createdAt: createdAt,
            updatedAt: now,
            model: model,
            command: command,
            allowThinking: allowThinking,
            systemPrompt: systemPrompt,
            turns: historyTurns
        )

        try Self.makeEncoder().encode(session).write(to: sessionURL(for: id), options: [.atomic])

        let summary = Self.makeSummary(from: session)
        summaries.removeAll { $0.id == id }
        summaries.append(summary)
        summaries.sort { $0.updatedAt > $1.updatedAt }
        try pruneOverflow()
        try writeIndex()
    }

    func loadSession(id: UUID) async throws -> LoadedSession {
        let data = try Data(contentsOf: sessionURL(for: id))
        let session = try Self.makeDecoder().decode(AskAIHistorySession.self, from: data)

        let imagesDir = imagesDirectory(for: id)
        let filesDir = filesDirectory(for: id)
        var imagesByTurn: [UUID: [AskAIImage]] = [:]
        var generatedImagesByTurn: [UUID: [AskAIImage]] = [:]
        var filesByTurn: [UUID: [AskAIFile]] = [:]
        for turn in session.turns {
            imagesByTurn[turn.id] = await loadImages(turn.imageFiles, from: imagesDir)
            generatedImagesByTurn[turn.id] = await loadImages(turn.generatedImageFiles ?? [], from: imagesDir)
            if let savedFiles = turn.files, !savedFiles.isEmpty {
                var loadedFiles: [AskAIFile] = []
                for item in savedFiles {
                    let fileURL = filesDir.appendingPathComponent(item.storageFile)
                    guard let raw = try? Data(contentsOf: fileURL),
                          let restored = AskAIFile.loadStored(
                              id: item.id,
                              filename: item.filename,
                              mimeType: item.mimeType,
                              isText: item.isText,
                              data: raw
                          )
                    else { continue }
                    loadedFiles.append(restored)
                }
                if !loadedFiles.isEmpty {
                    filesByTurn[turn.id] = loadedFiles
                }
            }
        }
        return (session, imagesByTurn, generatedImagesByTurn, filesByTurn)
    }

    private func saveImages(_ images: [AskAIImage], to imagesDir: URL) throws -> [String] {
        guard !images.isEmpty else { return [] }
        let fm = FileManager.default
        try fm.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        return try images.map { image in
            let name = "\(image.id.uuidString).jpg"
            let fileURL = imagesDir.appendingPathComponent(name)
            if !fm.fileExists(atPath: fileURL.path) {
                try image.jpegData.write(to: fileURL, options: [.atomic])
            }
            return name
        }
    }

    private func loadImages(_ filenames: [String], from imagesDir: URL) async -> [AskAIImage] {
        var loaded: [AskAIImage] = []
        for filename in filenames {
            let fileURL = imagesDir.appendingPathComponent(filename)
            guard let jpegData = try? Data(contentsOf: fileURL) else { continue }
            let stem = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
            let imageID = UUID(uuidString: stem) ?? UUID()
            if let image = await AskAIImage.load(jpegData: jpegData, id: imageID) {
                loaded.append(image)
            }
        }
        return loaded
    }

    func delete(id: UUID) throws {
        try removeFiles(of: id)
        summaries.removeAll { $0.id == id }
        try writeIndex()
    }

    func clearAll() throws {
        while let last = summaries.last {
            try removeFiles(of: last.id)
            summaries.removeLast()
        }
        try writeIndex()
    }

    // MARK: - Helpers

    private var indexURL: URL {
        directory.appendingPathComponent("index.json")
    }

    private func sessionURL(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).json")
    }

    private func imagesDirectory(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString)-images", isDirectory: true)
    }

    private func filesDirectory(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString)-files", isDirectory: true)
    }

    private func writeIndex() throws {
        try Self.makeEncoder().encode(summaries).write(to: indexURL, options: [.atomic])
    }

    private func removeFiles(of id: UUID) throws {
        let fm = FileManager.default
        for url in [sessionURL(for: id), imagesDirectory(for: id), filesDirectory(for: id)]
        where fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
    }

    private func pruneOverflow() throws {
        while summaries.count > Self.maxSessions, let oldest = summaries.last {
            try removeFiles(of: oldest.id)
            summaries.removeLast()
        }
    }

    private static func loadIndex(in directory: URL) -> [AskAIHistorySummary] {
        let indexURL = directory.appendingPathComponent("index.json")
        let decoder = makeDecoder()
        if let data = try? Data(contentsOf: indexURL),
           let indexed = try? decoder.decode([AskAIHistorySummary].self, from: data) {
            return indexed.sorted { $0.updatedAt > $1.updatedAt }
        }
        // Rebuild from valid session files if the index is missing or corrupt.
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return [] }
        var rebuilt: [AskAIHistorySummary] = []
        for file in files where file.pathExtension == "json" && file.lastPathComponent != "index.json" {
            guard let data = try? Data(contentsOf: file),
                  let session = try? decoder.decode(AskAIHistorySession.self, from: data)
            else { continue }
            rebuilt.append(makeSummary(from: session))
        }
        return rebuilt.sorted { $0.updatedAt > $1.updatedAt }
    }

    private static func title(for turns: [AskAIConversation.Turn]) -> String {
        for turn in turns {
            let candidate = compactLine(turn.question, limit: 80)
            if !candidate.isEmpty { return candidate }
        }
        for turn in turns {
            if let name = turn.files.first?.filename, !name.isEmpty {
                return compactLine(name, limit: 80)
            }
        }
        for turn in turns {
            let candidate = compactLine(turn.reply, limit: 80)
            if !candidate.isEmpty { return candidate }
        }
        return String(localized: "askai.history.untitled",
                      defaultValue: "Image question",
                      comment: "Fallback title for a saved Ask AI conversation with no text question")
    }

    private static func makeSummary(from session: AskAIHistorySession) -> AskAIHistorySummary {
        let lastReply = session.turns.last.map { compactLine(String($0.answer.dropFirst($0.replyStart)), limit: 120) } ?? ""
        let snippet = lastReply.isEmpty
            ? compactLine(session.turns.last?.question ?? "", limit: 120)
            : lastReply
        return AskAIHistorySummary(
            id: session.id,
            title: session.title,
            snippet: snippet,
            createdAt: session.createdAt,
            updatedAt: session.updatedAt,
            model: session.model,
            command: session.command,
            turnCount: session.turns.count
        )
    }

    private static func compactLine(_ text: String, limit: Int) -> String {
        let squashed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard squashed.count > limit else { return squashed }
        return String(squashed.prefix(limit - 1)) + "…"
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
