import AppKit
import Foundation
import Testing
@testable import KorrektorCore

// MARK: - Splitting

@Suite("TextSplitter")
struct TextSplitterTests {

    @Test("Round trip keeps the document byte for byte")
    func roundTrip() {
        let documents = [
            "Ein Absatz.",
            "Erster Absatz.\n\nZweiter Absatz.",
            "Hallo Herr Müller,\n\n\nbitte prüfen.\n\nViele Grüße\nLeo\n",
            "  führende Leerzeichen\n\nund eine Leerzeile am Ende\n\n",
            "Nur\nZeilen\nohne\nLeerzeile\n",
            "\n\n",
        ]

        for document in documents {
            #expect(TextSplitter.assemble(TextSplitter.segments(of: document)) == document)
        }
    }

    @Test("Blank lines separate paragraphs, single newlines do not")
    func paragraphBoundaries() {
        let segments = TextSplitter.segments(of: "A\nB\n\nC")
        #expect(segments.count == 2)
        #expect(segments[0].body == "A\nB")
        #expect(segments[0].separator == "\n\n")
        #expect(segments[1].body == "C")
    }

    @Test("Rebuild keeps the original separators")
    func rebuildUsesOriginalSeparators() {
        let originals = TextSplitter.segments(of: "Eins.\n\nZwei.\n\nDrei.")
        let rebuilt = TextSplitter.rebuild(from: "Eins!\n\nZwei!\n\nDrei!", using: originals)
        #expect(rebuilt != nil)
        #expect(TextSplitter.assemble(rebuilt!) == "Eins!\n\nZwei!\n\nDrei!")
    }

    @Test("A different paragraph count is reported instead of guessed")
    func rebuildDetectsReshaping() {
        let originals = TextSplitter.segments(of: "Eins.\n\nZwei.")
        #expect(TextSplitter.rebuild(from: "Eins. Zwei.", using: originals) == nil)
    }

    @Test("Chunks respect the token budget and keep the order")
    func chunking() async {
        let text = (1...6).map { "Absatz Nummer \($0) mit etwas Text darin." }.joined(separator: "\n\n")
        let segments = TextSplitter.segments(of: text)
        let chunks = await TextSplitter.chunks(of: segments, maxTokens: 20) { _ in 8 }

        #expect(chunks.count > 1)
        #expect(chunks.flatMap { $0 } == segments)
        for chunk in chunks {
            #expect(chunk.count <= 3)
        }
    }

    @Test("A single paragraph becomes one chunk even when it is too big")
    func oversizedParagraphStaysWhole() async {
        let segments = TextSplitter.segments(of: "Ein sehr langer Absatz.")
        let chunks = await TextSplitter.chunks(of: segments, maxTokens: 5) { _ in 100 }
        #expect(chunks.count == 1)
    }

    @Test("Long paragraphs are cut at sentence boundaries")
    func splitLongBody() {
        let body = String(repeating: "Das ist ein Satz. ", count: 40)
        let pieces = TextSplitter.splitLongBody(body, maxCharacters: 120)

        #expect(pieces.count > 1)
        for piece in pieces {
            #expect(piece.count <= 120)
        }
        #expect(pieces.joined(separator: " ").contains("Das ist ein Satz."))
    }

    @Test("Short paragraphs are left alone")
    func shortBodyUntouched() {
        #expect(TextSplitter.splitLongBody("Kurz.", maxCharacters: 100) == ["Kurz."])
    }
}

// MARK: - Diff

@Suite("Diff")
struct DiffTests {

    @Test("Identical texts produce no changes")
    func identical() {
        #expect(Diff.changeCount(original: "Alles gut.", corrected: "Alles gut.") == 0)
    }

    @Test("A replaced word counts as one change")
    func replacement() {
        let original = "Ich habe kein Zeit."
        let corrected = "Ich habe keine Zeit."
        #expect(Diff.changeCount(original: original, corrected: corrected) == 2)

        let plain = Diff.render(original: original, corrected: corrected, color: false)
        #expect(plain.contains("[-kein-]"))
        #expect(plain.contains("{+keine+}"))
    }

    @Test("Changes keep the surrounding text intact")
    func keepsSurroundings() {
        let unlimited = Diff.changes(original: "a b c", corrected: "a b c")
        #expect(unlimited.allSatisfy { $0.kind == .unchanged })
        #expect(unlimited.map(\.text).joined() == "a b c")
    }

    @Test("A replaced word is rendered with a separator")
    func displaySeparator() {
        let rendered = Diff.render(original: "Ich habe kein Zeit.", corrected: "Ich habe keine Zeit.", color: false)
        #expect(rendered.contains("[-kein-] {+keine+}"))
    }

    @Test("Insertions and removals at the edges are handled")
    func edges() {
        #expect(Diff.changeCount(original: "Text", corrected: "Ein Text") == 1)
        #expect(Diff.changeCount(original: "Ein Text", corrected: "Text") == 1)
    }
}

// MARK: - Language

@Suite("Language")
struct LanguageTests {

    @Test("Language codes are parsed generously")
    func parsing() {
        #expect(LanguageChoice(code: "auto") == .automatic)
        #expect(LanguageChoice(code: "DE") == .fixed(.german))
        #expect(LanguageChoice(code: "de-AT") == .fixed(.german))
        #expect(LanguageChoice(code: "francais") == .fixed(.french))
        #expect(LanguageChoice(code: "Français") == .fixed(.french))
        #expect(LanguageChoice(code: "es-MX") == .fixed(.spanish))
        #expect(LanguageChoice(code: "italiano") == nil)
    }

    @Test("Detection recognises the four supported languages")
    func detection() {
        #expect(LanguageDetector.detect(in: "Ich gehe heute mit meinem Hund in den Park und danach noch einkaufen.") == .german)
        #expect(LanguageDetector.detect(in: "I am going to the park with my dog this afternoon and then shopping.") == .english)
        #expect(LanguageDetector.detect(in: "Je vais au parc avec mon chien cet après-midi et ensuite faire les courses.") == .french)
        #expect(LanguageDetector.detect(in: "Voy al parque con mi perro esta tarde y después a comprar la cena para todos.") == .spanish)
    }
}

// MARK: - Model

@Suite("Proofreader", .enabled(if: ProcessInfo.processInfo.environment["KORREKTOR_LIVE"] == "1"))
struct LiveProofreaderTests {

    @Test("German text is corrected on device")
    func german() async throws {
        let result = try await Proofreader().proofread("Ich habe kein Zeit und das ist nicht gut so.")
        #expect(result.text.contains("keine Zeit"))
    }
}

// MARK: - Hotkey

@Suite("Hotkey")
struct HotkeyTests {

    @Test("Display string follows Apple's modifier order")
    func displayString() {
        let hotkey = Hotkey(keyCode: 40, modifiers: [.command, .shift, .option, .control], label: "K")
        #expect(hotkey.displayString == "⌃⌥⇧⌘K")

        #expect(Hotkey(keyCode: 40, modifiers: [.command, .option], label: "K").displayString == "⌥⌘K")
        #expect(Hotkey.default.displayString == "⌃⌥⌘K")
    }

    @Test("A shortcut needs a modifier that does not swallow plain typing")
    func validity() {
        #expect(Hotkey.default.isValid)
        #expect(!Hotkey(keyCode: 40, modifiers: [], label: "K").isValid)
        #expect(!Hotkey(keyCode: 40, modifiers: [.shift], label: "K").isValid)
        #expect(Hotkey(keyCode: 40, modifiers: [.control], label: "K").isValid)
    }

    @Test("Labels for keys without a printable character")
    func labels() {
        #expect(Hotkey.label(forKeyCode: 40, characters: "k") == "K")
        #expect(Hotkey.label(forKeyCode: 122, characters: nil) == "F1")
        #expect(Hotkey.label(forKeyCode: 126, characters: "\u{F700}") == "↑")
        #expect(Hotkey.label(forKeyCode: 49, characters: " ") == "Space")
    }

    @Test("Shortcuts survive a round trip through storage")
    func persistence() {
        let original = Hotkey(keyCode: 97, modifiers: [.control, .shift], label: "F6")
        guard let stored = original.defaultsValue else {
            Issue.record("could not encode")
            return
        }
        #expect(Hotkey(defaultsValue: stored) == original)
        #expect(Hotkey(defaultsValue: nil) == nil)
        #expect(Hotkey(defaultsValue: "not json") == nil)
    }

    @Test("Recording maps modifier flags to the model")
    func recording() {
        let hotkey = Hotkey(modifierFlags: [.command, .option], keyCode: 40, characters: "k")
        #expect(hotkey.modifiers == [.command, .option])
        #expect(hotkey.label == "K")
        #expect(hotkey.displayString == "⌥⌘K")
    }
}

@Suite("HotkeyCapture")
struct HotkeyCaptureTests {

    private func keyDown(_ characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        )!
    }

    @Test("A recorded combination becomes a hotkey")
    func records() {
        let hotkey = HotkeyCapture.hotkey(from: keyDown("j", keyCode: 38, modifiers: [.control, .option]))
        #expect(hotkey?.keyCode == 38)
        #expect(hotkey?.modifiers == [.control, .option])
        #expect(hotkey?.displayString == "⌃⌥J")
    }

    @Test("Keys that would swallow ordinary typing are rejected")
    func rejects() {
        #expect(HotkeyCapture.hotkey(from: keyDown("j", keyCode: 38, modifiers: [])) == nil)
        #expect(HotkeyCapture.hotkey(from: keyDown("j", keyCode: 38, modifiers: [.shift])) == nil)
    }

    @Test("Escape is the cancel key")
    func cancelKey() {
        #expect(HotkeyCapture.cancelKeyCode == 53)
        #expect(HotkeyCapture.hotkey(from: keyDown("\u{1B}", keyCode: 53, modifiers: [])) == nil)
    }
}

@Suite("HotkeyRecordingSession")
struct HotkeyRecordingSessionTests {

    private func keyDown(_ characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        )!
    }

    @Test("A valid press hands the combination on — exactly once")
    func appliesCapture() {
        var received: [Hotkey] = []
        let session = HotkeyRecordingSession { received.append($0) }

        let captured = session.handle(keyDown("j", keyCode: 38, modifiers: [.control, .option]))

        #expect(captured?.displayString == "⌃⌥J")
        #expect(received.map(\.displayString) == ["⌃⌥J"])
        #expect(!session.isActive)

        // A second press must not fire again.
        session.handle(keyDown("k", keyCode: 40, modifiers: [.control]))
        #expect(received.count == 1)
    }

    @Test("A rejected press keeps the session listening")
    func keepsListening() {
        var received: [Hotkey] = []
        let session = HotkeyRecordingSession { received.append($0) }

        #expect(session.handle(keyDown("j", keyCode: 38, modifiers: [])) == nil)
        #expect(session.isActive)
        #expect(received.isEmpty)

        #expect(session.handle(keyDown("j", keyCode: 38, modifiers: [.command]))?.displayString == "⌘J")
        #expect(received.count == 1)
    }

    @Test("Escape cancels without capturing")
    func cancels() {
        var received: [Hotkey] = []
        let session = HotkeyRecordingSession { received.append($0) }

        session.handle(keyDown("\u{1B}", keyCode: 53, modifiers: []))
        #expect(received.isEmpty)
        #expect(!session.isActive)
    }
}

// MARK: - Clipboard

@Suite("Clipboard")
struct ClipboardTests {

    @Test("Snapshot copies multi-type pasteboard items into independent instances")
    func snapshotCopiesMultiTypeItems() {
        let item = NSPasteboardItem()
        item.setString("Original text", forType: .string)
        item.setData(Data("<b>Original</b>".utf8), forType: .html)

        let copied = Clipboard.copyItems([item])
        #expect(copied.count == 1)
        #expect(copied[0] !== item)
        #expect(copied[0].string(forType: .string) == "Original text")
        #expect(copied[0].data(forType: .html) == Data("<b>Original</b>".utf8))
    }

    @Test("Snapshot skips empty pasteboard items")
    func snapshotSkipsEmptyItems() {
        let empty = NSPasteboardItem()
        let copied = Clipboard.copyItems([empty])
        #expect(copied.isEmpty)
    }
}

// MARK: - Proofreader Pipeline

private actor MockProofreadingClient: ProofreadingClient {
    let contextSize = 8192
    private(set) var requests: [String] = []
    private let handler: @Sendable (String, String, Int) throws -> String

    init(handler: @escaping @Sendable (String, String, Int) throws -> String) {
        self.handler = handler
    }

    nonisolated func supportsLocale(_ locale: Locale) -> Bool { true }

    func tokenCount(for text: String) async -> Int {
        max(1, text.count / 4)
    }

    func respond(to prompt: String, instructions: String) async throws -> String {
        let index = requests.count
        requests.append(prompt)
        return try handler(prompt, instructions, index)
    }
}

private func extractBody(from prompt: String) -> String {
    guard let start = prompt.range(of: "<<<\n"),
          let end = prompt.range(of: "\n>>>", range: start.upperBound..<prompt.endIndex) else {
        return prompt
    }
    return String(prompt[start.upperBound..<end.lowerBound])
}

@Suite("ProofreaderPipeline")
struct ProofreaderPipelineTests {

    @Test("Oversized paragraph pieces stay isolated and do not trigger paragraph fallback")
    func oversizedParagraphDoesNotTriggerFallback() async throws {
        let sentence = "Das ist ein ziemlich langer Beispielsatz mit genug Wörtern. "
        let longParagraph = String(repeating: sentence, count: 16)
        let input = "Kurz davor.\n\n\(longParagraph)\n\nKurz danach."

        let client = MockProofreadingClient { prompt, _, _ in
            extractBody(from: prompt).replacingOccurrences(of: "Beispielsatz", with: "Mustersatz")
        }
        let proofreader = Proofreader(
            options: ProofreadingOptions(language: .fixed(.german), maximumTokensPerChunk: 100),
            client: client
        )

        let result = try await proofreader.proofread(input)
        #expect(result.text.contains("Mustersatz"))
        #expect(!result.warnings.contains { $0.contains("paragraph structure") })
        #expect(result.text.hasPrefix("Kurz davor.\n\n"))
        #expect(result.text.hasSuffix("\n\nKurz danach."))
    }

    @Test("Context overflow on a multi-paragraph chunk halves and succeeds")
    func contextOverflowHalvesChunk() async throws {
        let input = "Erster Absatz.\n\nZweiter Absatz."
        let client = MockProofreadingClient { prompt, _, _ in
            let body = extractBody(from: prompt)
            if body.contains("Erster") && body.contains("Zweiter") {
                throw ModelFailure.contextSizeExceeded
            }
            return body.replacingOccurrences(of: "Absatz", with: "Satz")
        }
        let proofreader = Proofreader(
            options: ProofreadingOptions(language: .fixed(.german), maximumTokensPerChunk: 500),
            client: client
        )

        let result = try await proofreader.proofread(input)
        #expect(result.text == "Erster Satz.\n\nZweiter Satz.")
        #expect(await client.requests.count == 3)
    }

    @Test("Context overflow on a single oversized paragraph splits by sentence and succeeds")
    func contextOverflowSplitsSingleParagraph() async throws {
        let longParagraph = String(repeating: "Das ist ein Satz zum Testen. ", count: 12)
        let client = MockProofreadingClient { prompt, _, _ in
            let body = extractBody(from: prompt)
            if body.count > 220 {
                throw ModelFailure.contextSizeExceeded
            }
            return body.replacingOccurrences(of: "Testen", with: "Prüfen")
        }
        let proofreader = Proofreader(
            options: ProofreadingOptions(language: .fixed(.german), maximumTokensPerChunk: 500),
            client: client
        )

        let result = try await proofreader.proofread(longParagraph)
        #expect(result.text.contains("Prüfen"))
        #expect(!result.text.contains("Testen"))
    }

    @Test("Reshaped paragraphs fall back to paragraph-by-paragraph correction")
    func reshapedParagraphsFallback() async throws {
        let input = "Eins.\n\nZwei."
        let client = MockProofreadingClient { prompt, _, _ in
            let body = extractBody(from: prompt)
            if body.contains("Eins.") && body.contains("Zwei.") {
                return "Eins! Zwei!"
            }
            return body.replacingOccurrences(of: ".", with: "!")
        }
        let proofreader = Proofreader(
            options: ProofreadingOptions(language: .fixed(.german), maximumTokensPerChunk: 500),
            client: client
        )

        let result = try await proofreader.proofread(input)
        #expect(result.text == "Eins!\n\nZwei!")
        #expect(result.warnings.contains { $0.contains("paragraph structure") })
    }

    @Test("Empty model output throws emptyResponse")
    func emptyResponseThrows() async {
        let client = MockProofreadingClient { _, _, _ in "   \n  " }
        let proofreader = Proofreader(
            options: ProofreadingOptions(language: .fixed(.german)),
            client: client
        )

        await #expect(throws: KorrektorError.emptyResponse) {
            try await proofreader.proofread("Hallo Welt.")
        }
    }

    @Test("Cancelling during a request stops the run with CancellationError")
    func cancellationStopsPipeline() async throws {
        let input = (1...5).map { "Absatz \($0) mit etwas Text." }.joined(separator: "\n\n")
        let client = SlowProofreadingClient()
        let proofreader = Proofreader(
            options: ProofreadingOptions(language: .fixed(.german), maximumTokensPerChunk: 10),
            client: client
        )

        let task = Task { try await proofreader.proofread(input) }
        while await client.requestCount == 0 {
            await Task.yield()
        }
        task.cancel()

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(await client.requestCount == 1)
    }
}

/// Hangs in `respond` until cancelled, so cancellation is tested mid-request.
private actor SlowProofreadingClient: ProofreadingClient {
    let contextSize = 8192
    private(set) var requestCount = 0

    nonisolated func supportsLocale(_ locale: Locale) -> Bool { true }

    func tokenCount(for text: String) async -> Int { max(1, text.count / 4) }

    func respond(to prompt: String, instructions: String) async throws -> String {
        requestCount += 1
        try await Task.sleep(for: .seconds(60))
        return extractBody(from: prompt)
    }
}

// MARK: - Response cleanup

@Suite("ResponseCleanup")
struct ResponseCleanupTests {

    @Test("Echoed markers and added quotes are removed")
    func stripsWrapping() {
        #expect(ResponseCleanup.clean("<<<\nHallo Welt.\n>>>", source: "Hallo welt.") == "Hallo Welt.")
        #expect(ResponseCleanup.clean("\"Hallo Welt.\"", source: "Hallo welt.") == "Hallo Welt.")
        #expect(ResponseCleanup.clean("„Hallo Welt.“", source: "Hallo welt.") == "Hallo Welt.")
    }

    @Test("Wrapping the author wrote stays")
    func keepsAuthorsQuotes() {
        let quoted = "\"Wir kommen\", sagte sie. Er antwortete: \"Gut.\""
        #expect(ResponseCleanup.clean(quoted, source: quoted) == quoted)
        #expect(ResponseCleanup.clean("Pfeile <<< sind hier Text", source: "Pfeile <<< sind hier Text") == "Pfeile <<< sind hier Text")
    }

    @Test("Echoed markers do not break paragraph rebuild in the pipeline")
    func pipelineStripsMarkers() async throws {
        let client = MockProofreadingClient { prompt, _, _ in
            "<<<\n" + extractBody(from: prompt).replacingOccurrences(of: "welt", with: "Welt") + "\n>>>"
        }
        let proofreader = Proofreader(options: ProofreadingOptions(language: .fixed(.german)), client: client)
        let result = try await proofreader.proofread("Hallo welt.\n\nZweiter Absatz.")
        #expect(result.text == "Hallo Welt.\n\nZweiter Absatz.")
        #expect(result.warnings.isEmpty)
    }
}

// MARK: - Clipboard restore

@Suite("ClipboardRestore")
struct ClipboardRestoreTests {

    @Test("Restoring an empty snapshot clears what was left behind")
    func emptySnapshotClears() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("korrektor.test.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("selected text from ⌘C", forType: .string)

        Clipboard.restore([], to: pasteboard, ifChangeCountIs: pasteboard.changeCount)
        #expect(pasteboard.string(forType: .string) == nil)
    }

    @Test("Nothing is restored once someone else wrote to the pasteboard")
    func respectsForeignChanges() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("korrektor.test.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        let ours = pasteboard.changeCount
        pasteboard.clearContents()
        pasteboard.setString("user copied this meanwhile", forType: .string)

        Clipboard.restore([], to: pasteboard, ifChangeCountIs: ours)
        #expect(pasteboard.string(forType: .string) == "user copied this meanwhile")
    }
}

// MARK: - Protected spans

@Suite("ProtectedText")
struct ProtectedTextTests {

    private func protectedBody(_ text: String) -> (String, [String]) {
        let protected = ProtectedText.protect([Segment(body: text, separator: "")])
        return (protected.segments[0].body, protected.originals)
    }

    @Test("URLs, e-mail addresses and code become tokens and come back unchanged")
    func roundTrip() {
        let text = "Run `git comit` and visit https://exmaple.com/teh-page or write to leo@exmaple.com."
        let (body, originals) = protectedBody(text)
        #expect(body == "Run ⟦1⟧ and visit ⟦2⟧ or write to ⟦3⟧.")
        #expect(originals == ["`git comit`", "https://exmaple.com/teh-page", "leo@exmaple.com"])
        #expect(ProtectedText.restore(body, originals: originals) == text)
    }

    @Test("A missing full-stop space is not mistaken for a domain")
    func bareWordDotWordStaysEditable() {
        let (body, originals) = protectedBody("Das geht.Es regnet. Siehe www.example.com und example.com/pfad.")
        #expect(body == "Das geht.Es regnet. Siehe ⟦1⟧ und ⟦2⟧.")
        #expect(originals == ["www.example.com", "example.com/pfad"])
    }

    @Test("Fenced code is protected as one block")
    func fencedCode() {
        let (body, originals) = protectedBody("Vorher:\n```\nlet x = `y`\n```\nnachher.")
        #expect(body == "Vorher:\n⟦1⟧\nnachher.")
        #expect(originals == ["```\nlet x = `y`\n```"])
    }

    @Test("Lost, duplicated or invented tokens are rejected")
    func rejectsBrokenAnswers() {
        let originals = ["https://a.example/x", "`b`"]
        #expect(ProtectedText.restore("only ⟦1⟧", originals: originals) == nil)
        #expect(ProtectedText.restore("⟦1⟧ ⟦1⟧ ⟦2⟧", originals: originals) == nil)
        #expect(ProtectedText.restore("⟦1⟧ ⟦2⟧ ⟦3⟧", originals: originals) == nil)
        #expect(ProtectedText.restore("⟦2⟧ then ⟦1⟧", originals: originals) == "`b` then https://a.example/x")
    }

    @Test("Text that already contains the token brackets is sent unprotected")
    func existingBracketsDisableProtection() {
        let (body, originals) = protectedBody("Siehe ⟦1⟧ und https://example.com/x")
        #expect(body == "Siehe ⟦1⟧ und https://example.com/x")
        #expect(originals.isEmpty)
    }
}

@Suite("ProtectedTextPipeline")
struct ProtectedTextPipelineTests {

    /// Stands in for the real model's habit of "fixing" URLs and code.
    private static func overeagerFixes(_ text: String) -> String {
        text.replacingOccurrences(of: "comit", with: "commit")
            .replacingOccurrences(of: "exmaple", with: "example")
            .replacingOccurrences(of: "teh", with: "the")
            .replacingOccurrences(of: "Bitte besuch", with: "Bitte besuche")
    }

    @Test("The model never sees protected spans, so it cannot change them")
    func urlsAndCodeSurvive() async throws {
        let input = "Bitte besuch https://exmaple.com/teh-page und führe `git comit` aus.\n\nDanke."
        let client = MockProofreadingClient { prompt, _, _ in
            Self.overeagerFixes(extractBody(from: prompt))
        }
        let proofreader = Proofreader(options: ProofreadingOptions(language: .fixed(.german)), client: client)

        let result = try await proofreader.proofread(input)
        #expect(result.text == "Bitte besuche https://exmaple.com/teh-page und führe `git comit` aus.\n\nDanke.")
        let sent = await client.requests
        #expect(!sent.joined().contains("exmaple"))
    }

    @Test("A dropped token in one paragraph keeps that paragraph, the others are corrected")
    func droppedTokenKeepsOriginalParagraph() async throws {
        let input = "Siehe https://example.com/a hier.\n\nZweiter absatz."
        let client = MockProofreadingClient { prompt, _, _ in
            extractBody(from: prompt)
                .replacingOccurrences(of: "⟦1⟧ ", with: "")
                .replacingOccurrences(of: "absatz", with: "Absatz")
        }
        let proofreader = Proofreader(options: ProofreadingOptions(language: .fixed(.german)), client: client)

        let result = try await proofreader.proofread(input)
        #expect(result.text == "Siehe https://example.com/a hier.\n\nZweiter Absatz.")
        #expect(result.warnings.contains { $0.contains("protected") })
    }
}

// MARK: - Selection safety

@Suite("SelectionSnapshot")
struct SelectionSnapshotTests {

    private let original = SelectionSnapshot(processID: 42, selectedText: "Hallo welt", range: [10, 10])

    @Test("An untouched selection may be replaced")
    func unchanged() {
        #expect(SelectionSnapshot.isSafeToWrite(before: original, after: original, elementStillFocused: true, readWithCommandC: false))
    }

    @Test("A moved, changed or defocused selection is never overwritten")
    func changed() {
        var moved = original
        moved.range = [30, 10]
        var retyped = original
        retyped.selectedText = "Etwas anderes"
        var otherApp = original
        otherApp.processID = 7

        for after in [moved, retyped, otherApp] {
            #expect(!SelectionSnapshot.isSafeToWrite(before: original, after: after, elementStillFocused: true, readWithCommandC: false))
        }
        #expect(!SelectionSnapshot.isSafeToWrite(before: original, after: original, elementStillFocused: false, readWithCommandC: false))
    }

    @Test("After ⌘C the range decides, because the app hides its selected text")
    func commandCPath() {
        let before = SelectionSnapshot(processID: 42, selectedText: nil, range: [5, 3])
        var after = before
        #expect(SelectionSnapshot.isSafeToWrite(before: before, after: after, elementStillFocused: true, readWithCommandC: true))
        after.range = [9, 0]
        #expect(!SelectionSnapshot.isSafeToWrite(before: before, after: after, elementStillFocused: true, readWithCommandC: true))
    }
}
