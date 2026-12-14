import Foundation
import FoundationModels

// MARK: - Options and results

public struct ProofreadingOptions: Sendable {
    /// Leave it to `LanguageDetector`, or pin the language the author wrote in.
    public var language: LanguageChoice
    /// Second, narrowly focused pass over the result. Slower, catches the
    /// agreement and word-order errors a model this size likes to skip.
    public var thorough: Bool
    /// Override the automatic token budget per request.
    public var maximumTokensPerChunk: Int?

    public init(
        language: LanguageChoice = .automatic,
        thorough: Bool = false,
        maximumTokensPerChunk: Int? = nil
    ) {
        self.language = language
        self.thorough = thorough
        self.maximumTokensPerChunk = maximumTokensPerChunk
    }
}

public enum ProofreadingPhase: Sendable, Equatable {
    case correcting
    case reviewing
}

public struct ProofreadingProgress: Sendable, Equatable {
    public let phase: ProofreadingPhase
    /// Zero-based index of the section that is about to be sent.
    public let finishedChunks: Int
    public let totalChunks: Int

    public init(phase: ProofreadingPhase, finishedChunks: Int, totalChunks: Int) {
        self.phase = phase
        self.finishedChunks = finishedChunks
        self.totalChunks = totalChunks
    }

    public var status: String {
        let verb = phase == .correcting ? "Correcting" : "Reviewing"
        guard totalChunks > 1 else { return "\(verb) …" }
        return "\(verb) part \(min(finishedChunks + 1, totalChunks)) of \(totalChunks) …"
    }
}

public struct ProofreadingResult: Sendable {
    public let text: String
    /// Language used for the correction. nil when it could not be determined.
    public let language: DocumentLanguage?
    public let languageWasDetected: Bool
    public let warnings: [String]
}

// MARK: - Availability

public enum ModelAvailability: Sendable, Equatable {
    case available
    case unavailable(String)

    public var message: String? {
        if case .unavailable(let message) = self { return message }
        return nil
    }
}

// MARK: - Errors

public enum KorrektorError: LocalizedError, Sendable, Equatable {
    case modelUnavailable(String)
    case emptyInput
    case emptyResponse
    case guardrailViolation
    case refusal
    case contextOverflow
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .modelUnavailable(let message):
            message
        case .emptyInput:
            "No text was given."
        case .emptyResponse:
            "The model returned an empty section. The text was left unchanged."
        case .guardrailViolation:
            "The model declined to process this text because of its safety rules. That happens with very short or unusual passages — try rephrasing that section or run it again."
        case .refusal:
            "The model declined to process this text."
        case .contextOverflow:
            "The text is too long for the model, even after splitting."
        case .failed(let message):
            "Correction failed: \(message)"
        }
    }
}

// MARK: - The proofreader

/// Corrects spelling, grammar and punctuation in German, English, French and
/// Spanish, on device, without touching anything else about the text.
///
/// This is the whole public surface: hand it a string, get a string back. All of
/// the machinery — splitting, token budgets, retries, the second pass — lives
/// behind that one call.
public struct Proofreader: Sendable {
    public let options: ProofreadingOptions
    private let clientOverride: (any ProofreadingClient)?

    public init(options: ProofreadingOptions = ProofreadingOptions()) {
        self.options = options
        self.clientOverride = nil
    }

    init(options: ProofreadingOptions = ProofreadingOptions(), client: any ProofreadingClient) {
        self.options = options
        self.clientOverride = client
    }

    public static func availability() -> ModelAvailability {
        switch SystemLanguageModel.default.availability {
        case .available:
            return .available
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible:
                return .unavailable("This Mac does not support Apple Intelligence.")
            case .appleIntelligenceNotEnabled:
                return .unavailable("Apple Intelligence is turned off. Enable it in System Settings under “Apple Intelligence & Siri”.")
            case .modelNotReady:
                return .unavailable("The language model is still loading. Try again in a few minutes.")
            @unknown default:
                return .unavailable("The language model is currently unavailable.")
            }
        }
    }

    public func proofread(
        _ text: String,
        onProgress: (@Sendable (ProofreadingProgress) -> Void)? = nil
    ) async throws -> ProofreadingResult {
        let client: any ProofreadingClient
        if let clientOverride {
            client = clientOverride
        } else {
            if let message = Proofreader.availability().message {
                throw KorrektorError.modelUnavailable(message)
            }
            client = SystemLanguageModelClient()
        }

        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw KorrektorError.emptyInput
        }

        let budget = options.maximumTokensPerChunk ?? max(400, min(3000, (client.contextSize - 800) / 2))

        let detected = LanguageDetector.detect(in: text)
        let language = options.language.language ?? detected
        var warnings: [String] = []

        if let fixed = options.language.language, let detected, detected != fixed {
            warnings.append("The text looks like \(detected.displayName), but it was corrected as \(fixed.displayName).")
        }
        if language == nil, options.language == .automatic {
            warnings.append("Language not recognised — corrected without a language hint.")
        }
        if let language, !client.supportsLocale(Locale(identifier: language.code)) {
            warnings.append("This system does not fully support \(language.displayName) for the model.")
        }

        // Whitespace around the document belongs to the author, not to the model.
        let leading = String(text.prefix(while: { $0.isWhitespace }))
        let trailing = String(String(text.reversed().prefix(while: { $0.isWhitespace }).reversed()))
        let core = String(text.dropFirst(leading.count).dropLast(trailing.count))

        var corrected = try await transform(
            core,
            instructions: Prompts.proofreading(language: language),
            phase: .correcting,
            budget: budget,
            client: client,
            onProgress: onProgress
        )
        warnings += corrected.warnings

        if options.thorough {
            let second = try await transform(
                corrected.text,
                instructions: Prompts.finalReview(language: language),
                phase: .reviewing,
                budget: budget,
                client: client,
                onProgress: onProgress
            )
            warnings += second.warnings
            corrected.text = second.text
        }

        return ProofreadingResult(
            text: leading + corrected.text + trailing,
            language: language,
            languageWasDetected: options.language == .automatic,
            warnings: warnings
        )
    }
}

// MARK: - The pipeline

extension Proofreader {

    private struct Outcome {
        var text: String
        var warnings: [String]
    }

    private struct ChunkOutcome {
        var segments: [Segment]
        var warnings: [String]
    }

    private func transform(
        _ text: String,
        instructions: String,
        phase: ProofreadingPhase,
        budget: Int,
        client: any ProofreadingClient,
        onProgress: (@Sendable (ProofreadingProgress) -> Void)?
    ) async throws -> Outcome {
        let segments = TextSplitter.segments(of: text)
        let grouped = await TextSplitter.chunks(of: segments, maxTokens: budget) { segmentText in
            await client.tokenCount(for: segmentText)
        }

        // Split oversized single-paragraph chunks into isolated one-segment
        // chunks so their internal " " or "\n" joiners are never mistaken for
        // missing paragraph breaks during rebuild.
        var chunks: [[Segment]] = []
        for chunk in grouped {
            if chunk.count == 1,
               chunk[0].body.count > 200,
               await client.tokenCount(for: chunk[0].body) > budget {
                let pieces = splitOversizedSegment(chunk[0], maxCharacters: budget * 4)
                for piece in pieces {
                    chunks.append([piece])
                }
            } else {
                chunks.append(chunk)
            }
        }

        var correctedSegments: [Segment] = []
        var warnings: [String] = []

        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            onProgress?(ProofreadingProgress(phase: phase, finishedChunks: index, totalChunks: chunks.count))
            let outcome = try await correct(
                chunk: chunk,
                instructions: instructions,
                phase: phase,
                depth: 0,
                budget: budget,
                client: client
            )
            correctedSegments += outcome.segments
            warnings += outcome.warnings
        }

        return Outcome(
            text: TextSplitter.assemble(correctedSegments),
            warnings: warnings
        )
    }

    /// Cuts a paragraph that alone exceeds the budget at sentence boundaries,
    /// preserving whether a piece ended on a single newline or a space.
    private func splitOversizedSegment(_ segment: Segment, maxCharacters: Int) -> [Segment] {
        let pieces = TextSplitter.splitLongBody(segment.body, maxCharacters: maxCharacters)
        guard pieces.count > 1 else { return [segment] }

        return pieces.enumerated().map { index, piece in
            let isLast = index == pieces.count - 1
            let separator: String
            if isLast {
                separator = segment.separator
            } else if piece.hasSuffix("\n") {
                separator = "\n"
            } else {
                separator = " "
            }
            return Segment(
                body: piece.trimmingCharacters(in: .whitespacesAndNewlines),
                separator: separator
            )
        }
    }

    private func correct(
        chunk: [Segment],
        instructions: String,
        phase: ProofreadingPhase,
        depth: Int,
        budget: Int,
        client: any ProofreadingClient
    ) async throws -> ChunkOutcome {
        try Task.checkCancellation()
        let source = TextSplitter.assemble(chunk)
        let protected = ProtectedText.protect(chunk)
        let sent = TextSplitter.assemble(protected.segments)

        do {
            let prompt = phase == .correcting
                ? Prompts.request(for: sent)
                : Prompts.reviewRequest(for: sent)
            let answer = try await client.respond(to: prompt, instructions: instructions)
            let cleaned = ResponseCleanup.clean(answer, source: sent)
            guard let response = ProtectedText.restore(cleaned, originals: protected.originals) else {
                return try await protectedTextLost(
                    chunk: chunk,
                    instructions: instructions,
                    phase: phase,
                    depth: depth,
                    budget: budget,
                    client: client
                )
            }
            return try await repair(
                response,
                of: chunk,
                source: source,
                instructions: instructions,
                phase: phase,
                depth: depth,
                budget: budget,
                client: client
            )
        } catch let error as CancellationError {
            throw error
        } catch let error as KorrektorError {
            throw error
        } catch ModelFailure.contextSizeExceeded where depth < 3 {
            if chunk.count > 1 {
                let half = chunk.count / 2
                let left = try await correct(chunk: Array(chunk[..<half]), instructions: instructions, phase: phase, depth: depth + 1, budget: budget, client: client)
                let right = try await correct(chunk: Array(chunk[half...]), instructions: instructions, phase: phase, depth: depth + 1, budget: budget, client: client)
                return ChunkOutcome(
                    segments: left.segments + right.segments,
                    warnings: left.warnings + right.warnings
                )
            }
            if let only = chunk.first, only.body.count > 200 {
                let pieces = splitOversizedSegment(only, maxCharacters: max(100, only.body.count / 2))
                if pieces.count > 1 {
                    var segments: [Segment] = []
                    var warnings: [String] = []
                    for piece in pieces {
                        let outcome = try await correct(chunk: [piece], instructions: instructions, phase: phase, depth: depth + 1, budget: budget, client: client)
                        segments += outcome.segments
                        warnings += outcome.warnings
                    }
                    return ChunkOutcome(segments: segments, warnings: warnings)
                }
            }
            throw KorrektorError.contextOverflow
        } catch ModelFailure.contextSizeExceeded {
            throw KorrektorError.contextOverflow
        } catch ModelFailure.mapped(let mapped) {
            throw mapped
        } catch {
            throw KorrektorError.failed(error.localizedDescription)
        }
    }

    /// The model dropped or mangled a protected token, so its answer cannot be
    /// put back together safely. Several paragraphs are retried one by one; a
    /// single paragraph is kept as the author wrote it rather than guessed at.
    private func protectedTextLost(
        chunk: [Segment],
        instructions: String,
        phase: ProofreadingPhase,
        depth: Int,
        budget: Int,
        client: any ProofreadingClient
    ) async throws -> ChunkOutcome {
        guard chunk.count > 1, depth < 3 else {
            return ChunkOutcome(
                segments: chunk,
                warnings: ["A paragraph was left unchanged because the model altered a protected URL, e-mail address or code span."]
            )
        }

        var segments: [Segment] = []
        var warnings: [String] = []
        for segment in chunk {
            let outcome = try await correct(
                chunk: [segment],
                instructions: instructions,
                phase: phase,
                depth: depth + 1,
                budget: budget,
                client: client
            )
            segments += outcome.segments
            warnings += outcome.warnings
        }
        return ChunkOutcome(segments: segments, warnings: warnings)
    }

    private func repair(
        _ response: String,
        of chunk: [Segment],
        source: String,
        instructions: String,
        phase: ProofreadingPhase,
        depth: Int,
        budget: Int,
        client: any ProofreadingClient
    ) async throws -> ChunkOutcome {
        let trimmed = response.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceTrimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty, !sourceTrimmed.isEmpty {
            throw KorrektorError.emptyResponse
        }

        var warnings: [String] = []
        if sourceTrimmed.count > 80, trimmed.count < Int(Double(sourceTrimmed.count) * 0.6) {
            warnings.append("One section got much shorter (\(sourceTrimmed.count) → \(trimmed.count) characters).")
        }
        if sourceTrimmed.count > 80, trimmed.count > Int(Double(sourceTrimmed.count) * 1.4) {
            warnings.append("One section got much longer (\(sourceTrimmed.count) → \(trimmed.count) characters) — check it for added text.")
        }

        if let rebuilt = TextSplitter.rebuild(from: response, using: chunk) {
            return ChunkOutcome(segments: rebuilt, warnings: warnings)
        }

        // The model reshaped the paragraphs. Correct them one by one so no
        // paragraph can be silently merged into another.
        guard chunk.count > 1, depth < 3 else {
            let body = trimmed.isEmpty ? sourceTrimmed : trimmed
            return ChunkOutcome(
                segments: [Segment(body: body, separator: chunk.last?.separator ?? "")],
                warnings: warnings
            )
        }

        var segments: [Segment] = []
        for segment in chunk {
            let outcome = try await correct(
                chunk: [segment],
                instructions: instructions,
                phase: phase,
                depth: depth + 1,
                budget: budget,
                client: client
            )
            segments += outcome.segments
            warnings += outcome.warnings
        }
        warnings.append("Paragraphs were corrected one by one because the model changed the paragraph structure.")
        return ChunkOutcome(segments: segments, warnings: warnings)
    }
}

// MARK: - Model client

protocol ProofreadingClient: Sendable {
    var contextSize: Int { get }
    func supportsLocale(_ locale: Locale) -> Bool
    func tokenCount(for text: String) async -> Int
    func respond(to prompt: String, instructions: String) async throws -> String
}

enum ModelFailure: Error {
    case contextSizeExceeded
    case mapped(KorrektorError)
}

private struct SystemLanguageModelClient: ProofreadingClient {
    let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)

    var contextSize: Int { model.contextSize }

    func supportsLocale(_ locale: Locale) -> Bool {
        SystemLanguageModel.default.supportsLocale(locale)
    }

    func tokenCount(for text: String) async -> Int {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return 0 }
        if let exact = try? await model.tokenCount(for: text) {
            return exact
        }
        return max(1, text.count / 4)
    }

    func respond(to prompt: String, instructions: String) async throws -> String {
        do {
            let session = LanguageModelSession(model: model, instructions: instructions)
            return try await session.respond(to: prompt).content
        } catch let error as CancellationError {
            throw error
        } catch let error as KorrektorError {
            throw ModelFailure.mapped(error)
        } catch let languageModelError as LanguageModelError {
            if case .contextSizeExceeded = languageModelError {
                throw ModelFailure.contextSizeExceeded
            }
            throw ModelFailure.mapped(Self.map(languageModelError))
        } catch {
            if let localized = error as? LocalizedError, let description = localized.errorDescription {
                throw ModelFailure.mapped(.failed(description))
            }
            throw ModelFailure.mapped(.failed(error.localizedDescription))
        }
    }

    private static func map(_ languageModelError: LanguageModelError) -> KorrektorError {
        switch languageModelError {
        case .contextSizeExceeded:
            return .contextOverflow
        case .guardrailViolation:
            return .guardrailViolation
        case .refusal:
            return .refusal
        case .timeout:
            return .failed("The model timed out.")
        case .rateLimited:
            return .failed("The model is busy. Wait a moment and try again.")
        case .unsupportedLanguageOrLocale:
            return .failed("This device does not support the language of the text.")
        default:
            return .failed(languageModelError.localizedDescription)
        }
    }
}
