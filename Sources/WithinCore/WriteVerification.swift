import Foundation

/// A text field's length and selection in UTF-16 units, as Accessibility reports them. Never its text.
public struct FieldSnapshot: Equatable {
    public var characters: Int?
    public var selectionLocation: Int?
    public var selectionLength: Int?

    public init(characters: Int? = nil, selectionLocation: Int? = nil, selectionLength: Int? = nil) {
        self.characters = characters
        self.selectionLocation = selectionLocation
        self.selectionLength = selectionLength
    }

    public var isEmpty: Bool { characters == nil && selectionLocation == nil }
}

public enum WriteCheck: Equatable {
    /// The field changed exactly as replacing the selection with the words would change it.
    case confirmed
    /// Nothing about the field changed: the app accepted the write and dropped it, so nothing was typed.
    case unchanged
    /// The field changed some other way, or couldn't be read. The words may or may not be there.
    case uncertain
}

/// Some apps, notably Chromium-based ones, report a direct write as successful without applying it.
/// Comparing content-free snapshots from before and after the write tells the cases apart.
public enum WriteVerification {
    /// `emptyParagraphCountsAsOne` is for Claude's message box only, verified to count its empty paragraph as one character.
    public static func check(before: FieldSnapshot, after: FieldSnapshot, insertedLength: Int,
                             emptyParagraphCountsAsOne: Bool = false) -> WriteCheck {
        guard !before.isEmpty, !after.isEmpty, insertedLength > 0 else { return .uncertain }
        let caret = expectedCaret(before: before, after: after, insertedLength: insertedLength)
        if let old = before.characters, let new = after.characters {
            if let replaced = before.selectionLength {
                // Changed by exactly the words. When the length stays the same (a selection replaced by as many characters),
                // a caret move alone can't tell an edit from an arrow key, so that stays uncertain.
                if new != old, new == old - replaced + insertedLength, replaced == 0 ? caret != false : caret == true { return .confirmed }
                // Claude's empty message box counts its empty paragraph as one character: (1, {0,0}) becomes (n, {n,0}).
                if emptyParagraphCountsAsOne, old == 1, replaced == 0, before.selectionLocation == 0, new == insertedLength, caret == true {
                    return .confirmed
                }
            } else if new == old + insertedLength {
                // Selection unknown: only growth by the whole words rules out a replaced selection.
                return .confirmed
            }
        } else if caret == true, before.selectionLength == 0 {
            // Length unreadable: the caret landing exactly after the words, with nothing selected before, proves it.
            return .confirmed
        }
        // Nothing moved, judged only when the selection is known on both sides: replacing an unknown selection with
        // words of the same length would leave the length alone.
        let selectionsKnown = before.selectionLocation != nil && before.selectionLength != nil
            && after.selectionLocation != nil && after.selectionLength != nil
        if selectionsKnown && before == after { return .unchanged }
        return .uncertain
    }

    /// Whether the caret sits right after the inserted words, or nil when either selection is unknown.
    private static func expectedCaret(before: FieldSnapshot, after: FieldSnapshot, insertedLength: Int) -> Bool? {
        guard let start = before.selectionLocation, let location = after.selectionLocation else { return nil }
        return location == start + insertedLength && (after.selectionLength ?? 0) == 0
    }
}

/// Electron apps and Chromium browsers, recognized by the renderer helper every Chromium-based bundle ships:
/// directly in Contents/Frameworks for Electron, inside the browser framework's Helpers folder otherwise.
public enum ChromiumBundle {
    public static func contains(_ bundle: URL) -> Bool {
        let frameworks = bundle.appendingPathComponent("Contents/Frameworks")
        let files = FileManager.default
        func hasRenderer(_ folder: URL) -> Bool {
            (try? files.contentsOfDirectory(atPath: folder.path))?.contains { $0.hasSuffix(" Helper (Renderer).app") } == true
        }
        var isFolder: ObjCBool = false
        guard files.fileExists(atPath: frameworks.path, isDirectory: &isFolder), isFolder.boolValue else { return false }
        // A Frameworks folder that exists but can't be read counts as Chromium, so writes into it are checked.
        guard let items = try? files.contentsOfDirectory(atPath: frameworks.path) else { return true }
        if items.contains(where: { $0.hasSuffix(" Helper (Renderer).app") }) { return true }
        return items.filter { $0.hasSuffix(".framework") }.contains { name in
            let framework = frameworks.appendingPathComponent(name)
            return hasRenderer(framework.appendingPathComponent("Helpers")) || hasRenderer(framework.appendingPathComponent("Versions/Current/Helpers"))
        }
    }
}
