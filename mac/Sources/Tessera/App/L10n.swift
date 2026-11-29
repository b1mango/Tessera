import Foundation

/// Locates resources both in the assembled .app and in SwiftPM builds.
enum ResourceBundle {
    static let resourceBundleName = "Tessera_Tessera.bundle"

    /// The SwiftPM resource bundle copied next to the executable or into
    /// `Contents/Resources` by scripts/build-app.sh.
    static let packaged: Bundle? = {
        let candidates = [Bundle.main.resourceURL, Bundle.main.bundleURL]
        for case let base? in candidates {
            if let bundle = Bundle(url: base.appendingPathComponent(resourceBundleName)) {
                return bundle
            }
        }
        return nil
    }()

    /// Bundle holding Localizable.strings.
    static let strings: Bundle = {
        if Bundle.main.url(forResource: "Localizable", withExtension: "strings") != nil {
            return .main
        }
        return packaged ?? .module
    }()
}

enum L10n {
    static func string(_ key: String) -> String {
        ResourceBundle.strings.localizedString(forKey: key, value: nil, table: nil)
    }

    /// Localized format string filled with `arguments`.
    static func format(_ key: String, _ arguments: any CVarArg...) -> String {
        String(format: string(key), locale: Locale.current, arguments: arguments)
    }

    /// Whether the interface resolved to Chinese (selects bilingual core text).
    static let isChinese: Bool = {
        let resolved = string("app.title")
        return resolved == "方寸"
    }()
}

/// Value formatting shared by every view; numbers use monospaced digits in UI.
enum Format {
    static func bytes(_ value: UInt64) -> String {
        Int64(clamping: value).formatted(.byteCount(style: .file))
    }

    static func bytes(_ value: Int64) -> String {
        value.formatted(.byteCount(style: .file))
    }

    static func count(_ value: some BinaryInteger) -> String {
        Int64(clamping: value).formatted()
    }

    static func date(_ value: Date?) -> String {
        guard let value else { return "—" }
        return value.formatted(date: .abbreviated, time: .omitted)
    }

    static func dateTime(_ value: Date?) -> String {
        guard let value else { return "—" }
        return value.formatted(date: .abbreviated, time: .shortened)
    }

    static func percent(_ fraction: Double) -> String {
        guard fraction.isFinite else { return "—" }
        return fraction.formatted(.percent.precision(.fractionLength(fraction < 0.1 ? 1 : 0)))
    }

    static func orDash(_ text: String) -> String { text.isEmpty ? "—" : text }
}
