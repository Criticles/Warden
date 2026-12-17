import Foundation

/// Проба сервера через системный туннель.
///
/// В конфиге туннеля у каждого сервера свой пробный вход, поэтому замер идёт именно
/// через него, а не через активный. Возвращаем тот же `ProbeResult`, что и своё ядро —
/// интерфейсу без разницы, кто мерил.
@MainActor
enum TunnelPinger {
    static func probe(profile: Profile, tunnel: TunnelController, timeoutSec: Int,
                      addressOnly: Bool = false) async -> ProbeResult {
        var result = ProbeResult()
        guard let tag = TunnelMeta.read()?.tags[profile.id.uuidString] else {
            result.error = "сервер не в конфиге туннеля (Xray и Turnable живут отдельно)"
            return result
        }
        // Как в Throne PC: ровно T секунд на пробу, без надбавок; ждём чуть дольше
        // самого таймаута, чтобы успеть получить ответ «не успел».
        let reply = await tunnel.send(["cmd": "probe", "tag": tag,
                                       "timeout": timeoutSec * 1000,
                                       "literal": addressOnly],
                                      timeout: Double(timeoutSec) + 5)
        result.ok = reply?["ok"] as? Bool ?? false
        result.millis = reply?["millis"] as? Int
        result.ip = reply?["ip"] as? String
        result.country = reply?["country"] as? String
        result.countryCode = reply?["countryCode"] as? String
        result.error = reply?["error"] as? String
        if !result.ok, (result.error ?? "").isEmpty { result.error = "нет ответа" }
        return result
    }
}

/// Живое состояние системного туннеля для тех, кто не держит `TunnelController`:
/// ядру внутри приложения нельзя запускаться, пока трафик несёт расширение.
@MainActor
final class LinkState: ObservableObject {
    static let shared = LinkState()
    @Published var tunnelConnected = false
}
