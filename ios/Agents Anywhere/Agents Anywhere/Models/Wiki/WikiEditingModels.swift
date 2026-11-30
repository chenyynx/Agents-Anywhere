import Foundation

// MARK: - Editor outcomes (M1.5)

/// Result of a note save. The editor must tell a stale write apart from a
/// transport failure: only `.stale` opens the conflict sheet.
nonisolated enum WikiSaveOutcome: Sendable {
    case saved(WikiNote)
    /// The file changed on the device between read and write. `device` is the
    /// freshest readable copy; nil means the file disappeared or the device
    /// could not be reached.
    case stale(device: WikiNote?)
    case failed(String)
}

/// Raised by `WikiClient.save` when the connector refuses `ifMatch`.
nonisolated enum WikiEditError: Error, Equatable, Sendable {
    case stale
}

/// Everything the conflict sheet needs to render one stale write.
nonisolated struct WikiEditConflict: Identifiable, Sendable {
    let path: String
    /// The draft that failed to save.
    let mine: String
    /// The device copy at conflict time; nil when the file is gone.
    let device: WikiNote?

    /// The device sha is part of the identity: a second stale write while the
    /// sheet is open must re-present the sheet with the newer copy instead of
    /// keeping the old content because the path did not change.
    var id: String { path + "#" + (device?.sha256 ?? "missing") }
}

// MARK: - Editor commands

/// One toolbar action. The screen maps it to a pure `WikiMarkdownEditing`
/// operation; the toolbar only emits the command.
nonisolated enum WikiEditorCommand: Equatable, Sendable {
    case undo
    case redo
    case heading(Int)
    case bold
    case italic
    case bulletList
    case numberedList
    case quote
    case inlineCode
    case codeBlock
    case link
    case attachment
    case dismissKeyboard
}

/// Editing surface mode. M1.5 ships `.source`; Live Preview is layered on the
/// same editor later.
nonisolated enum WikiEditorMode: String, CaseIterable, Sendable {
    case source
    case livePreview
}
