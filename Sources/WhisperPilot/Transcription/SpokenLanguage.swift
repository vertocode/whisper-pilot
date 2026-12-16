import Foundation

/// The two meeting languages the overlay's "PT | EN" selector offers. The real
/// setting stays `SettingsStore.localeIdentifier` (any locale, region included);
/// this type only maps between the two.
enum SpokenLanguage: String, CaseIterable, Sendable {
    case portuguese
    case english

    /// The language a locale identifier names, or nil for every other language.
    /// Accepts both "pt-BR" and "pt_BR" (`Locale.current.identifier` uses `_`).
    init?(localeIdentifier: String) {
        switch Self.languageCode(of: localeIdentifier) {
        case "pt": self = .portuguese
        case "en": self = .english
        default: return nil
        }
    }

    /// Locale to use when switching to this language. Keeps `current` as is when it
    /// already names this language with a region (pt-PT stays pt-PT, en-GB stays
    /// en-GB); otherwise falls back to this language's default region.
    func localeIdentifier(preservingRegionFrom current: String) -> String {
        if SpokenLanguage(localeIdentifier: current) == self, Self.hasRegion(current) {
            return current
        }
        return defaultLocaleIdentifier
    }

    var defaultLocaleIdentifier: String {
        switch self {
        case .portuguese: return "pt-BR"
        case .english: return "en-US"
        }
    }

    /// Two-letter label for the overlay selector.
    var shortLabel: String {
        switch self {
        case .portuguese: return "PT"
        case .english: return "EN"
        }
    }

    /// English name for notes and tooltips.
    var displayName: String {
        switch self {
        case .portuguese: return "Portuguese"
        case .english: return "English"
        }
    }

    /// Locale the overlay selector highlights. While listening that is the one
    /// actually being transcribed, so a Settings change that only applies next
    /// session doesn't light a language nobody is transcribing; during a switch
    /// it is the pick being applied; when idle it is the setting.
    static func selectorLocale(setting: String, transcribing: String?, isSwitching: Bool) -> String {
        if isSwitching { return setting }
        return transcribing ?? setting
    }

    /// After a run of live switches: whether live translation must be rebuilt
    /// so it translates from what the engine now transcribes. True when it was
    /// stopped for the switch (even if the switch was then skipped, refused or
    /// rolled back), or when a running translation was built for another
    /// locale. `translationSource` is nil when no translation is running.
    static func translationNeedsRebuild(
        pausedForSwitch: Bool,
        translationSource: String?,
        engineLocale: String
    ) -> Bool {
        if pausedForSwitch { return true }
        guard let translationSource else { return false }
        return !sameLocale(translationSource, engineLocale)
    }

    /// True when two identifiers name the same locale, ignoring case and `-` vs `_`.
    static func sameLocale(_ a: String, _ b: String) -> Bool {
        normalized(a) == normalized(b)
    }

    private static func normalized(_ identifier: String) -> String {
        identifier.replacingOccurrences(of: "_", with: "-").lowercased()
    }

    private static func subtags(_ identifier: String) -> [Substring] {
        identifier.split(whereSeparator: { $0 == "-" || $0 == "_" })
    }

    private static func languageCode(of identifier: String) -> String {
        subtags(identifier).first.map { $0.lowercased() } ?? ""
    }

    /// A region subtag is two letters ("BR") or three digits ("419"); a script
    /// subtag ("Hans") is four letters and doesn't count.
    private static func hasRegion(_ identifier: String) -> Bool {
        subtags(identifier).dropFirst().contains { tag in
            (tag.count == 2 && tag.allSatisfy(\.isLetter))
                || (tag.count == 3 && tag.allSatisfy(\.isNumber))
        }
    }
}
