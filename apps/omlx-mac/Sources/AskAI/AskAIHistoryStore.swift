// SPDX-License-Identifier: Apache-2.0
// Local conversation history for Ask AI, stored under Application Support
// (`ask-ai-history/`). Each session lives in its own JSON file with attached
// JPEGs beside it, backed by a lightweight index for fast listing.

import Foundation
import Observation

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
        title: String?,
        model: String,
        command: String?,
        allowThinking: Bool,
        systemPrompt: String,
        turns: [AskAIConversation.Turn],
        now: Date = Date()
    ) {
        guard !turns.isEmpty else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)

        var historyTurns: [AskAIHistoryTurn] = []
        var keptImageFiles: Set<String> = []
        let imagesDir = imagesDirectory(for: id)

        for turn in turns {
            var filenames: [String] = []
            if !turn.images.isEmpty {
                try? fm.createDirectory(at: imagesDir, withIntermediateDirectories: true)
                for image in turn.images {
                    let name = "\(image.id.uuidString).jpg"
                    let fileURL = imagesDir.appendingPathComponent(name)
                    if !fm.fileExists(atPath: fileURL.path) {
                        try? image.jpegData.write(to: fileURL, options: [.atomic])
                    }
                    filenames.append(name)
                    keptImageFiles.insert(name)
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
                imageFiles: filenames
            ))
        }

        if keptImageFiles.isEmpty {
            try? fm.removeItem(at: imagesDir)
        }

        let resolvedTitle = Self.resolvedTitle(explicit: title, turns: turns)
        let session = AskAIHistorySession(
            id: id,
            title: resolvedTitle,
            createdAt: createdAt,
            updatedAt: now,
            model: model,
            command: command,
            allowThinking: allowThinking,
            systemPrompt: systemPrompt,
            turns: historyTurns
        )

        guard writeSession(session) else { return }

        let summary = Self.makeSummary(from: session)
        summaries.removeAll { $0.id == id }
        summaries.append(summary)
        summaries.sort { $0.updatedAt > $1.updatedAt }
        pruneOverflow()
        writeIndex()
    }

    func loadSession(id: UUID) async -> (session: AskAIHistorySession, imagesByTurn: [UUID: [AskAIImage]])? {
        let url = sessionURL(for: id)
        guard let data = try? Data(contentsOf: url),
              let session = try? Self.makeDecoder().decode(AskAIHistorySession.self, from: data)
        else { return nil }

        let imagesDir = imagesDirectory(for: id)
        var imagesByTurn: [UUID: [AskAIImage]] = [:]
        for turn in session.turns where !turn.imageFiles.isEmpty {
            var loaded: [AskAIImage] = []
            for filename in turn.imageFiles {
                let fileURL = imagesDir.appendingPathComponent(filename)
                guard let jpegData = try? Data(contentsOf: fileURL) else { continue }
                let stem = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
                let imageID = UUID(uuidString: stem) ?? UUID()
                if let image = await AskAIImage.load(jpegData: jpegData, id: imageID) {
                    loaded.append(image)
                }
            }
            if !loaded.isEmpty {
                imagesByTurn[turn.id] = loaded
            }
        }
        return (session, imagesByTurn)
    }

    func rename(id: UUID, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = try? Data(contentsOf: sessionURL(for: id)),
              var session = try? Self.makeDecoder().decode(AskAIHistorySession.self, from: data)
        else { return }
        session.title = trimmed
        guard writeSession(session) else { return }
        if let index = summaries.firstIndex(where: { $0.id == id }) {
            summaries[index].title = trimmed
            writeIndex()
        }
    }

    func delete(id: UUID) {
        let fm = FileManager.default
        try? fm.removeItem(at: sessionURL(for: id))
        try? fm.removeItem(at: imagesDirectory(for: id))
        summaries.removeAll { $0.id == id }
        writeIndex()
    }

    func clearAll() {
        let fm = FileManager.default
        for summary in summaries {
            try? fm.removeItem(at: sessionURL(for: summary.id))
            try? fm.removeItem(at: imagesDirectory(for: summary.id))
        }
        summaries = []
        try? fm.removeItem(at: indexURL)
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

    @discardableResult
    private func writeSession(_ session: AskAIHistorySession) -> Bool {
        guard let data = try? Self.makeEncoder().encode(session) else { return false }
        do {
            try data.write(to: sessionURL(for: session.id), options: [.atomic])
            return true
        } catch {
            return false
        }
    }

    private func writeIndex() {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? Self.makeEncoder().encode(summaries) else { return }
        try? data.write(to: indexURL, options: [.atomic])
    }

    private func pruneOverflow() {
        guard summaries.count > Self.maxSessions else { return }
        let fm = FileManager.default
        let dropped = summaries.dropFirst(Self.maxSessions)
        for summary in dropped {
            try? fm.removeItem(at: sessionURL(for: summary.id))
            try? fm.removeItem(at: imagesDirectory(for: summary.id))
        }
        summaries = Array(summaries.prefix(Self.maxSessions))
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

    private static func resolvedTitle(explicit: String?, turns: [AskAIConversation.Turn]) -> String {
        if let explicit {
            let trimmed = explicit.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        for turn in turns {
            let candidate = compactLine(turn.question, limit: 80)
            if !candidate.isEmpty { return candidate }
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
