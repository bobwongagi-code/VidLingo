import Foundation

struct LanguageOption: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let locale: Locale

    var localizedTitle: String {
        AppText.languageTitle(for: id, fallback: title)
    }

    static let english = LanguageOption(id: "en-US", title: "English", locale: Locale(identifier: "en-US"))
    static let korean = LanguageOption(id: "ko-KR", title: "Korean", locale: Locale(identifier: "ko-KR"))
    static let undetermined = LanguageOption(id: "undetermined", title: "Undetermined", locale: Locale(identifier: "und"))

    static let simplifiedChinese = LanguageOption(id: "zh-CN", title: "Chinese Simplified", locale: Locale(identifier: "zh-CN"))

    static let supported: [LanguageOption] = [
        english,
        korean,
        .init(id: "ja-JP", title: "Japanese", locale: Locale(identifier: "ja-JP")),
        simplifiedChinese,
        .init(id: "th-TH", title: "Thai", locale: Locale(identifier: "th-TH")),
        .init(id: "ms-MY", title: "Malay", locale: Locale(identifier: "ms-MY")),
        .init(id: "id-ID", title: "Indonesian", locale: Locale(identifier: "id-ID")),
        .init(id: "es-ES", title: "Spanish", locale: Locale(identifier: "es-ES")),
        .init(id: "fr-FR", title: "French", locale: Locale(identifier: "fr-FR")),
        .init(id: "de-DE", title: "German", locale: Locale(identifier: "de-DE"))
    ]
}
