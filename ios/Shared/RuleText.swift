import Foundation

/// Человеческий вид строки правила из ядра.
///
/// Ядро пишет `rule_set=[geoip-ru geosite-instagram] => route(s0)`: теги `s0`, `s1`
/// ничего не говорят, а `proxy` — это «выбранный сервер». Подставляем имена.
enum RuleText {
    static func pretty(_ text: String, names: [String: String]) -> String {
        // «final» — это не условие, а выход по умолчанию: ядро так помечает
        // всё, что не совпало ни с одним правилом. Пишем по-человечески.
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed == "final" || trimmed == "match" {
            return "Outbounds по умолчанию"
        }
        guard let regex = try? NSRegularExpression(pattern: "route\\(([^)]+)\\)") else { return text }
        var result = text
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in matches.reversed() {
            guard let tagRange = Range(match.range(at: 1), in: text) else { continue }
            let tag = String(text[tagRange])
            let target: String
            if tag == "proxy" {
                target = "выбранный сервер"
            } else if let name = names[tag], !name.isEmpty {
                target = name
            } else {
                target = tag
            }
            guard let fullRange = Range(match.range, in: result) else { continue }
            result.replaceSubrange(fullRange, with: "→ " + target)
        }
        return result
    }
}
