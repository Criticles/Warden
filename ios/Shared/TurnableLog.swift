import Foundation

/// Готовность транспорта Turnable по его собственному журналу.
///
/// `first peer connected` — это ещё один пир из десяти: пути (`link added`) в этот
/// момент только добавляются, и первый WireGuard-хендшейк, ушедший в ту же секунду,
/// теряется — проба получает «нет ответа» ровно по таймауту. Поэтому готовым считаем
/// пул, набранный целиком (`active peers changed … to=10 wanted=10`); если пул не
/// набирается — страховка по времени: с первого пира прошло 3 с, значит часть путей
/// не поднялась, но канал есть.
enum TurnableLog {
    /// Квота VK на TURN-аллокации исчерпана: новую релей-сессию не выдали.
    /// На ПК это ловилось строкой `failed to allocate turn relay: all retransmissions
    /// failed` — лимит VK (10 подключений на каждый из двух TURN-серверов с IP),
    /// старые аллокации живут ~10 минут, помогает пауза ~2 минуты. В журнале
    /// приложения такие строки видны как `turnable: …` (лог-сивок транспорта).
    static func quotaDenied(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("allocate turn relay") || lower.contains("allocation quota")
    }

    /// Сколько пиров сейчас и сколько хочет транспорт. nil — строка не про пиры.
    /// Строки движка: `first peer connected session=… wanted_peers=10` и
    /// `active peers changed from=1 to=10 wanted=10`.
    static func peers(in message: String) -> (peers: Int, wanted: Int)? {
        if let range = message.range(of: "active peers changed") {
            let tail = message[range.upperBound...]
            guard let to = number(after: "to=", in: tail) else { return nil }
            let wanted = number(after: "wanted=", in: tail) ?? to
            return (to, wanted)
        }
        if message.contains("first peer connected") {
            let wanted = number(after: "wanted_peers=", in: message[...]) ?? 0
            return (1, wanted)
        }
        return nil
    }

    /// Число сразу после ключа (`to=`, `wanted=`): до первого нецифрового символа.
    private static func number(after key: String, in text: Substring) -> Int? {
        guard let range = text.range(of: key) else { return nil }
        let digits = text[range.upperBound...].prefix { $0.isNumber }
        return digits.isEmpty ? nil : Int(digits)
    }
}
