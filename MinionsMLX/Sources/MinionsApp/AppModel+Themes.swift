import AppKit
import Foundation
import MinionsPresentation
import MinionsStore

/// Themes as files (themes-json): the built-ins plus `<data folder>/Themes/*.json`.
extension AppModel {
    /// The user's own theme files. Created on first use (Open Themes Folder, Duplicate).
    static var themesFolder: URL {
        MinionsStores.defaultDirectory().appendingPathComponent("Themes", isDirectory: true)
    }

    /// The chosen theme, or Native when its file is gone.
    var theme: Theme { Theme(themes.spec(themeID)) }

    /// Reads the Themes folder again (Settings ▸ Appearance ▸ Reload, and when the tab opens).
    func reloadThemes() {
        themes = ThemeCatalog.load(userFolder: Self.themesFolder)
        syncObserverThemes()
    }

    func openThemesFolder() {
        let folder = Self.themesFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    /// Writes an editable copy of `spec` into the Themes folder, selects it and shows the file
    /// in Finder. Returns a line for the page.
    func duplicateTheme(_ spec: ThemeSpec, reveal: Bool = true) -> String {
        let copy = themes.duplicate(spec)
        let folder = Self.themesFolder
        let url = folder.appendingPathComponent(copy.fileName)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // Never replaces a file: `duplicate` picks an id no loaded theme uses, and a stray
            // file of that name (one that failed to load) is left alone.
            guard !FileManager.default.fileExists(atPath: url.path) else {
                return "Not copied: \(copy.fileName) already exists in the Themes folder."
            }
            try copy.data.write(to: url, options: .withoutOverwriting)
        } catch {
            return "Not copied: \(AppModel.message(error))"
        }
        reloadThemes()
        themeID = ThemeID(rawValue: String(copy.fileName.dropLast(".json".count)))
        if reveal { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        return "Copied to \(copy.fileName) and selected. Edit it in any text editor, then press Reload."
    }

    /// Opens `spec` in the Theme Editor. A built-in theme (or Native) is copied into the
    /// Themes folder first, so the editor only ever writes the user's own files.
    func beginEditing(_ spec: ThemeSpec) -> String? {
        if case .user = spec.source {
            editingTheme = spec.id
            return nil
        }
        let message = duplicateTheme(spec, reveal: false)
        if case .user = theme.spec.source { editingTheme = themeID }
        return message
    }

    /// Writes the draft over its file in the Themes folder and reloads. Returns a line for the window.
    func saveTheme(_ draft: ThemeDraft, id: ThemeID) -> String {
        guard case .user(let fileName) = themes.spec(id).source else {
            return "Not saved: only your own themes can be saved (Duplicate makes one)."
        }
        let url = Self.themesFolder.appendingPathComponent(fileName)
        do {
            try draft.fileData.write(to: url, options: .atomic)
        } catch {
            return "Not saved: \(AppModel.message(error))"
        }
        reloadThemes()
        if let problem = themes.problems.first(where: { $0.fileName == fileName }) {
            return "Saved, but it can't be read back: \(problem.message)"
        }
        return "Saved \(fileName)."
    }
}
