import Foundation
import Libbox

/// Мостик логов ядра Xray в журнал приложения.
///
/// Зачем: наружу Xray отдаёт только «ядро стартовало». Любая ошибка транспорта
/// (не удалось установить XHTTP-сессию, кривой конфиг, отказ CDN) оставалась внутри
/// процесса, и в журнале было видно лишь «нет связи — нет ответа».
final class XrayLogBridge: NSObject, LibboxLibboxXrayLogSinkProtocol {
    static let shared = XrayLogBridge()

    /// Пишем только осмысленное: Xray сыплет и служебными строками вроде
    /// «Xray 26.11.9 started», а журнал читает человек.
    private static let noise = [
        "started", "Reading config", "anti-censorship", "Penetrates Everything",
    ]

    func writeLog(_ message: String?) {
        guard let text = message?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return
        }
        // Протокол gomobile синхронный, а журнал живёт на главном акторе.
        Task { @MainActor in Self.deliver(text) }
    }

    @MainActor
    private static func deliver(_ text: String) {
        // Debug — это внутренняя кухня XHTTP (XMUX, dialing): на каждый запрос по 6 строк.
        // Оставляем Info и выше: их немного и по ним видно, что соединение установлено.
        if text.contains("[Debug]") { return }
        let lowered = text.lowercased()
        if lowered.contains("warning") || lowered.contains("failed") || lowered.contains("error")
            || lowered.contains("timeout") || lowered.contains("refused") {
            LogStore.shared.append("xray: " + text)
            return
        }
        for item in Self.noise where lowered.contains(item.lowercased()) { return }
        LogStore.shared.append("xray: " + text)
    }
}
