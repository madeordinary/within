import AppKit
import AVFoundation
import Carbon
import Combine
import WithinAppKit
import WithinCore

@MainActor
extension AppModel {
    // MARK: Personal dictionary

    /// A file that couldn't be read, or came from a newer version, can only be set aside or deleted.
    var canEditDictionary: Bool { dictionaryState == .missing || dictionaryState == .loaded }
    /// Decode-time hotword biasing terms derived from the active Personal Dictionary.
    /// Empty whenever the dictionary is hidden, off, unreadable, or from a newer version.
    var activeVocabularyBiasTerms: [String] {
        showsPersonalDictionary && canEditDictionary ? dictionary.vocabularyBiasTerms() : []
    }
    /// Checks exactly what was typed, then saves it normalized. Issue positions match the fields given;
    /// blank fields are ignored. Returns the issues to show; none means the word was saved.
    func addDictionaryEntry(heardAs: [String], writeAs: String) -> [DictionaryIssue] {
        guard canEditDictionary else { return [] }
        let entry = DictionaryEntry(heardAs: heardAs, writeAs: writeAs, created: Date())
        let issues = DictionaryPolicy.editorIssues(for: entry, in: dictionary)
        guard issues.isEmpty else { return issues }
        dictionary.entries.append(Self.normalized(entry))
        dictionaryChanged()
        return []
    }
    func updateDictionaryEntry(_ id: UUID, heardAs: [String], writeAs: String) -> [DictionaryIssue] {
        guard canEditDictionary, let index = dictionary.entries.firstIndex(where: { $0.id == id }) else { return [] }
        var entry = dictionary.entries[index]
        entry.heardAs = heardAs; entry.writeAs = writeAs
        let issues = DictionaryPolicy.editorIssues(for: entry, in: dictionary)
        guard issues.isEmpty else { return issues }
        entry.modified = Date()
        dictionary.entries[index] = Self.normalized(entry)
        dictionaryChanged()
        return []
    }
    func setDictionaryEntry(_ id: UUID, enabled: Bool) {
        guard canEditDictionary, let index = dictionary.entries.firstIndex(where: { $0.id == id }),
              dictionary.entries[index].enabled != enabled else { return }
        dictionary.entries[index].enabled = enabled; dictionary.entries[index].modified = Date()
        dictionaryChanged()
    }
    func deleteDictionaryEntry(_ id: UUID) {
        guard canEditDictionary, dictionary.entries.contains(where: { $0.id == id }) else { return }
        dictionary.entries.removeAll { $0.id == id }
        dictionaryChanged()
        // A failed save has already announced itself; don't talk over it.
        if dictionaryMessage.isEmpty { announce("Word deleted from your dictionary") }
    }
    func setDictionaryEnabled(_ enabled: Bool) {
        guard canEditDictionary, dictionary.enabled != enabled else { return }
        dictionary.enabled = enabled; dictionaryChanged()
    }
    func deleteAllDictionaryEntries() {
        guard canEditDictionary else { return }
        deleteDictionaryFiles()
    }
    /// Also offered while the file can't be used. Memory goes back to defaults only after every file is gone.
    func deleteDictionaryFiles() {
        if !previewMode, let dictionaryStore {
            do { try dictionaryStore.removeAll() }
            catch { reloadDictionary(after: "Some dictionary files couldn’t be deleted. Show in Finder to check.", keepFailureWhenSetAsideRemains: true); return }
        }
        replaceDictionary(with: .missing); dictionaryHasSetAside = false; dictionaryMessage = ""
        announce("Dictionary cleared")
    }
    /// Only while the file can't be used: keeps it under a new name in the same folder and starts empty.
    func startNewDictionary() {
        guard !canEditDictionary else { return }
        if !previewMode, let dictionaryStore {
            do { _ = try dictionaryStore.setAside() }
            catch { reloadDictionary(after: "Your dictionary file couldn’t be renamed. It was left untouched."); return }
        }
        replaceDictionary(with: .missing); dictionaryHasSetAside = true; dictionaryMessage = ""
    }
    /// Home's line while the dictionary can't do what the user set up. Counts only, never words.
    var dictionaryAttentionLine: String? {
        guard showsPersonalDictionary else { return nil }
        guard canEditDictionary else { return "Your dictionary couldn’t be read, so your spellings aren’t applied." }
        switch dictionaryIssues.count {
        case 0: return nil
        case 1: return "1 dictionary word needs attention and isn’t being used."
        case let count: return "\(count) dictionary words need attention and aren’t being used."
        }
    }
    func openDictionarySettings() { showDictionarySettings?() }
    /// Selects Within's own dictionary files in Finder: the saved file, or the earlier ones it kept. Nothing is opened or read.
    func showDictionaryFilesInFinder(setAside: Bool) {
        guard !previewMode, let dictionaryStore else { return }
        let files = dictionaryStore.shownInFinder(setAside: setAside)
        if !files.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(files) }
    }
    /// Previews and native checks: the dictionary as the developer default shows it. Nothing is read or written.
    func previewDictionary(_ loaded: DictionaryStore.Loaded) {
        guard previewMode else { return }
        showsPersonalDictionary = true; replaceDictionary(with: loaded)
    }
    func openDictionary(_ base: URL) {
        dictionaryStore = DictionaryStore(directory: base.appendingPathComponent("Dictionary.noindex", isDirectory: true))
        loadDictionary()
    }
    func loadDictionary() {
        guard let dictionaryStore else { return }
        replaceDictionary(with: dictionaryStore.load())
        dictionaryHasSetAside = !dictionaryStore.setAsideFiles().isEmpty
    }
    /// After a failed delete or rename, shows what is on disk now, and the failure while any file is still there.
    func reloadDictionary(after failure: String, keepFailureWhenSetAsideRemains: Bool = false) {
        loadDictionary()
        let stillHasFiles = dictionaryState != .missing || (keepFailureWhenSetAsideRemains && dictionaryHasSetAside)
        dictionaryMessage = stillHasFiles ? failure : ""
        if !dictionaryMessage.isEmpty { announce(dictionaryMessage) }
    }
    func replaceDictionary(with loaded: DictionaryStore.Loaded) {
        switch loaded {
        case .loaded(let saved): dictionary = saved; dictionaryState = .loaded
        case .missing: dictionary = PersonalDictionary(); dictionaryState = .missing
        case .unreadable: dictionary = PersonalDictionary(); dictionaryState = .unreadable
        case .newerVersion: dictionary = PersonalDictionary(); dictionaryState = .newerVersion
        }
        refreshDictionary()
    }
    func dictionaryChanged() { refreshDictionary(); persistDictionary() }
    /// Issues and the matcher always follow the entries. Off, or while the file can't be used, nothing changes words.
    func refreshDictionary() {
        dictionaryIssues = DictionaryPolicy.loadIssues(dictionary)
        dictionaryMatcher = showsPersonalDictionary && canEditDictionary ? DictionaryMatcher(dictionary) : .empty
        dictionaryRevision += 1
    }
    /// The only save path. It never writes over a file that couldn't be read or came from a newer version.
    func persistDictionary() {
        guard !previewMode, let dictionaryStore, canEditDictionary else { return }
        do { try dictionaryStore.save(dictionary); dictionaryState = .loaded; dictionaryMessage = "" }
        catch {
            dictionaryMessage = "Your dictionary couldn’t be saved on this Mac. Your change applies until you quit."
            announce(dictionaryMessage)
        }
    }
    static func normalized(_ entry: DictionaryEntry) -> DictionaryEntry {
        var copy = entry
        copy.writeAs = DictionaryPolicy.normalized(entry.writeAs)
        copy.heardAs = entry.heardAs.map(DictionaryPolicy.normalized).filter { !$0.isEmpty }
        return copy
    }
}
