import Libbox
import NetworkExtension
import SwiftUI
import UserNotifications

/// Управление VPN-профилем: создаёт конфигурацию провайдера, стартует и останавливает туннель.
@MainActor
final class TunnelController: ObservableObject {
    @Published private(set) var statusText = "Не настроено"
    @Published private(set) var isConnected = false
    /// Туннель в процессе поднятия. Нужен интерфейсу: иначе кнопка питания выглядит
    /// выключенной, пока VPN висит в «Подключение…», и нажать «отключить» негде.
    @Published private(set) var isConnecting = false
    @Published private(set) var busy = false
    @Published private(set) var coreVersion = "—"

    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?

    /// Пользователь сам выключил VPN. Пока он не включит его вручную, автоподключение
    /// при возврате в приложение молчит: раньше оно поднимало туннель снова, и выключить
    /// VPN можно было только до следующего открытия приложения. Хранится на диске —
    /// приложение система вправе выгрузить в любой момент.
    nonisolated static var userDisabled: Bool {
        get { UserDefaults.standard.bool(forKey: "tunnel.userDisabled") }
        set { UserDefaults.standard.set(newValue, forKey: "tunnel.userDisabled") }
    }

    init() {
        coreVersion = LibboxVersion()
        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshStatus() }
        }
        Task { await reload() }
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Принудительное обновление состояния: по возврату в приложение уведомления
    /// о смене статуса не приходят — статус не менялся, пока приложение не работало.
    func refreshNow() {
        Task { @MainActor in
            await reload()
            refreshStatus()
        }
    }

    func reload() async {
        #if CONTAINER
        // В сборке для LiveContainer прав на сетевой туннель нет вообще:
        // не трогаем NETunnelProviderManager, чтобы не ловить системные ошибки.
        return
        #else
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            manager = managers.first
            refreshStatus()
        } catch {
            statusText = "Ошибка загрузки профиля: \(error.localizedDescription)"
        }
        #endif
    }

    /// `config` — готовый конфиг sing-box. Без него поднимаем P0-заглушку
    /// (tun + direct): это только проверка, что дескриптор utun доходит до ядра.
    private var autoConnectInFlight = false

    func toggle(config: String? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        // Живой статус важнее локального флага: после возврата в приложение он
        // может быть устаревшим, и мы поднимали второй туннель поверх работающего —
        // iOS в ответ убивал старый с «заменён новым подключением».
        await reload()
        // Любое живое состояние сессии — тап пользователя означает «выключить».
        // Раньше при «connecting» мы просто выходили, и застрявший в бесконечном
        // «Подключение…» туннель нельзя было выключить кнопкой вовсе.
        let live = manager?.connection.status
        if isConnected || isConnecting || live == .connecting || live == .reasserting || live == .disconnecting {
            userStopped = true
            Self.userDisabled = true
            TunnelLog.write("toggle: выключаю VPN (статус \(live?.rawValue ?? -1))")
            // Сначала сохраняем «по требованию = выключено», и только потом гасим сессию.
            // Флаг, выставленный лишь в памяти, системе не виден: на сохранённых
            // правилах iOS видит остановленный туннель и тут же поднимает его снова —
            // отсюда «не выключается, переподключается сам». Сохранение занимает
            // доли секунды; даже если оно перезапустит «connecting», следом идёт stop.
            manager?.isOnDemandEnabled = false
            do {
                try await manager?.saveToPreferences()
            } catch {
                TunnelLog.write("toggle: не сохранил onDemand=выкл — \(Self.describe(error))")
            }
            manager?.connection.stopVPNTunnel()
            // Страховка: если после остановки система всё же подняла туннель по правилам
            // (сохранение не успело или не прошло), гасим ещё раз и повторяем сохранение.
            Task { [weak self] in
                guard let self else { return }
                _ = await self.waitUntilDisconnected(timeout: 5)
                if self.manager?.isOnDemandEnabled != false {
                    self.manager?.isOnDemandEnabled = false
                    try? await self.manager?.saveToPreferences()
                }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await self.reload()
                if let status = self.manager?.connection.status,
                   status == .connecting || status == .connected || status == .reasserting,
                   Self.userDisabled {
                    TunnelLog.write("toggle: туннель поднялся снова после выключения — гашу повторно")
                    self.manager?.isOnDemandEnabled = false
                    try? await self.manager?.saveToPreferences()
                    self.manager?.connection.stopVPNTunnel()
                }
            }
            return
        }
        // Явное включение (кнопка, тап по серверу) снимает запрет на автоподключение.
        Self.userDisabled = false
        do {
            let manager = try await prepareManager(config: config)
            // Повторная проверка после подготовки: пользователь мог нажать дважды.
            let live = manager.connection.status
            if live == .connected || live == .connecting || live == .reasserting {
                TunnelLog.write("toggle: туннель уже поднимается (\(live.rawValue)) — второй старт не нужен")
                return
            }
            try manager.connection.startVPNTunnel()
        } catch {
            let described = Self.describe(error)
            statusText = "Ошибка запуска: \(described)"
            TunnelLog.write("start failed: \(described)")
        }
    }

    /// Автоподключение: только поднимает туннель и никогда его не гасит.
    ///
    /// `toggle` переключает: если к моменту вызова туннель уже поднялся, он его выключает
    /// и ставит `userDisabled`. Автоподключение зовётся из `.task` и из смены scenePhase
    /// почти одновременно, а подготовка конфига занимает секунды — вторая копия успевала
    /// застать уже «Подключено» и убивала только что поднятый туннель («жил 5 с,
    /// выключен пользователем»), после чего флаг запрещал автоподключению работать вовсе.
    func connectIfIdle(config: String) async {
        guard !busy, !autoConnectInFlight else { return }
        autoConnectInFlight = true
        busy = true
        defer { busy = false; autoConnectInFlight = false }
        await reload()
        if let live = manager?.connection.status,
           live == .connected || live == .connecting || live == .reasserting {
            return
        }
        do {
            let manager = try await prepareManager(config: config)
            // Пока готовили конфиг, туннель могли поднять другим путём — не трогаем.
            let live = manager.connection.status
            if live == .connected || live == .connecting || live == .reasserting { return }
            try manager.connection.startVPNTunnel()
        } catch {
            let described = Self.describe(error)
            statusText = "Ошибка запуска: \(described)"
            TunnelLog.write("start failed: \(described)")
        }
    }

    /// Последняя ошибка старта из журнала расширения — показываем её в карточке,
    /// иначе причина видна только в журнале и непонятно, что делать.
    func lastTunnelError() -> String? {
        for line in TunnelLog.read().split(separator: "\n").reversed() where line.contains("startTunnel: failed") {
            if let range = line.range(of: "startTunnel: failed — ") {
                return String(line[range.upperBound...])
            }
            return String(line)
        }
        return nil
    }

    /// Перезапуск с новым конфигом: расширение читает `providerConfiguration` только
    /// при старте, поэтому правку маршрутизации иначе не применить к живому туннелю.
    ///
    /// Порядок принципиален: сначала аккуратно гасим сессию и ждём Disconnected,
    /// и только потом сохраняем новый конфиг. Сохранение на подключённой сессии
    /// iOS воспринимает как смену конфига и убивает расширение без stopTunnel —
    /// источник «тихих» перезапусков и умирания нового процесса на полуслове.
    func restart(with config: String) async {
        guard !busy, isActive else { return }
        busy = true
        defer { busy = false }
        // Перезапуск по своей инициативе (смена конфига): падение туннеля тут —
        // не «упал сам», уведомление не нужно. Снимется при следующем подключении.
        userStopped = true
        if manager?.connection.status == .connected || manager?.connection.status == .connecting {
            manager?.isOnDemandEnabled = false
            manager?.connection.stopVPNTunnel()
            // Ждём именно `.disconnected`: `.disconnecting` ещё не конец, и сохранение
            // настроек поверх гаснущей сессии давало «заменён новым подключением».
            let stopped = await waitUntilDisconnected(timeout: 10)
            TunnelLog.write(stopped
                ? "restart: сессия остановлена, применяю новый конфиг"
                : "restart: сессия не остановилась за 10 с — продолжаю")
        }
        do {
            guard let manager else { return }
            if let proto = manager.protocolConfiguration as? NETunnelProviderProtocol {
                var stored = proto.providerConfiguration ?? [:]
                stored[Shared.configKey] = config
                proto.providerConfiguration = stored
                manager.protocolConfiguration = proto
            }
            // «Держать соединение» возвращаем по настройке: раньше перезапуск навсегда
            // оставлял on-demand выключенным, и после него туннель сам уже не поднимался.
            let keep = UserDefaults.standard.object(forKey: "prefs.keepConnected") as? Bool ?? false
            manager.isOnDemandEnabled = keep
            manager.onDemandRules = keep ? [NEOnDemandRuleConnect()] : []
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
            // С включённым on-demand система могла поднять туннель сама: второй старт не нужен.
            let live = manager.connection.status
            if live == .disconnected || live == .invalid {
                try manager.connection.startVPNTunnel()
                TunnelLog.write("restart: конфиг обновлён, туннель перезапущен")
            } else {
                TunnelLog.write("restart: конфиг обновлён, туннель уже поднимается (\(live.rawValue))")
            }
        } catch {
            TunnelLog.write("restart failed: \(Self.describe(error))")
        }
    }

    /// Ждём, пока iOS реально погасит сессию. `.disconnecting` — ещё не конец: стартовать
    /// и сохранять настройки можно только с `.disconnected`. false — не дождались.
    @discardableResult
    func waitUntilDisconnected(timeout: TimeInterval = 10) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            await reload()
            let status = manager?.connection.status
            if status == nil || status == .disconnected || status == .invalid { return true }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return false
    }

    /// Домен и код важны: именно они отличают «нет entitlement Network Extension»
    /// от «не зарегистрирован провайдер» и от обычной ошибки конфигурации.
    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.localizedDescription) [\(ns.domain) \(ns.code)]"
    }

    /// Любое активное состояние, включая «подключается» и «отключается».
    var isActive: Bool { isConnected || isConnecting }

    /// Системный туннель на ядре Xray (XHTTP). Расширение в этом режиме поднимает Xray
    /// и не поднимает sing-box: два ядра в памяти одновременно не живут.
    func toggleXray(link: String) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        if isConnected || isConnecting {
            manager?.isOnDemandEnabled = false
            try? await manager?.saveToPreferences()
            userStopped = true
            Self.userDisabled = true
            manager?.connection.stopVPNTunnel()
            return
        }
        Self.userDisabled = false
        do {
            let manager = try await prepareManager(core: "xray", xrayLink: link)
            do {
                try manager.connection.startVPNTunnel()
            } catch {
                // Неудачный старт не должен оставлять систему в половинчатом состоянии.
                manager.connection.stopVPNTunnel()
                throw error
            }
        } catch {
            let described = Self.describe(error)
            statusText = "Ошибка запуска: \(described)"
            TunnelLog.write("xray start failed: \(described)")
        }
    }

    private func prepareManager(config: String? = nil, core: String = "singbox",
                                xrayLink: String? = nil) async throws -> NETunnelProviderManager {
        let payload = (config?.isEmpty == false ? config : nil) ?? P0Config.json
        P0Config.prepareInContainer()
        // Журнал больше не чистим: строка о смерти прошлого туннеля — единственный след
        // причины, и стирать её при следующем запуске нельзя. Файл ротируется по размеру.
        TunnelLog.write("config: " + (config == nil ? "P0-заглушка" : "профиль, \(payload.count) байт)"))

        let manager = self.manager ?? NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = Shared.tunnelBundleID
        proto.serverAddress = "127.0.0.1"
        // Журнал ядра: как в Throne — по умолчанию только предупреждения и ошибки.
        // Подробный режим включается тумблером в настройках и живёт до перезапуска туннеля.
        let level = UserDefaults.standard.bool(forKey: "prefs.coreDebug") ? "debug" : "warn"
        if core == "xray", let link = xrayLink {
            // sing-box конфиг тут не нужен: расширение соберёт конфиг Xray само.
            proto.providerConfiguration = [Shared.coreKey: "xray", Shared.xrayLinkKey: link,
                                           Shared.logLevelKey: level]
        } else {
            proto.providerConfiguration = [Shared.configKey: payload, Shared.logLevelKey: level]
        }
        manager.protocolConfiguration = proto
        manager.localizedDescription = "Warden"
        manager.isEnabled = true
        // Always-on выключен по умолчанию: с NEOnDemandRuleConnect iOS поднимает туннель
        // сам при любой сети, и отладка превращается в борьбу с автозапуском.
        // Кому нужно — включает «Держать соединение» в настройках.
        // `disconnectOnSleep` по умолчанию false, но выставляем явно: иначе iOS
        // может погасить туннель при блокировке экрана.
        proto.disconnectOnSleep = false
        let keep = UserDefaults.standard.object(forKey: "prefs.keepConnected") as? Bool ?? false
        manager.isOnDemandEnabled = keep
        manager.onDemandRules = keep ? [NEOnDemandRuleConnect()] : []
        TunnelLog.write("onDemand: \(keep ? "вкл" : "выкл")")
        do {
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        } catch {
            TunnelLog.write("saveToPreferences failed: \(Self.describe(error))")
            throw error
        }
        self.manager = manager
        refreshStatus()
        return manager
    }

    /// Команда расширению: пинг, переключение выхода, снимок трафика. Ответ — разобранный JSON.
    ///
    /// До loopback расширения из приложения не достучаться (свой сетевой стек), поэтому
    /// всё, что нужно от живого ядра, запрашивается сообщением через системный канал.
    func send(_ command: [String: Any], timeout: TimeInterval = 10) async -> [String: Any]? {
        guard let session = manager?.connection as? NETunnelProviderSession,
              let data = try? JSONSerialization.data(withJSONObject: command) else { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<[String: Any]?, Never>) in
            let lock = NSLock()
            var finished = false
            func finish(_ value: [String: Any]?) {
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return }
                finished = true
                continuation.resume(returning: value)
            }
            do {
                try session.sendProviderMessage(data) { reply in
                    guard let reply,
                          let object = (try? JSONSerialization.jsonObject(with: reply)) as? [String: Any]
                    else { finish(nil); return }
                    finish(object)
                }
            } catch {
                finish(nil)
            }
            // Расширение могло не ответить: не держим экран в ожидании.
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    /// Пинг сервера через расширение: задержка в миллисекундах или nil.
    func ping(tag: String, url: String, timeoutMS: Int) async -> Int? {
        let reply = await send(["cmd": "ping", "tag": tag, "url": url, "timeout": timeoutMS])
        guard let delay = reply?["delay"] as? Int, delay > 0 else { return nil }
        return delay
    }

    /// Переключить выход в селекторе расширения — без перезапуска туннеля.
    @discardableResult
    func switchServer(tag: String, selector: String? = nil) async -> Bool {
        var command: [String: Any] = ["cmd": "switch", "tag": tag]
        if let selector, !selector.isEmpty { command["selector"] = selector }
        let reply = await send(command)
        let ok = reply?["ok"] as? Bool ?? false
        if !ok {
            let reason = reply?["error"] as? String ?? "селектор не принял тег"
            TunnelLog.write("переключение: \(tag) не принят — \(reason)")
        }
        return ok
    }

    /// Туннель упал сам (не мы его выключили) — предупреждаем пользователя.
    private var wasConnected = false
    private var userStopped = false

    private func notifyDrop() {
        guard UserDefaults.standard.object(forKey: "prefs.notifyTunnelDrop") as? Bool ?? true else { return }
        // Приложение на экране = пользователь сам орудует тумблером (настройки iOS,
        // шторка) — «упал сам» тут почти всегда его же действие, не пугаем.
        if UIApplication.shared.applicationState == .active { return }
        let content = UNMutableNotificationContent()
        content.title = "Warden"
        content.body = "Системный VPN отключился. Откройте приложение, чтобы поднять его снова."
        content.sound = .default
        let request = UNNotificationRequest(identifier: "warden.tunnelDrop." + UUID().uuidString,
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private func refreshStatus() {
        guard let connection = manager?.connection else {
            statusText = "Профиль не создан"
            isConnected = false
            isConnecting = false
            return
        }
        switch connection.status {
        case .invalid: statusText = "Профиль недействителен"
        case .disconnected: statusText = "Отключено"
        case .connecting: statusText = "Подключение…"
        case .connected: statusText = "Подключено"
        case .reasserting: statusText = "Переподключение…"
        case .disconnecting: statusText = "Отключение…"
        @unknown default: statusText = "Неизвестный статус"
        }
        let connected = connection.status == .connected
        isConnecting = connection.status == .connecting || connection.status == .reasserting
        LinkState.shared.tunnelConnected = connected
        // Приложение читает Clash API по этому признаку: у туннеля свой порт.
        UserDefaults.standard.set(connected, forKey: "tunnel.active")
        // `.reasserting` — переезд на другую сеть, а не обрыв: «VPN отключился» тут
        // был ложным и выглядел как самопроизвольный перезапуск.
        if connection.status != .reasserting {
            if wasConnected, !connected, !userStopped {
                notifyDrop()
            }
            if connected { userStopped = false }
            wasConnected = connected
        }
        isConnected = connected
    }
}
