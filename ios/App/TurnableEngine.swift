import Foundation
import Libbox

/// Обёртка над Go-биндингом Turnable (TurnableCore.xcframework).
///
/// Turnable — транспорт, а не VPN: клиент поднимает локальный UDP-порт и гонит
/// пакеты через VK TURN/SFU. Для WireTurn-профиля sing-box смотрит на этот порт
/// wireguard-эндпоинтом, поэтому порядок строгий: сначала Turnable, потом ядро.
///
/// gomobile импортировал функции как `(…, NSErrorPointer) -> Bool`, поэтому ошибки
/// забираем через указатель, а не через `throws`.
// gomobile добавляет к типу префикс пакета: LibboxLogSink → LibboxLibboxLogSinkProtocol.
final class TurnableEngine: NSObject, LibboxLibboxLogSinkProtocol {
    private let onLog: (String) -> Void
    private(set) var running = false
    /// Транспорт реально поднялся: пул пиров набран целиком (`active peers … to=10
    /// wanted=10`). По этому событию, а не по таймеру, запускается проба Turnable.
    private(set) var ready = false
    private(set) var listenAddress = ""
    /// Сколько пиров сейчас и сколько хочет транспорт (из его журнала).
    private(set) var peers = 0
    private(set) var wantedPeers = 0
    /// Квота VK на TURN-аллокации исчерпана (`failed to allocate turn relay`):
    /// транспорт живёт, но новую релей-сессию не выдали — нужна пауза ~2 минуты.
    private(set) var quotaExhausted = false
    /// Момент `first peer connected`: страховка, когда пул не набирается целиком.
    private var firstPeerAt: Date?

    /// Транспорт можно проверять: пул набран или с первого пира прошло 3 с
    /// (часть путей не встала, но канал через первые пиры есть).
    var settled: Bool {
        if ready { return true }
        // Пул пиров обязан быть непустым: с 0 пиров транспорт «слушается», но
        // принимать пакеты некому (сессия VK Teams умерла — на ПК это давало
        // `handshake: context canceled` в пустоту).
        guard let firstPeerAt, peers > 0 else { return false }
        return Date().timeIntervalSince(firstPeerAt) >= 3
    }

    init(onLog: @escaping (String) -> Void) {
        self.onLog = onLog
        super.init()
    }

    /// Квота VK исчерпана — текст для строки результата и журнала.
    static let quotaMessage = "квота TURN исчерпана — подождите ~2 минуты"

    /// Каталог и неинтерактивный режим (капчи без браузера). Вызывать до старта.
    /// `debug` — подробный журнал транспорта, тумблер в настройках «Ядра».
    static func prepare(basePath: URL, debug: Bool = false) throws {
        var error: NSError?
        let ok = LibboxTurnableSetup(basePath.path, debug, &error)
        try raise(ok, error)
        TunnelLog.write("turnable: биндинг в ядре \(LibboxVersion())")
    }

    /// Поднимает транспорт. configJSON — `kernelConfig.config` из wireturn-профиля.
    func start(configJSON: String, listen: String) throws {
        if running { stop() }
        ready = false
        peers = 0
        wantedPeers = 0
        quotaExhausted = false
        firstPeerAt = nil
        LibboxTurnableSetLogSink(self)

        var error: NSError?
        let ok = LibboxTurnableStart(configJSON, listen, &error)
        if !ok {
            LibboxTurnableSetLogSink(nil)
            let ns = error ?? NSError(domain: "warden.turnable", code: -1,
                                      userInfo: [NSLocalizedDescriptionKey: "неизвестная ошибка"])
            throw NSError(domain: "warden.turnable", code: ns.code,
                          userInfo: [NSLocalizedDescriptionKey: "Turnable: \(ns.localizedDescription)"])
        }
        running = true
        listenAddress = LibboxTurnableListenAddress()
        onLog("turnable: запущен, слушает \(listenAddress)")
    }

    func stop() {
        guard running else { return }
        var error: NSError?
        let ok = LibboxTurnableStop(&error)
        if ok {
            onLog("turnable: остановлен")
        } else {
            onLog("turnable: ошибка остановки — \(error?.localizedDescription ?? "?")")
        }
        running = false
        ready = false
        peers = 0
        wantedPeers = 0
        firstPeerAt = nil
        listenAddress = ""
        LibboxTurnableSetLogSink(nil)
    }

    private static func raise(_ ok: Bool, _ error: NSError?) throws {
        guard !ok else { return }
        let ns = error ?? NSError(domain: "warden.turnable", code: -1,
                                  userInfo: [NSLocalizedDescriptionKey: "неизвестная ошибка"])
        throw NSError(domain: "warden.turnable", code: ns.code,
                      userInfo: [NSLocalizedDescriptionKey: "Turnable: \(ns.localizedDescription)"])
    }

    // MARK: - LibboxLibboxLogSinkProtocol

    func writeLog(_ message: String?) {
        guard let message, !message.isEmpty else { return }
        // Транспорт продолжает читать свой UDP-сокет, когда ядро его уже закрыло, и на каждую
        // попытку пишет «socket is not connected». Диагностической ценности нет, а в журнале
        // такие строки шли пачками по тысяче в секунду и вытесняли всё остальное.
        if message.contains("udp read failed") || message.contains("socket is not connected") {
            return
        }
        // Готовность — по пулу пиров, а не по первому пиру: в момент `first peer connected`
        // пути ещё добавляются, и первый WG-хендшейк, ушедший туда же, теряется.
        // Квота VK: новую релей-сессию не выдали — не таймаут, а отказ; помогает
        // только пауза ~2 минуты (старые аллокации живут ~10 минут).
        if !quotaExhausted, TurnableLog.quotaDenied(message) {
            quotaExhausted = true
        }
        if let seen = TurnableLog.peers(in: message) {
            peers = seen.peers
            if seen.wanted > 0 { wantedPeers = seen.wanted }
            if firstPeerAt == nil, message.contains("first peer connected") { firstPeerAt = Date() }
            if !ready, wantedPeers > 0, peers >= wantedPeers { ready = true }
            // Пул распался в ноль при живом инстансе: `ready` больше не значит «живой» —
            // проба ушла бы в пустоту. Сбрасываем, чтобы проба пошла на перезапуск.
            if ready, peers == 0 { ready = false }
        }
        onLog("turnable: \(message)")
    }
}
