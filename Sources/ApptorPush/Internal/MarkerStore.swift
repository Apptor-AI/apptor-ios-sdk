import Foundation

/// The fresh-install marker: present once this app install has created its
/// installation id. Deleted with the app, unlike the keychain.
protocol MarkerStore: AnyObject {
    func exists() -> Bool
    func create() throws
}

/// An empty file in Application Support with NO file protection, so it can be
/// read before the first unlock after a reboot (UserDefaults cannot, and
/// could read as empty then). Excluded from backup, so a restore onto a new
/// device does not carry it.
final class FileMarkerStore: MarkerStore {
    static let fileName = "apptor-installed.marker"

    private let url: URL

    init(url: URL) {
        self.url = url
    }

    /// `Application Support/apptor-installed.marker`.
    static func defaultURL() throws -> URL {
        let dir = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        return dir.appendingPathComponent(fileName)
    }

    func exists() -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    func create() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try Data().write(to: url, options: [.atomic, .noFileProtection])
        try manager.setAttributes([.protectionKey: FileProtectionType.none], ofItemAtPath: url.path)
        #else
        try Data().write(to: url, options: .atomic)
        #endif
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = url
        try target.setResourceValues(values)
    }
}
