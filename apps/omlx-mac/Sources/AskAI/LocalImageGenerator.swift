// SPDX-License-Identifier: Apache-2.0
// Local image generation with the `mflux` command line tools. Each image runs
// in its own process, so its GPU memory is free again when the process ends.

import Foundation
import os

enum AskAIImageGenModel: String, Codable, Equatable, Sendable, CaseIterable {
    case flux2Klein4B = "flux2-klein-4b"
    case zImageTurbo = "z-image-turbo"

    var executableName: String {
        switch self {
        case .flux2Klein4B: "mflux-generate-flux2"
        case .zImageTurbo: "mflux-generate-z-image-turbo"
        }
    }

    var steps: Int {
        switch self {
        case .flux2Klein4B: 4
        case .zImageTurbo: 9
        }
    }

    /// Weights that mflux downloads from Hugging Face before the first image.
    var downloadGB: Int {
        switch self {
        case .flux2Klein4B: 16
        case .zImageTurbo: 33
        }
    }

    var displayName: String {
        switch self {
        case .flux2Klein4B:
            String(localized: "askai.image_gen.model.flux2_klein",
                   defaultValue: "FLUX.2 Klein 4B (Fast)",
                   comment: "Image generation model option: FLUX.2 Klein 4B")
        case .zImageTurbo:
            String(localized: "askai.image_gen.model.z_image_turbo",
                   defaultValue: "Z-Image Turbo",
                   comment: "Image generation model option: Z-Image Turbo")
        }
    }
}

struct AskAIImageGenConfig: Equatable, Sendable {
    var model = AskAIImageGenModel.flux2Klein4B
    var quantize = 4

    static let supportedQuantizations = [4, 8]
}

enum LocalImageGeneratorError: LocalizedError, Equatable {
    case emptyPrompt
    case notInstalled(executable: String)
    case processFailed(status: Int32, detail: String)
    case missingOutput
    case encoding

    var errorDescription: String? {
        switch self {
        case .emptyPrompt:
            return "The image prompt was empty."
        case .notInstalled(let executable):
            return "\(executable) is not installed. Run `uv tool install mflux` in Terminal to enable local image generation."
        case let .processFailed(status, detail):
            return detail.isEmpty ? "Image generation exited with status \(status)." : detail
        case .missingOutput:
            return "Image generation finished without writing an image file."
        case .encoding:
            return "The generated image could not be decoded."
        }
    }
}

enum LocalImageGenerator {
    /// Standard locations checked because GUI macOS apps do not inherit shell PATH.
    static var defaultSearchDirectories: [String] {
        var dirs = [
            (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin"),
            "/opt/homebrew/bin",
            "/usr/local/bin",
        ]
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for entry in pathEnv.split(separator: ":").map(String.init) where !entry.isEmpty && !dirs.contains(entry) {
                dirs.append(entry)
            }
        }
        return dirs
    }

    static func executableURL(for model: AskAIImageGenModel,
                              searchDirectories: [String] = defaultSearchDirectories) -> URL? {
        let fm = FileManager.default
        for dir in searchDirectories {
            let candidate = (dir as NSString).appendingPathComponent(model.executableName)
            if fm.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        return nil
    }

    static func installedModels() -> Set<AskAIImageGenModel> {
        Set(AskAIImageGenModel.allCases.filter { executableURL(for: $0) != nil })
    }

    /// mflux needs multiples of 16.
    static func dimensions(for aspectRatio: String?) -> (width: Int, height: Int) {
        let key = (aspectRatio ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch key {
        case "16:9", "landscape", "wide":
            return (1280, 720)
        case "9:16", "portrait", "vertical":
            return (720, 1280)
        case "4:3":
            return (1024, 768)
        case "3:4":
            return (768, 1024)
        default:
            return (1024, 1024)
        }
    }

    static func arguments(prompt: String, aspectRatio: String?, config: AskAIImageGenConfig,
                          outputPath: String) -> [String] {
        let size = dimensions(for: aspectRatio)
        return [
            "--model", config.model.rawValue,
            "--prompt", prompt,
            "--steps", String(config.model.steps),
            "--quantize", String(config.quantize),
            "--width", String(size.width),
            "--height", String(size.height),
            "--no-exif",
            "--low-ram",
            "--output", outputPath,
        ]
    }

    static func generate(prompt: String, aspectRatio: String?, config: AskAIImageGenConfig,
                         searchDirectories: [String] = defaultSearchDirectories) async throws -> AskAIImage {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LocalImageGeneratorError.emptyPrompt }
        guard let executable = executableURL(for: config.model, searchDirectories: searchDirectories) else {
            throw LocalImageGeneratorError.notInstalled(executable: config.model.executableName)
        }

        let fm = FileManager.default
        let directory = fm.temporaryDirectory
            .appendingPathComponent("omlx-mflux-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        let output = directory.appendingPathComponent("image.png")
        let log = directory.appendingPathComponent("stderr.log")
        try Data().write(to: log)

        let status = try await run(
            executable, errorLog: log,
            arguments: arguments(prompt: trimmed, aspectRatio: aspectRatio, config: config, outputPath: output.path)
        )
        try Task.checkCancellation()
        guard status == 0 else {
            let detail = lastLine(String(decoding: try Data(contentsOf: log), as: UTF8.self))
            throw LocalImageGeneratorError.processFailed(status: status, detail: detail)
        }
        guard fm.fileExists(atPath: output.path) else {
            throw LocalImageGeneratorError.missingOutput
        }
        guard let image = await AskAIImage.make(from: .file(output)) else {
            throw LocalImageGeneratorError.encoding
        }
        return image
    }

    /// Returns the exit status. Cancelling the task terminates the process.
    private static func run(_ executable: URL, errorLog: URL, arguments: [String]) async throws -> Int32 {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = try FileHandle(forWritingTo: errorLog)

        // Launch and cancellation share the lock, so a cancelled task never
        // leaves a process behind.
        let isCancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                do {
                    try isCancelled.withLock { cancelled in
                        if cancelled { throw CancellationError() }
                        try process.run()
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            isCancelled.withLock { cancelled in
                cancelled = true
                if process.isRunning { process.terminate() }
            }
        }
    }

    private static func lastLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline)
            .last { !$0.allSatisfy(\.isWhitespace) }
        return String((line ?? "").prefix(300))
    }
}
