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
}
