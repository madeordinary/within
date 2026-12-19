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

/// What Within remembers about its own last insertion, so a second dictation into the same field gets a space:
/// the last character Within itself wrote, and the field's length and caret right after. Never the field's text.
public struct InsertionMemory: Equatable {
    public let lastCharacter: Character
    public let after: FieldSnapshot

    /// Nil unless the field reported its length and a collapsed caret after the write, consistent with the words being
    /// there: at least as long as them, with the caret no earlier than their length and within the field.
    public init?(inserted words: String, after: FieldSnapshot) {
        let length = words.utf16.count
        guard let last = words.last, let characters = after.characters, let caret = after.selectionLocation, after.selectionLength == 0,
              characters >= length, caret >= length, caret <= characters else { return nil }
        lastCharacter = last; self.after = after
    }

    /// Memory only from a write the snapshots prove landed where Within put it: the selection known before, and the
    /// caret right after the words afterwards. Growth alone, with the caret elsewhere, proves nothing about the caret.
    public static func proven(inserted words: String, before: FieldSnapshot, after: FieldSnapshot) -> InsertionMemory? {
        guard let start = before.selectionLocation, before.selectionLength != nil,
              after.selectionLocation == start + words.utf16.count else { return nil }
        return InsertionMemory(inserted: words, after: after)
    }
}

public enum InsertionSpacing {
    /// Characters that attach to the word before them, so no space goes in front of them.
    static let attaching: Set<Character> = [",", ".", ";", ":", "!", "?", ")", "]", "}", "%", "…", "'", "’"]
    /// Unambiguous opening delimiters and prefix characters (from Within's own last insertion) that attach to the next word.
    /// Straight ASCII quotes are excluded because a closing quote (`He said "yes"`) needs a space before the next word.
    static let openingAttach: Set<Character> = ["(", "[", "{", "“", "‘", "/", "\\", "@", "#", "$", "—"]

    /// " " when the field is exactly as Within left it (the same length, the caret where Within's words ended, nothing
    /// selected), Within's last character wasn't whitespace or an opening delimiter/prefix, and the new words don't
    /// start with punctuation that attaches to the word before. Otherwise "". Typing, deleting, clicking elsewhere or
    /// selecting text changes the snapshot, so Within never guesses about text it didn't write.
    public static func prefix(for words: String, after memory: InsertionMemory?, now: FieldSnapshot?) -> String {
        guard let memory, let now, now == memory.after, let first = words.first, !memory.lastCharacter.isWhitespace,
              !openingAttach.contains(memory.lastCharacter), !first.isWhitespace, !attaching.contains(first) else { return "" }
        return " "
    }
}

/// Electron apps and Chromium browsers, recognized by the renderer helper every Chromium-based bundle ships:
/// directly in Contents/Frameworks for Electron, inside the browser framework's Helpers folder otherwise. Most name it
/// "<App> Helper (Renderer).app"; some drop "Helper", as the ChatGPT app's "Codex (Renderer).app" does.
public enum ChromiumBundle {
    static let rendererSuffix = " (Renderer).app"
    public static func contains(_ bundle: URL) -> Bool {
        let frameworks = bundle.appendingPathComponent("Contents/Frameworks")
        let files = FileManager.default
        func hasRenderer(_ folder: URL) -> Bool {
            (try? files.contentsOfDirectory(atPath: folder.path))?.contains { $0.hasSuffix(Self.rendererSuffix) } == true
        }
        var isFolder: ObjCBool = false
        guard files.fileExists(atPath: frameworks.path, isDirectory: &isFolder), isFolder.boolValue else { return false }
        // A Frameworks folder that exists but can't be read counts as Chromium, so writes into it are checked.
        guard let items = try? files.contentsOfDirectory(atPath: frameworks.path) else { return true }
        if items.contains(where: { $0.hasSuffix(Self.rendererSuffix) }) { return true }
        return items.filter { $0.hasSuffix(".framework") }.contains { name in
            let framework = frameworks.appendingPathComponent(name)
            return hasRenderer(framework.appendingPathComponent("Helpers")) || hasRenderer(framework.appendingPathComponent("Versions/Current/Helpers"))
        }
    }
}
