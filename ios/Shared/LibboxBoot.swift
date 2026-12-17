import Foundation
import Libbox

/// Запуск command server из libbox с обходом лимита длины unix-сокета.
///
/// По умолчанию libbox слушает `unix:<basePath>/command.sock`. Путь unix-сокета ограничен
/// примерно 104 байтами (`sun_path`), а внутри вложенных контейнеров — например, в LiveContainer —
/// реальный путь до `Library/Application Support/libbox/` уже длиннее. `bind` возвращает
/// `invalid argument`, и ядро не стартует вовсе.
///
/// Поэтому просим у libbox TCP-порт на loopback: `commandServerListenPort != 0` переключает
/// `CommandServer.Start()` на `127.0.0.1:<port>`. Порты перебираем, чтобы не упасть на занятом.
enum LibboxBoot {
    /// Кандидаты для control-порта (loopback, только внутри процесса).
    static let candidatePorts: [Int32] = [9101, 9102, 9103, 9104]

    struct BootError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func start(
        base: URL,
        working: URL,
        temp: URL,
        debug: Bool,
        oomKiller: Bool = true,
        platform: LibboxPlatformInterfaceProtocol & LibboxCommandServerHandlerProtocol
    ) throws -> LibboxCommandServer {
        var lastError: Error?
        for port in candidatePorts {
            do {
                try setup(base: base, working: working, temp: temp, debug: debug, port: port,
                          oomKiller: oomKiller)
                var serverError: NSError?
                guard let server = LibboxNewCommandServer(platform, platform, &serverError) else {
                    throw serverError ?? BootError(message: "не удалось создать command server")
                }
                try server.start()
                return server
            } catch {
                lastError = error
                continue
            }
        }
        throw lastError ?? BootError(message: "не удалось запустить command server")
    }

    private static func setup(base: URL, working: URL, temp: URL, debug: Bool, port: Int32,
                              oomKiller: Bool = true) throws {
        for url in [base, working, temp] {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let options = LibboxSetupOptions()
        options.basePath = base.path
        options.workingPath = working.path
        options.tempPath = temp.path
        options.logMaxLines = 2000
        options.debug = debug
        // Loopback на iOS общий для всех приложений: с пустым секретом любое из них
        // могло ходить в gRPC command server. Клиентов libbox в проекте нет
        // (приложение говорит с ядром через Clash API), так что секрет ничего не ломает.
        options.commandServerSecret = ClashSecret.value
        options.commandServerListenPort = port
        // OOM-killer форка: жёсткий memory limit для Go + агрессивный GC.
        // Без него Go растёт свободно, расширение долетает до ~50 МБ —
        // потолка iOS — и убивается молча, без stopTunnel (перезапуски «вечно»).
        // Важно: в режиме NetworkExtension убийца форка использует собственный
        // фиксированный лимит 50 МБ и срабатывает с запасом 5 МБ (≈45 МБ):
        // освобождает память, затем сбрасывает сеть и закрывает все соединения.
        // Значение ниже влияет только на мягкий предел GC (GOMEMLIMIT ≈ 30 МБ).
        // В ядре приложения (не расширение) убийца не нужен: там висит весь список
        // серверов и рулсеты, в логе 1252 он при каждом старте проверки писал
        // «memory threshold reached, usage: 112 MB, limit: 40 MB, resetting network»
        // и рвал соединения. Расширению — по-прежнему включён.
        options.oomKillerEnabled = oomKiller
        options.oomMemoryLimit = 40 * 1024 * 1024

        var setupError: NSError?
        _ = LibboxSetup(options, &setupError)
        if let setupError {
            throw setupError
        }
    }
}
