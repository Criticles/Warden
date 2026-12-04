import Foundation

/// Маскирование секретов в журналах.
///
/// Зачем: журнал живёт в App Group, его читают на экране «Журнал» и пересылают
/// разработчику. Вместе с ним уезжали бы токен подписки (`…/sub/<токен>`),
/// UUID сервера, ключи WireGuard и пароли — то есть доступ к серверам целиком.
/// Поэтому маскируем на записи, а не на показе: тогда секретов нет и в файле.
enum SecretMask {
    private struct Rule {
        let pattern: String
        let template: String
    }

    private static let rules: [Rule] = [
        // Ссылка подписки: последний сегмент и есть токен.
        Rule(pattern: #"/sub/[A-Za-z0-9_\-]{6,}"#, template: "/sub/***"),
        // Параметры ссылок, по которым узнают сервер.
        Rule(pattern: #"([?&](?:uuid|pbk|sid|spx|password|private_key|public_key|shortId|token|key)=)[^&#\s"]+"#,
             template: "$1***"),
        // wg-quick и наш собственный формат.
        Rule(pattern: #"(?i)(PrivateKey\s*=\s*)\S+"#, template: "$1***"),
        Rule(pattern: #"(?i)(PresharedKey\s*=\s*)\S+"#, template: "$1***"),
    ]

    private static let compiled: [(NSRegularExpression, String)] = rules.compactMap { rule in
        guard let regex = try? NSRegularExpression(pattern: rule.pattern) else { return nil }
        return (regex, rule.template)
    }

    static func apply(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var result = text
        for (regex, template) in compiled {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: template)
        }
        return result
    }
}
