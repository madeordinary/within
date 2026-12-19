import Foundation

/// One change Clean up my words made, for the count Within shows and the original it keeps.
public struct CleanupChange: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable { case filler, repeated, correction }
    public let kind: Kind
    /// The words removed, as dictated.
    public let removed: String
}

public struct CleanupResult: Equatable, Sendable {
    public let text: String
    public let changes: [CleanupChange]
    public var changed: Bool { !changes.isEmpty }
}

/// Clean up my words: deletes hesitation fillers, stuttered short words and words the speaker explicitly took back.
/// It only deletes, and only at the spot it removes words: nothing else in the text is respaced or recapitalized.
/// When a correction is unclear it leaves the words as dictated. A missed correction costs a moment; a wrong one
/// changes what someone meant.
public enum SpokenCleanup {
    static let fillers: Set<String> = ["um", "umm", "ummm", "uh", "uhh", "uhhh", "uhm", "erm", "er", "hmm", "hmmm"]
    /// Short words a speaker stutters. Others repeat on purpose ("very very", "no no") or by grammar ("had had",
    /// "that that", "log in in", "what I told you, you").
    static let stutters: Set<String> = ["i", "a", "an", "the", "and", "we", "my", "our", "your", "but", "of", "i'm", "it's",
                                        "we're", "they"]
    /// The few that also stutter across a comma: "I, I think".
    static let commaStutters: Set<String> = ["i", "the", "a", "we"]
    static let negations: Set<String> = ["not", "no", "never", "cannot", "nobody", "nothing", "none", "neither", "nor",
                                         "without", "nowhere"]
    static func isNegation(_ core: String) -> Bool { negations.contains(core) || core.hasSuffix("n't") }
    /// Cues that only mark a swap of one word for another of the same kind: "2, actually 3", "Mom, sorry, Dad".
    static let weakCues: [[String]] = [["actually"], ["sorry"], ["no"]]
    /// Cues that also allow a restart: "Invite Sam, no wait, invite Alex."
    static let strongCues: [[String]] = [["scratch", "that"], ["no", "wait"], ["wait", "no"], ["make", "that"],
                                         ["or", "rather"], ["i", "mean"]]
    static let weekdays: Set<String> = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
    static let relativeDays: Set<String> = ["today", "tomorrow", "tonight", "yesterday"]
    static let months: Set<String> = ["january", "february", "march", "april", "may", "june", "july", "august",
                                      "september", "october", "november", "december"]
    /// Month names that are also common given names ("Call May, actually June", "Thanks April, sorry, May").
    /// Require calendar context before swapping them so names are never deleted.
    static let ambiguousMonths: Set<String> = ["april", "may", "june", "august"]
    static let calendarContext: Set<String> = ["in", "on", "by", "until", "before", "after", "since", "from", "during",
                                               "next", "last", "this", "of", "for", "through", "thru", "around", "early", "mid", "late"]
    static let numberWords: Set<String> = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
                                           "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen",
                                           "seventeen", "eighteen", "nineteen", "twenty", "thirty", "forty", "fifty",
                                           "sixty", "seventy", "eighty", "ninety", "hundred", "thousand", "million"]
    /// Words that make a number part of a bigger quantity: "minus five", "two and a half", "point five".
    static let quantityWords: Set<String> = ["minus", "negative", "plus", "point", "and", "a", "over", "of", "half", "quarter"]
    /// Units a corrected number can carry: "3 people", "4 PM", "12 chairs".
    static let units: Set<String> = ["am", "pm", "people", "persons", "percent", "minutes", "minute", "hours", "hour", "days",
                                     "day", "weeks", "week", "months", "month", "years", "year", "dollars", "dollar", "euros",
                                     "pounds", "meters", "kilometers", "miles", "feet", "inches", "kg", "lbs", "seconds",
                                     "items", "copies", "pages", "slides", "tickets", "seats", "guests", "chairs", "tables",
                                     "boxes", "bottles", "cups", "pieces", "slices", "kids", "adults", "rooms", "nights",
                                     "dozen", "units", "orders", "servings", "laps", "reps", "sets", "miles", "km"]
    /// Words that make the number after them a label, not a quantity: "page 5", "version 2".
    static let labels: Set<String> = ["page", "step", "line", "version", "room", "chapter", "section", "item", "number",
                                      "no", "option", "level", "floor", "gate", "seat", "row", "exit", "route", "episode"]
    /// Words before "one" that make it a pronoun ("the red one"), not a count.
    static let oneModifiers: Set<String> = ["the", "a", "this", "that", "another", "other", "first", "last", "next", "which",
                                            "each", "every", "any", "no", "only", "same", "right", "wrong", "new", "old"]
    /// Verbs that make the words after a correction a separate statement: "Monday at noon is booked".
    static let finiteVerbs: Set<String> = ["is", "was", "are", "were", "will", "would", "can", "could", "has", "have", "had",
                                           "does", "did", "do", "may", "might", "must", "should", "shall", "won't", "isn't",
                                           "wasn't", "aren't", "weren't", "can't", "couldn't", "doesn't", "didn't", "don't"]
    /// Abbreviations whose period doesn't end a sentence: "Dr. Smith", "U.S. Embassy".
    static let abbreviations: Set<String> = ["dr", "mr", "mrs", "ms", "st", "prof", "jr", "sr", "vs", "etc", "e.g", "i.e",
                                             "inc", "ltd", "mt", "ft", "approx", "dept", "fig", "no", "u.s"]
    /// Time abbreviations that end a sentence when followed by a capitalized word or end of text ("5 p.m. Bring tea."),
    /// and continue a sentence when followed by a lowercase word ("5 p.m. on Tuesday").
    static let midSentenceAbbreviations: Set<String> = ["a.m", "p.m"]
    /// Short answers whose comma carries meaning: "No, um, more people can join" keeps "No, more".
    static let answers: Set<String> = ["no", "yes", "yeah", "yep", "nope", "okay", "ok", "well", "oh", "right", "sure", "so"]
    /// Words that add rather than replace: "I mean we need food too".
    static let additive: Set<String> = ["too", "also", "plus", "additionally", "either"]
    /// Words that can follow a corrected word in the same phrase: "Thursday at noon", "Jane to review it".
    static let continuations: Set<String> = ["at", "on", "in", "by", "for", "to", "from", "instead", "please", "then"]
    /// Words too common to prove a restart on their own: "We need a refund, I mean we paid twice" isn't one.
    static let functionWords: Set<String> = ["i", "a", "an", "the", "and", "we", "my", "our", "your", "but", "of", "i'm",
                                             "it's", "we're", "they", "let's", "it", "you", "he", "she", "this", "that",
                                             "to", "in", "on", "at", "for", "with", "so", "is", "are", "was", "were",
                                             "there", "these", "those", "his", "her", "their"]

    /// `complete` is false for words recovered from a recording that stopped early.
    public static func clean(_ text: String, complete: Bool = true) -> CleanupResult {
        var changes: [CleanupChange] = []
        var current = text
        current = apply(fillerCuts(current), to: current, &changes)
        current = apply(stutterCuts(current), to: current, &changes)
        // Corrections one at a time, so a chain ("Monday, I mean Tuesday, I mean Wednesday") resolves in order.
        for _ in 0..<4 {
            guard let cut = correctionCut(current, complete: complete) else { break }
            current = apply([cut], to: current, &changes)
        }
        guard !changes.isEmpty else { return CleanupResult(text: text, changes: []) }
        // Nothing but punctuation left ("Um um um.") means nothing was said.
        if !current.contains(where: { $0.isLetter || $0.isNumber }) { current = "" }
        return CleanupResult(text: current, changes: changes)
    }

    // MARK: Tokens

    /// `quoted`: inside or carrying quote marks or brackets, so it's mentioned, not spoken, and never cut.
    struct Token { let range: Range<String.Index>; let raw: String; let core: String; var quoted = false }
    static let edgePunctuation = CharacterSet(charactersIn: ",.;:!?\"“”‘’()[]…—-")
    static let closers = CharacterSet(charactersIn: "\"”’)]")
    /// Quote marks and brackets; apostrophes aren't, since "it's" and "let's" are ordinary speech.
    static let delimiters: Set<Character> = ["\"", "“", "”", "‘", "(", ")", "[", "]"]

    /// Whitespace-separated words; `core` is lowercased without surrounding punctuation, keeping $ and %.
    static func tokens(_ s: String) -> [Token] {
        var out: [Token] = []
        var i = s.startIndex
        var curly = 0, single = 0, straight = false, brackets = 0
        while i < s.endIndex {
            while i < s.endIndex, s[i].isWhitespace { i = s.index(after: i) }
            guard i < s.endIndex else { break }
            var j = i
            while j < s.endIndex, !s[j].isWhitespace { j = s.index(after: j) }
            let raw = String(s[i..<j])
            var core = raw.trimmingCharacters(in: edgePunctuation).replacingOccurrences(of: "’", with: "'").lowercased()
            // Preserve a leading minus sign before a digit ("-5", "-3.5") so negative numbers aren't treated as unsigned.
            let strippedPrefix = raw.trimmingCharacters(in: CharacterSet(charactersIn: ",.;:!?\"“”‘’()[]…—"))
            if strippedPrefix.hasPrefix("-"), let next = strippedPrefix.dropFirst().first, next.isNumber {
                core = "-" + core
            }
            let open = curly > 0 || single > 0 || straight || brackets > 0
            // A closing ’ at a word's end closes ‘…’; inside a word it's an apostrophe.
            let closesSingle = single > 0 && raw.trimmingCharacters(in: CharacterSet(charactersIn: ",.;:!?")).hasSuffix("’")
            var prevChar: Character?
            var hasInchMark = false
            for c in raw {
                switch c {
                case "“": curly += 1
                case "”": curly = max(0, curly - 1)
                case "\"":
                    // An inch/seconds mark immediately after a digit ("12\"") isn't an opening quote that poisons later text.
                    if !straight, let p = prevChar, p.isNumber { hasInchMark = true }
                    else { straight.toggle() }
                case "‘": single += 1
                case "(", "[": brackets += 1
                case ")", "]": brackets = max(0, brackets - 1)
                default: break
                }
                prevChar = c
            }
            if closesSingle { single = max(0, single - 1) }
            let tokenHasDelimiter = raw.contains { c in
                if c == "\"" && hasInchMark { return false }
                return delimiters.contains(c)
            }
            out.append(Token(range: i..<j, raw: raw, core: core, quoted: open || tokenHasDelimiter))
            i = j
        }
        return out
    }
    /// Ends a sentence, looking past closing quotes and brackets: `Monday?"` does.
    static func endsSentence(_ raw: String, next: String? = nil) -> Bool {
        let t = raw.trimmingCharacters(in: closers)
        if t.hasSuffix("."), !t.hasSuffix("..") {
            let word = String(t.dropLast().lowercased())
            // "Dr. Smith", "e.g. this" and initials like "J." don't end a sentence.
            if abbreviations.contains(word) || (word.count == 1 && word.first?.isLetter == true) { return false }
            if midSentenceAbbreviations.contains(word) { return next.map { startsUppercase($0) } ?? true }
        }
        return t.hasSuffix(".") || t.hasSuffix("?") || t.hasSuffix("!") || t.hasSuffix("…")
    }
    static func endsClause(_ raw: String) -> Bool {
        endsSentence(raw) || [",", ";", ":", "—"].contains { raw.trimmingCharacters(in: closers).hasSuffix($0) }
    }
    /// The first token of the sentence that contains token `j`.
    static func sentenceStart(_ toks: [Token], containing j: Int) -> Int {
        var k = j - 1
        while k >= 0 {
            let nextRaw = k + 1 < toks.count ? toks[k + 1].raw : nil
            if endsSentence(toks[k].raw, next: nextRaw) { return k + 1 }
            k -= 1
        }
        return 0
    }
    /// A word as dictated, for the list of what was removed.
    static func spoken(_ t: Token) -> String { t.raw.trimmingCharacters(in: edgePunctuation) }
    static func isAcronym(_ raw: String) -> Bool {
        let letters = raw.filter(\.isLetter)
        return letters.count > 1 && letters.allSatisfy(\.isUppercase)
    }
    static func startsUppercase(_ raw: String) -> Bool { raw.first(where: \.isLetter)?.isUppercase == true }
    /// A cut that begins with a capital letter took a sentence's first word ("2, I mean" doesn't).
    static func cutStartsSentenceWord(_ text: Substring) -> Bool {
        text.first(where: { !$0.isWhitespace && !"“\"‘(".contains($0) })?.isUppercase == true
    }

    // MARK: Cuts

    /// Text to delete, measured on one unchanging string, with any punctuation to leave in its place.
    struct Cut { var range: Range<String.Index>; var keep: String = ""; var changes: [CleanupChange] }

    /// Deletes every cut and joins what's left. Spacing, a stray comma and a sentence's first capital are fixed only
    /// where a cut was made.
    static func apply(_ cuts: [Cut], to s: String, _ changes: inout [CleanupChange]) -> String {
        guard !cuts.isEmpty else { return s }
        // Overlapping or touching cuts (only spaces between) become one.
        var merged: [Cut] = []
        for cut in cuts.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            if var last = merged.last, cut.range.lowerBound <= last.range.upperBound
                || (last.keep.isEmpty && s[last.range.upperBound..<cut.range.lowerBound].allSatisfy({ $0 == " " || $0 == "\t" })) {
                last.range = last.range.lowerBound..<max(last.range.upperBound, cut.range.upperBound)
                // The surviving sentence keeps its own end: "You approve, uh? Hmm, um." stays a question.
                if last.keep.isEmpty { last.keep = cut.keep }
                last.changes += cut.changes
                merged[merged.count - 1] = last
            } else { merged.append(cut) }
        }
        var out = ""
        var pos = s.startIndex
        var joining = false, capitalize = false
        func append(_ segment: Substring) {
            guard joining else { out += segment; return }
            joining = false
            var seg = segment.drop(while: { $0 == " " || $0 == "\t" })
            guard let first = seg.first else { joining = true; return }
            let tail = out.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: closers)
            if ",;:".contains(first), out.isEmpty || endsSentence(tail) || out.hasSuffix(",") {
                seg = seg.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
            } else if ".?!".contains(first), out.hasSuffix(",") { out.removeLast() }
            guard let next = seg.first else { return }
            if !out.isEmpty, out.last?.isNewline == false, !",.;:!?)]”’…".contains(next), !next.isNewline { out += " " }
            // Only an ordinary lowercase word gets the capital: never a unit ("10 mW"), name or identifier.
            let firstWord = seg.prefix(while: { !$0.isWhitespace }).trimmingCharacters(in: CharacterSet(charactersIn: ",.;:!?"))
            if capitalize, let f = firstWord.first, f.isLowercase,
               firstWord.allSatisfy({ ($0.isLetter && $0.isLowercase) || $0 == "'" || $0 == "’" }) {
                out += f.uppercased() + seg.dropFirst()
            } else { out += seg }
        }
        for cut in merged {
            append(s[pos..<cut.range.lowerBound])
            while let last = out.last, last == " " || last == "\t" { out.removeLast() }
            let tail = out.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: closers)
            let opensSentence = tail.isEmpty || endsSentence(tail)
            // The cut took a sentence's first word, so its new first word gets the capital.
            capitalize = cut.keep.isEmpty ? opensSentence && cutStartsSentenceWord(s[cut.range]) : false
            // Kept punctuation ends the words before it, and only when there are some that don't already end.
            if !cut.keep.isEmpty, !opensSentence {
                if out.hasSuffix(",") { out.removeLast() }
                out += cut.keep
            } else if !cut.keep.isEmpty { capitalize = cutStartsSentenceWord(s[cut.range]) }
            changes += cut.changes
            joining = true
            pos = cut.range.upperBound
        }
        append(s[pos...])
        if joining { while let last = out.last, last == " " || last == "\t" { out.removeLast() } }
        return out
    }

    // MARK: Fillers and stutters

    static func fillerCuts(_ s: String) -> [Cut] {
        let toks = tokens(s)
        var cuts: [Cut] = []
        for (k, t) in toks.enumerated() where fillers.contains(t.core) {
            // An acronym ("the ER") or a quoted or bracketed word ("he said “um”") is content, not a hesitation.
            guard !isAcronym(t.raw), !t.quoted, !t.raw.hasPrefix("-") else { continue }
            let prev = k > 0 ? toks[k - 1] : nil
            // After a number it's a unit ("a 10 um filter").
            if let prev, isNumber(kind(prev)) { continue }
            let commaBefore = prev.map { $0.raw.hasSuffix(",") } ?? false
            // The words the filler follows, skipping other fillers: "Um, uh. Next" has none.
            let spokenBefore = toks[..<k].last(where: { !fillers.contains($0.core) || $0.quoted })
            let trail = String(t.raw.reversed().prefix(while: { ".?!…,".contains($0) }).reversed())
            var lower = t.range.lowerBound, keep = ""
            if trail.contains(where: { ".?!…".contains($0) }) {
                // "We should go, uh." keeps its period; "Okay. Uh. Next" doesn't repeat it.
                if let prev, let spokenBefore, !endsSentence(spokenBefore.raw) {
                    keep = trail.filter { $0 != "," }
                    if commaBefore { lower = s.index(before: prev.range.upperBound) }
                }
            } else if commaBefore, let prev, t.raw.hasSuffix(",") || k == toks.count - 1 {
                // "should, uh, meet" and "Okay, uh" lose the comma before the filler too, but an answer keeps its own:
                // "No, um, more people can join" must not become "No more people can join".
                let answer = answers.contains(prev.core) && (k - 1 == sentenceStart(toks, containing: k - 1) || k - 1 == 0)
                if !answer || k == toks.count - 1 { lower = s.index(before: prev.range.upperBound) }
                else { lower = prev.range.upperBound }
            }
            cuts.append(Cut(range: lower..<t.range.upperBound, keep: keep,
                            changes: [CleanupChange(kind: .filler, removed: spoken(t))]))
        }
        return cuts
    }

    static func stutterCuts(_ s: String) -> [Cut] {
        let toks = tokens(s)
        guard toks.count > 1 else { return [] }
        var cuts: [Cut] = []
        for k in 1..<toks.count {
            let a = toks[k - 1], b = toks[k]
            guard a.core == b.core, stutters.contains(a.core), !a.quoted, !b.quoted else { continue }
            let clauseStart = k - 1 == sentenceStart(toks, containing: k - 1) || (k >= 2 && toks[k - 2].raw.hasSuffix(","))
            if let end = a.raw.last, !end.isLetter, !end.isNumber {
                // "I, I think" at a clause start; never "Who am I, I wonder".
                guard end == ",", commaStutters.contains(a.core), clauseStart else { continue }
            }
            // A capitalized word mid-sentence is a name or a label ("option A a good choice"), not a stutter.
            if startsUppercase(b.raw), b.core != "i", b.core != "i'm" { continue }
            if startsUppercase(a.raw), !clauseStart, a.core != "i", a.core != "i'm" { continue }
            cuts.append(Cut(range: a.range.lowerBound..<b.range.lowerBound, changes: [CleanupChange(kind: .repeated, removed: spoken(a))]))
        }
        return cuts
    }

    // MARK: Corrections

    enum NumberKind: Equatable { case plain, time, money, percent }
    /// Names aren't corrected: a name may be someone spoken to or part of a longer name ("New York").
    enum Kind: Equatable { case number(NumberKind), day, month, other }
    static func kind(_ t: Token) -> Kind {
        let c = t.core
        if c == "noon" || c == "midnight" { return .number(.time) }
        if numberWords.contains(c) { return .number(.plain) }
        if c.range(of: #"^\$?\d+([.:,]\d+)*%?(am|pm)?$"#, options: .regularExpression) != nil {
            if c.hasPrefix("$") { return .number(.money) }
            if c.hasSuffix("%") { return .number(.percent) }
            if c.contains(":") || c.hasSuffix("am") || c.hasSuffix("pm") { return .number(.time) }
            return .number(.plain)
        }
        let capitalized = startsUppercase(t.raw)
        if relativeDays.contains(c) || (weekdays.contains(c) && capitalized) { return .day }
        if months.contains(c) && capitalized { return .month }
        return .other
    }
    static func isNumber(_ k: Kind) -> Bool { if case .number = k { true } else { false } }
    static func isYear(_ core: String) -> Bool {
        core.count == 4 && core.allSatisfy(\.isNumber) && (1900...2100).contains(Int(core) ?? 0)
    }

    /// The tokens from `i` to the end of its sentence.
    static func sentenceEnd(_ toks: [Token], from i: Int) -> Int {
        var k = i
        while k < toks.count {
            let nextRaw = k + 1 < toks.count ? toks[k + 1].raw : nil
            if endsSentence(toks[k].raw, next: nextRaw) { return k + 1 }
            k += 1
        }
        return toks.count
    }

    /// Whether the replacement closes its sentence, alone or with a unit or a short phrase ("4 PM.", "Thursday at
    /// noon."), so nothing after it can be a different statement. In an unfinished recording the last words prove
    /// nothing: the sentence may have gone on. A comma after it is only accepted when another cue follows (a chain).
    static func closesSentence(_ toks: [Token], at y: Int, kind: Kind, complete: Bool) -> Bool {
        func ends(_ k: Int) -> Bool { endsSentence(toks[k].raw) || (k + 1 == toks.count && complete && !endsClause(toks[k].raw)) }
        if ends(y) { return true }
        // In an unfinished recording a chain in its last sentence proves nothing either: the next correction may be cut off.
        if toks[y].raw.hasSuffix(","), y + 1 < toks.count, startsCue(toks, at: y + 1),
           complete || sentenceEnd(toks, from: y + 1) < toks.count || endsSentence(toks[toks.count - 1].raw) { return true }
        guard y + 1 < toks.count else { return false }
        var k = y + 1
        if kind == .number(.plain), units.contains(toks[k].core) {
            if ends(k) { return true }
            k += 1
        }
        guard k < toks.count, continuations.contains(toks[k].core) else { return false }
        // A short phrase through the sentence's end, with no verb or negation: "at noon.", "to review it."
        let stop = sentenceEnd(toks, from: k)
        guard stop - k <= 4, ends(stop - 1) else { return false }
        return !toks[k..<stop].contains { finiteVerbs.contains($0.core) || isNegation($0.core) }
    }

    /// "no" used as a cue (", no, 6", "no wait"), not as a negation.
    static func isCueNo(_ toks: [Token], _ k: Int) -> Bool {
        guard toks[k].core == "no" else { return false }
        if toks[k].raw.hasSuffix(","), k > 0, toks[k - 1].raw.hasSuffix(",") { return true }
        return (k + 1 < toks.count && toks[k + 1].core == "wait") || (k > 0 && toks[k - 1].core == "wait")
    }

    static func startsCue(_ toks: [Token], at i: Int) -> Bool {
        (strongCues + weakCues).contains { cue in
            i + cue.count <= toks.count && (0..<cue.count).allSatisfy { toks[i + $0].core == cue[$0] }
        }
    }

    /// The first well-formed correction, as one cut from the taken-back words through the cue.
    static func correctionCut(_ s: String, complete: Bool) -> Cut? {
        let toks = tokens(s)
        for i in toks.indices {
            for (cue, strong) in strongCues.map({ ($0, true) }) + weakCues.map({ ($0, false) }) {
                let n = cue.count
                guard i + n <= toks.count, (0..<n).allSatisfy({ toks[i + $0].core == cue[$0] }) else { continue }
                // A cue split by a sentence ("I said no. Wait, …") isn't one.
                guard (0..<(n - 1)).allSatisfy({ !endsSentence(toks[i + $0].raw) && !toks[i + $0].raw.hasSuffix(";") }) else { continue }
                let cueStart = i, cueEnd = i + n
                guard cueStart > 0, cueEnd < toks.count else { continue }
                let last = toks[cueStart - 1], cueLast = toks[cueEnd - 1], next = toks[cueEnd]
                // Quoted or bracketed words are mentioned, not spoken: ("2, actually 3", "scratch that").
                guard !(cueStart - 1...cueEnd).contains(where: { toks[$0].quoted }) else { continue }
                let scratch = cue == ["scratch", "that"]
                // "scratch that" needs a comma or period pause after it; "no wait" and "wait no" need a comma pause.
                if scratch {
                    guard cueLast.raw.hasSuffix(",") || cueLast.raw.hasSuffix(".") else { continue }
                } else {
                    if cue == ["no", "wait"] || cue == ["wait", "no"] { guard cueLast.raw.hasSuffix(",") else { continue } }
                    guard !endsSentence(cueLast.raw) else { continue }
                }
                // With cues stacked ("no wait, I mean the blue one"), only the last can be read safely.
                guard !startsCue(toks, at: cueEnd) else { continue }
                let removedText = { (from: Int) in String(s[toks[from].range.lowerBound..<next.range.lowerBound]).trimmingCharacters(in: .whitespaces) }

                // "Scratch that," (or "Scratch that.") right after a sentence takes back that sentence, and nothing
                // earlier; never mid-sentence, never before "and …", never on an unfinished recording's last sentence,
                // and never when a negation governs the taken-back or replacement sentence.
                if scratch {
                    guard endsSentence(last.raw, next: toks[cueStart].raw), !["and", "or", "but", "so", "then", "because"].contains(next.core) else { continue }
                    let from = sentenceStart(toks, containing: cueStart - 1)
                    let afterEnd = sentenceEnd(toks, from: cueEnd)
                    guard complete || afterEnd < toks.count || endsSentence(toks[toks.count - 1].raw) else { continue }
                    guard !toks[from..<cueStart].contains(where: \.quoted) else { continue }
                    guard !(from..<cueStart).contains(where: { isNegation(toks[$0].core) }),
                          !(cueEnd..<afterEnd).contains(where: { isNegation(toks[$0].core) }) else { continue }
                    return Cut(range: toks[from].range.lowerBound..<next.range.lowerBound,
                               changes: [CleanupChange(kind: .correction, removed: removedText(from))])
                }

                // Every other cue follows a pause: "Friday, actually Monday". Without one ("no one expected", "what I
                // mean", "make that a reality") it's ordinary speech.
                guard last.raw.hasSuffix(",") || last.raw.hasSuffix("—") else { continue }
                let sStart = sentenceStart(toks, containing: cueStart - 1)
                let sEnd = sentenceEnd(toks, from: cueEnd)
                // A negation anywhere in the sentence governs both versions: leave it as said.
                guard !(sStart..<sEnd).contains(where: { isNegation(toks[$0].core) && !isCueNo(toks, $0) }) else { continue }

                // 1. A number, day or month swapped for another of the same kind that closes the sentence.
                let xKind = kind(last), yKind = kind(next)
                if xKind != .other, xKind == yKind {
                    var ok = true
                    // "sorry" and "no" need a pause after them too: "50%, no, 60%".
                    if cue == ["sorry"] || cue == ["no"] { ok = cueLast.raw.hasSuffix(",") }
                    if isNumber(xKind) {
                        let before = cueStart >= 2 ? toks[cueStart - 2] : nil
                        // Part of a bigger quantity ("twenty five", "two and a half", "minus five"), a label ("page 5"),
                        // a year, or "one" as a pronoun ("the red one").
                        if let before, isNumber(kind(before)) || quantityWords.contains(before.core) || labels.contains(before.core) { ok = false }
                        if isYear(last.core) || isYear(next.core) { ok = false }
                        if last.core == "one", let before, oneModifiers.contains(before.core) || before.core.hasSuffix("ed") { ok = false }
                        if cueEnd + 1 < toks.count, isNumber(kind(toks[cueEnd + 1])) || quantityWords.contains(toks[cueEnd + 1].core) { ok = false }
                    }
                    if xKind == .month, ambiguousMonths.contains(last.core) || ambiguousMonths.contains(next.core) {
                        // April/May/June/August can be people's names ("Call May, actually June"): require same-sentence calendar context.
                        let before = cueStart >= 2 ? toks[cueStart - 2] : nil
                        let nextRawAfter = cueEnd + 1 < toks.count ? toks[cueEnd + 1].raw : nil
                        let after = (cueEnd + 1 < sEnd && !endsSentence(next.raw, next: nextRawAfter)) ? toks[cueEnd + 1] : nil
                        let hasCalendarBefore = before.map { calendarContext.contains($0.core) } == true
                        let hasDayAfter = after.map { isNumber(kind($0)) } == true
                        if !hasCalendarBefore && !hasDayAfter { ok = false }
                    }
                    if ok, closesSentence(toks, at: cueEnd, kind: xKind, complete: complete) {
                        return Cut(range: last.range.lowerBound..<next.range.lowerBound,
                                   changes: [CleanupChange(kind: .correction, removed: removedText(cueStart - 1))])
                    }
                }
                guard strong else { continue }

                // 2. A restart on the same distinctive word, close by, that differs in exactly one word and ends the
                // sentence: "Invite Sam, no wait, invite Alex." Common words ("I", "the", "we") don't count: after
                // "I mean" they usually start an explanation.
                guard !functionWords.contains(next.core), !next.core.contains("'") else { continue }
                let windowStart = max(sStart, cueStart - 6)
                guard let r = (windowStart..<cueStart).reversed().first(where: { toks[$0].core == next.core && !next.core.isEmpty }) else { continue }
                let removed = Array(toks[r..<cueStart]), repair = Array(toks[cueEnd..<sEnd])
                guard removed.count <= 4, removed.count == repair.count, !removed.contains(where: \.quoted),
                      complete || sEnd < toks.count || endsSentence(toks[toks.count - 1].raw) else { continue }
                let differing = zip(removed, repair).filter { $0.core != $1.core }
                guard differing.count == 1, let swap = differing.first,
                      !functionWords.contains(swap.1.core), !["it", "him", "her", "them"].contains(swap.1.core),
                      !repair.contains(where: { additive.contains($0.core) }) else { continue }
                return Cut(range: toks[r].range.lowerBound..<next.range.lowerBound,
                           changes: [CleanupChange(kind: .correction, removed: removedText(r))])
            }
        }
        return nil
    }
}

public extension DictionaryChange {
    /// A word Clean up my words removed: nothing is written in its place.
    var isCleanup: Bool { written.isEmpty }
}

public extension DictionaryResult {
    /// The words a dictation delivers: Clean up my words first, when it's on, then your dictionary. `original` stays the
    /// raw transcription, so Use original transcription undoes both. Removals are listed as changes with nothing written.
    static func finished(_ raw: String, cleanup: Bool, matcher: DictionaryMatcher, complete: Bool = true) -> DictionaryResult {
        guard cleanup else { return matcher.apply(to: raw) }
        let cleaned = SpokenCleanup.clean(raw, complete: complete)
        guard cleaned.changed else { return matcher.apply(to: raw) }
        let spelled = matcher.apply(to: cleaned.text)
        // Corrections first: they matter most, and the summary shows only the first few.
        let ordered = cleaned.changes.filter { $0.kind == .correction } + cleaned.changes.filter { $0.kind != .correction }
        let removals = ordered.map { DictionaryChange(transcribed: $0.removed, written: "", outputUTF8Range: 0..<0) }
        return DictionaryResult(original: raw, text: spelled.text, changes: removals + spelled.changes)
    }
}
