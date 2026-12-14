import AppKit
import ApplicationServices
import Foundation

// MARK: - Permissions

/// The one permission Korrektor needs for the global shortcut: reading and
/// replacing the selection in other apps goes through the Accessibility API.
public enum AccessibilityAccess {
    public static var isTrusted: Bool {
        AXIsProcessTrusted()
    }

    /// Asks macOS to show the "grant access" dialog.
    public static func request() {
        // Same value as kAXTrustedCheckOptionPrompt, written out because the
        // constant itself is a global var and not concurrency-safe to read.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    public static func openSystemSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }
}

// MARK: - What a shortcut press should do

public enum CorrectionMode: String, Codable, Sendable, CaseIterable {
    /// Replace the selected text with the correction.
    case replaceSelection
    /// Leave the text alone and only put the correction on the clipboard.
    case clipboardOnly
    /// Read what was just copied, correct it in the window, put the result back
    /// on the clipboard. Copy in, paste out — no Accessibility access needed.
    case reviewInWindow

    public var label: String {
        switch self {
        case .replaceSelection: "Replace the selected text"
        case .clipboardOnly: "Only copy the correction"
        case .reviewInWindow: "Copy, then review in the window"
        }
    }

    public var explanation: String {
        switch self {
        case .replaceSelection:
            "The corrected text goes back where the selection was. Needs Accessibility access."
        case .clipboardOnly:
            "The document is left untouched and the correction waits on the clipboard. Needs Accessibility access."
        case .reviewInWindow:
            "Takes the text you just copied, corrects it in the window, and keeps the result on the clipboard for you to paste back. Needs no Accessibility access."
        }
    }

    /// The two selection modes read and write other apps' text.
    public var needsAccessibility: Bool {
        self != .reviewInWindow
    }
}

public enum SelectionOutcome: Sendable, Equatable {
    case replaced(changes: Int)
    case copied(changes: Int)
    /// The user moved on while the model was working; writing back would have
    /// overwritten something else, so the correction went to the clipboard.
    case selectionChanged(changes: Int)
    case nothingSelected
    case noAccessibilityPermission
    case secureField
    case failed(String)

    public var message: String {
        switch self {
        case .replaced(let changes):
            changes == 0 ? "No changes needed" : "Corrected · \(changes) change\(changes == 1 ? "" : "s")"
        case .copied(let changes):
            changes == 0 ? "Copied · no changes needed" : "Copied · \(changes) change\(changes == 1 ? "" : "s")"
        case .selectionChanged:
            "Selection changed — correction copied instead"
        case .nothingSelected:
            "Select some text first"
        case .secureField:
            "Password fields are left alone"
        case .noAccessibilityPermission:
            "Accessibility access needed — open Korrektor settings"
        case .failed(let message):
            message
        }
    }
}

// MARK: - Correcting what is selected

/// One shortcut press, from selection to clipboard: read the selection in the
/// frontmost app, correct it, and either replace it or just copy the result.
///
/// Reading prefers the Accessibility API and falls back to a synthetic ⌘C,
/// because editors disagree about which of the two they support. Writing is the
/// reverse: paste with ⌘V whenever Accessibility writing is not available.
public struct SelectionCorrector: Sendable {
    public var options: ProofreadingOptions
    public var mode: CorrectionMode
    /// Allow the ⌘C/⌘V detour for apps that hide their selection.
    public var clipboardFallback: Bool

    public init(options: ProofreadingOptions, mode: CorrectionMode, clipboardFallback: Bool) {
        self.options = options
        self.mode = mode
        self.clipboardFallback = clipboardFallback
    }

    public func run(onProgress: (@Sendable (ProofreadingProgress) -> Void)? = nil) async -> SelectionOutcome {
        guard AccessibilityAccess.isTrusted else { return .noAccessibilityPermission }

        let element = Accessibility.focusedElement()
        guard let element else {
            return .nothingSelected
        }
        guard !Accessibility.isSecureTextElement(element) else {
            return .secureField
        }

        let before = SelectionSnapshot.current(of: element)
        var selection = before.selectedText
        var readWithCommandC = false
        var savedClipboardForFallback: (items: [NSPasteboardItem], changeCount: Int)?

        // The ⌘C detour only makes sense inside something that holds text: in a
        // window that does not, ⌘C can copy whatever happens to be focused.
        if selection?.isEmpty ?? true, clipboardFallback, Accessibility.isTextElement(element) {
            let saved = Clipboard.snapshot()
            let beforeCopy = Clipboard.changeCount
            if let copied = await KeyboardCommand.copySelection() {
                savedClipboardForFallback = (saved, Clipboard.changeCount)
                if !copied.isEmpty {
                    selection = copied
                    readWithCommandC = true
                }
            } else if Clipboard.changeCount != beforeCopy {
                Clipboard.restore(saved, ifChangeCountIs: Clipboard.changeCount)
            }
        }

        guard let text = selection, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if let fallback = savedClipboardForFallback {
                Clipboard.restore(fallback.items, ifChangeCountIs: fallback.changeCount)
            }
            return .nothingSelected
        }

        let result: ProofreadingResult
        do {
            result = try await Proofreader(options: options).proofread(text, onProgress: onProgress)
        } catch {
            if let fallback = savedClipboardForFallback {
                Clipboard.restore(fallback.items, ifChangeCountIs: fallback.changeCount)
            }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return .failed(message)
        }

        let changes = Diff.changeCount(original: text, corrected: result.text)
        if mode == .clipboardOnly {
            Clipboard.write(result.text)
            return .copied(changes: changes)
        }

        // The model takes seconds. Whatever is selected by now is only ours to
        // overwrite if it is still the same text in the same place.
        let after = SelectionSnapshot.current(of: element)
        let elementStillFocused = Accessibility.focusedElement().map { CFEqual($0, element) } ?? false
        guard SelectionSnapshot.isSafeToWrite(
            before: before,
            after: after,
            elementStillFocused: elementStillFocused,
            readWithCommandC: readWithCommandC
        ) else {
            Clipboard.write(result.text)
            return .selectionChanged(changes: changes)
        }

        if !readWithCommandC, Accessibility.replaceSelectedText(of: element, with: result.text) {
            return .replaced(changes: changes)
        }

        await KeyboardCommand.pasteReplacingSelection(
            result.text,
            restoring: savedClipboardForFallback?.items
        )
        return .replaced(changes: changes)
    }
}

// MARK: - Has the selection moved?

/// What the selection looked like at one moment, compared before writing back.
struct SelectionSnapshot: Equatable {
    var processID: pid_t?
    var selectedText: String?
    /// Location and length of the selected range, when the app reports one.
    var range: [Int]?

    static func current(of element: AXUIElement) -> SelectionSnapshot {
        SelectionSnapshot(
            processID: Accessibility.processID(of: element),
            selectedText: Accessibility.selectedText(of: element),
            range: Accessibility.selectedRange(of: element)
        )
    }

    /// Writing back is only safe when the same element in the same app still has
    /// focus and the selection has not moved. With the ⌘C detour the app does not
    /// expose its selected text, so the range (if any) is all there is to compare.
    static func isSafeToWrite(
        before: SelectionSnapshot,
        after: SelectionSnapshot,
        elementStillFocused: Bool,
        readWithCommandC: Bool
    ) -> Bool {
        guard elementStillFocused, before.processID == after.processID else { return false }
        if before.range != nil || after.range != nil, before.range != after.range { return false }
        if !readWithCommandC, before.selectedText != after.selectedText { return false }
        return true
    }
}

// MARK: - Accessibility plumbing

enum Accessibility {

    static func focusedElement() -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    static func role(of element: AXUIElement) -> String? {
        stringAttribute(kAXRoleAttribute as CFString, of: element)
    }

    static func subrole(of element: AXUIElement) -> String? {
        stringAttribute(kAXSubroleAttribute as CFString, of: element)
    }

    private static func stringAttribute(_ attribute: CFString, of element: AXUIElement) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return value as? String
    }

    /// Passwords are never read, corrected or replaced.
    static func isSecureTextElement(_ element: AXUIElement) -> Bool {
        role(of: element) == "AXSecureTextField" || subrole(of: element) == "AXSecureTextField"
    }

    /// Whether ⌘C/⌘V is worth trying: the focused element looks like a place
    /// that holds editable text rather than a list, a canvas or a toolbar.
    static func isTextElement(_ element: AXUIElement) -> Bool {
        guard let role = role(of: element) else { return false }
        return [
            "AXTextField", "AXTextArea", "AXComboBox", "AXWebArea", "AXSearchField",
        ].contains(role)
    }

    static func processID(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    static func selectedRange(of element: AXUIElement) -> [Int]? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return [range.location, range.length]
    }

    static func selectedText(of element: AXUIElement) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    /// Returns false when the app does not let us write its selection, which is
    /// the signal to fall back to pasting.
    static func replaceSelectedText(of element: AXUIElement, with text: String) -> Bool {
        AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success
    }
}

// MARK: - Synthetic keystrokes

enum KeyboardCommand {

    private enum Key {
        static let c: CGKeyCode = 8
        static let v: CGKeyCode = 9
    }

    /// ⌘C, then wait until the pasteboard actually changes.
    static func copySelection() async -> String? {
        let before = Clipboard.changeCount
        postCommandKey(Key.c)

        for _ in 0..<25 {
            try? await Task.sleep(for: .milliseconds(20))
            if Clipboard.changeCount != before {
                return Clipboard.read()
            }
        }
        return nil
    }

    /// ⌘V with the correction on the clipboard, then hand the clipboard back.
    static func pasteReplacingSelection(_ text: String, restoring savedClipboard: [NSPasteboardItem]? = nil) async {
        let saved = savedClipboard ?? Clipboard.snapshot()
        Clipboard.write(text)
        let ourChangeCount = Clipboard.changeCount

        postCommandKey(Key.v)

        // Give the receiving app time to read the pasteboard before restoring.
        try? await Task.sleep(for: .milliseconds(400))
        Clipboard.restore(saved, ifChangeCountIs: ourChangeCount)
    }

    private static func postCommandKey(_ keyCode: CGKeyCode) {
        let source = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
        down?.flags = .maskCommand
        let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}
