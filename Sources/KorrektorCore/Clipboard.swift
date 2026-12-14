import AppKit
import Foundation

/// Reading and writing the macOS pasteboard.
///
/// The command-line tool and the app both go through `NSPasteboard`, so a
/// hotkey correction and a `pbpaste | korrektor | pbcopy` call behave alike.
public enum Clipboard {

    public static func read() -> String? {
        NSPasteboard.general.string(forType: .string)
    }

    @discardableResult
    public static func write(_ text: String) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    /// A change counter that lets callers wait for another app to fill the
    /// pasteboard after a synthetic ⌘C.
    public static var changeCount: Int {
        NSPasteboard.general.changeCount
    }

    /// Copies items out of the pasteboard so they can be put back afterwards.
    /// Each item is rebuilt from its data representations because
    /// `NSPasteboardItem` does not conform to `NSCopying`.
    public static func snapshot(from pasteboard: NSPasteboard = .general) -> [NSPasteboardItem] {
        copyItems(pasteboard.pasteboardItems ?? [])
    }

    static func copyItems(_ items: [NSPasteboardItem]) -> [NSPasteboardItem] {
        items.compactMap { item in
            let copy = NSPasteboardItem()
            var copiedAny = false
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                    copiedAny = true
                }
            }
            return copiedAny ? copy : nil
        }
    }

    /// Puts a snapshot back, but only when nothing else has taken over the
    /// pasteboard in the meantime. An empty snapshot means the pasteboard was
    /// empty, so restoring it clears whatever we left there.
    public static func restore(
        _ items: [NSPasteboardItem],
        to pasteboard: NSPasteboard = .general,
        ifChangeCountIs changeCount: Int
    ) {
        guard pasteboard.changeCount == changeCount else { return }
        pasteboard.clearContents()
        if !items.isEmpty {
            pasteboard.writeObjects(items)
        }
    }
}
