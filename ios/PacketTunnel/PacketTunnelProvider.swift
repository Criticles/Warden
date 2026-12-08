import Darwin
import Libbox
import NetworkExtension
import UserNotifications

/// Системный VPN. Вся работа с ядром — здесь: setup libbox, command server, запуск сервиса.
/// Настройки туннеля (адреса, маршруты, DNS) собирает PlatformInterface по запросу самого ядра.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private var platform: PlatformInterface?
    private var commandServer: LibboxCommandServer?
    /// Пульс расширения: по нему видно, когда туннель «уснул» и убила ли его система.
    private var heartbeat: DispatchSourceTimer?
    /// Снимок трафика для приложения: пишем в App Group каждые две секунды.
    private var statsTimer: DispatchSourceTimer?
    /// Сторож обрыва: живёт в расширении, поэтому работает и с погашенным экраном.
    private var watchdogTask: Task<Void, Never>?
    /// Мёртвые серверы и счётчик «ожил подряд» — для уведомления о возврате.
    private static var deadSince: [String: Date] = [:]
    private static var aliveStreak: [String: Int] = [:]
    private static let deadLock = NSLock()
    private var recoveryTask: Task<Void, Never>?
    private var startedAt = Date()
    /// Последний рабочий конфиг: по нему поднимаем сервис заново, если ядро зависло.
    private var lastConfig = ""
    private var coreFailures = 0
    private var coreRestarts = 0
    /// Наблюдение за связью через VPN: сообщаем, когда она пропала и вернулась.
    private var signalTask: Task<Void, Never>?
    /// После серии перезапусков ядро больше не трогаем до нового подключения.
    private var coreRestartDisabled = false
    /// Замок на перебор серверов: монитор связи и сторож трафика не должны
    /// переключать параллельно — иначе двойные пробы и гонка за селектор.
    private let failoverGate = FailoverGate()
    /// Момент последней смены сети: после неё пробы врут, решения откладываем.
    private var lastNetChangeAt = Date.distantPast
    /// Фаза жизненного цикла: iOS может вызвать `startTunnel` повторно, пока
    /// предыдущий старт ещё идёт (приложение сохранило preferences с onDemand).
    /// Без фазы поднимались два ядра и два utun в одном процессе.
    private enum TunnelPhase { case idle, starting, started }
    private var phase: TunnelPhase = .idle

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        TunnelLog.write("startTunnel: begin")
        // Повторный вызов, пока предыдущий старт не завершился: гасим недостроенное
        // начисто — задачи мониторов, сервис, Xray. Новый вызов несёт более свежий
        // конфиг, и два ядра в одном процессе нам ни к чему.
        if phase != .idle {
            TunnelLog.write("startTunnel: повторный вызов — гашу предыдущий запуск и стартую заново")
            teardownCore()
        }
        phase = .starting
        // Ядро стартуем на своей очереди. Внутри openTun ждём колбэк
        // setTunnelNetworkSettings, а он приходит на очередь провайдера: если
        // стартовать в ней, получаем взаимную блокировку и «Подключение…» навсегда.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else {
                completionHandler(nil)
                return
            }
            do {
                // XHTTP-профили sing-box не умеют: там расширение поднимает Xray,
                // а sing-box в это время не стартует — в памяти одно ядро.
                if let link = self.xrayLink(), !link.isEmpty {
                    // Любая ошибка в этом режиме оставляет маршруты «всё в туннель»:
                    // если их не снять, телефон остаётся без интернета, хотя VPN «не подключён».
                    do {
                        let opened = try XrayTunnel.open(provider: self)
                        _ = try XrayTunnel.start(link: link, fd: opened.fd, interfaceName: opened.name)
                    } catch {
                        XrayTunnel.reset(provider: self)
                        throw error
                    }
                } else {
                    try self.setupCore()
                    let config = try self.resolveConfig(options: options)
                    self.lastConfig = config
                    // Первый старт иногда срывается на гонке за портом Clash API
                    // (ядро приложения гасится не мгновенно). Одна повторная попытка
                    // через полсекунды снимает этот сбой — туннель не падает.
                    do {
                        try self.startService(config: config)
                    } catch {
                        TunnelLog.write("startService не удался (\(Self.describe(error))), повтор")
                        Thread.sleep(forTimeInterval: 0.5)
                        try self.startService(config: config)
                    }
                }
                self.startedAt = Date()
                self.phase = .started
                self.startHeartbeat()
                self.startStats()
                self.startWatchdog()
                self.startRecovery()
                self.startSignalMonitor()
                TunnelLog.write("startTunnel: service started, libbox \(LibboxVersion()), память \(Self.footprintMB) МБ")
                completionHandler(nil)
            } catch {
                TunnelLog.write("startTunnel: failed — \(error.localizedDescription)")
                self.phase = .idle
                completionHandler(error)
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        heartbeat?.cancel()
        heartbeat = nil
        statsTimer?.cancel()
        statsTimer = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        signalTask?.cancel()
        signalTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        Self.deadLock.lock()
        Self.deadSince.removeAll()
        Self.aliveStreak.removeAll()
        Self.deadLock.unlock()
        TunnelStats.clear()
        phase = .idle
        let lived = Int(Date().timeIntervalSince(startedAt))
        TunnelLog.write("stopTunnel: \(Self.stopReasonText(reason)) (\(reason.rawValue)), "
            + "жил \(lived) с, память \(Self.footprintMB) МБ")
        XrayTunnel.stop()
        commandServer?.close()
        commandServer = nil
        platform = nil
        completionHandler()
    }

    /// Погасить всё от предыдущего запуска: задачи мониторов, сервис ядра, Xray.
    /// Без этого повторный `startTunnel` оставлял жить старые heartbeat/watchdog
    /// (они дёргали новое ядро) и второй utun с вторым Clash API.
    private func teardownCore() {
        heartbeat?.cancel()
        heartbeat = nil
        statsTimer?.cancel()
        statsTimer = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        signalTask?.cancel()
        signalTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        Self.deadLock.lock()
        Self.deadSince.removeAll()
        Self.aliveStreak.removeAll()
        Self.deadLock.unlock()
        XrayTunnel.stop()
        commandServer?.close()
        commandServer = nil
        platform = nil
    }

    /// Причина остановки туннеля человеческим языком: `reason 10` ничего не говорит,
    /// а это самое важное, что остаётся в журнале после обрыва.
    private static func stopReasonText(_ reason: NEProviderStopReason) -> String {
        // По rawValue, а не по именам случаев: часть значений (например, 10 —
        // «заменён новым подключением») в SDK не объявлена и не компилируется.
        switch reason.rawValue {
        case 0: return "без причины"
        case 1: return "выключен пользователем"
        case 2: return "ядро/провайдер упал"
        case 3: return "нет сети"
        case 4: return "сеть сменилась и не восстановилась"
        case 5: return "расширение отключено системой"
        case 6: return "отменена авторизация"
        case 7: return "ошибка конфигурации"
        case 8: return "закрыт по простою"
        case 9: return "конфигурация удалена"
        case 10: return "заменён новым подключением"
        default: return "система остановила туннель"
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        let request = String(data: messageData, encoding: .utf8) ?? ""
        if request == "log" {
            completionHandler?(Data(TunnelLog.read().utf8))
            return
        }
        if request == "version" {
            completionHandler?(Data(LibboxVersion().utf8))
            return
        }
        // Команды приложения: пинг, переключение сервера, снимок трафика.
        guard let object = (try? JSONSerialization.jsonObject(with: messageData)) as? [String: Any],
              let command = object["cmd"] as? String else {
            completionHandler?(nil)
            return
        }
        Task {
            let reply = await self.perform(command, object)
            completionHandler?(reply)
        }
    }

    // MARK: - Пульс и память

    /// Раз в минуту пишем в общий лог, что расширение живо и сколько занимает.
    /// Если запись оборвалась, а stopTunnel не отметился — значит расширение убила система.
    private func startHeartbeat() {
        heartbeat?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "throne.heartbeat"))
        timer.schedule(deadline: .now() + 60, repeating: 60)
        timer.setEventHandler {
            let lived = Int(Date().timeIntervalSince(self.startedAt))
            let files = Self.openFileCount
            TunnelLog.write("alive: \(lived) с, память \(Self.footprintMB) МБ, FD \(files)")
            // Файловые дескрипторы — второй лимит расширения после памяти:
            // каждый поток через туннель это 2+ дескриптора. Исчерпание выглядит
            // как «too many open files» и хаотично ломает пробы и пинги.
            if files > 0, files >= Self.fileLimit * 7 / 10 {
                TunnelLog.write("FD \(files) из \(Self.fileLimit) — близко к лимиту")
            }
        }
        timer.resume()
        heartbeat = timer
    }

    /// Сколько дескрипторов открыто прямо сейчас (содержимое /dev/fd этого процесса).
    private static var openFileCount: Int {
        (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd"))?.count ?? -1
    }

    /// Жёсткий лимит дескрипторов: читается один раз при старте.
    private static let fileLimit: Int = {
        var limit = rlimit(cur: 0, max: 0)
        getrlimit(RLIMIT_NOFILE, &limit)
        return Int(limit.rlim_max)
    }()

    /// phys_footprint — то, что реально считает jetsam. Лимит расширения ~50 МБ.
    private static var footprintMB: Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Int(info.phys_footprint / 1_048_576)
    }

    // MARK: - Ядро

    /// Раз в две секунды собираем снимок для приложения: итоги, соединения, выбранный сервер.
    private func startStats() {
        statsTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "throne.stats"))
        timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            Task { await self?.refreshStats() }
        }
        timer.resume()
        statsTimer = timer
    }

    /// Уйти с текущего сервера на следующий по приоритету.
    ///
    /// Один и тот же путь для двух сторожей: тот, что смотрит на односторонний
    /// трафик, и тот, что проверяет связь по таймеру. Возвращает имена серверов.
    private func failoverFromCurrent(meta: TunnelMeta) async -> (from: String, to: String)? {
        guard let current = await ClashApi.selected(in: meta.selector) else { return nil }
        // Перебираем только серверы, которые пользователь указал в «Приоритете»:
        // остальные серверы пула сторож не трогает. Пустой список сюда не доходит —
        // оба монитора проверяют его раньше.
        // Перебираем только серверы, которые пользователь указал в «Приоритете»:
        // остальные серверы пула сторож не трогает. Пустой список сюда не доходит —
        // оба монитора проверяют его раньше.
        // Кандидата проверяем прямым TCP-пингом адреса — как «Пинг все»: на белых
        // списках и мобильном это стабильно работает, в отличие от полной пробы
        // через туннель. Не пингуется — пропускаем, живого выбираем.
        for candidate in meta.failoverPool where candidate != current {
            guard await Self.tcpAlive(candidate, meta: meta) else { continue }
            guard await ClashApi.select(tag: candidate, in: meta.selector) else { continue }
            Self.markDead(current)
            _ = await ClashApi.closeConnections(on: current)
            return (meta.names[current] ?? current, meta.names[candidate] ?? candidate)
        }
        return nil
    }

    /// Связь через VPN: раз в 45 секунд проба через выход активного сервера.
    ///
    /// Нужна, чтобы понимать, что происходит на самом деле: пропал интернет вообще,
    /// умер сервер или зависло ядро. Баннер приходит на смену состояния, а не по таймеру.
    private func startSignalMonitor() {
        signalTask?.cancel()
        signalTask = Task { [weak self] in
            var healthy = true
            /// Сколько проб подряд не прошло. Переключение — со второго провала.
            var failed = 0
            var networkWarnedAt = Date.distantPast
            var noServersWarnedAt = Date.distantPast
            var emptyPoolWarnedAt = Date.distantPast
            var lastProbeAt = Date.distantPast
            while !Task.isCancelled {
                // Пока всё хорошо — проверяем реже, чтобы не будить радио зря.
                // Связь пропала — каждые 10 секунд. Но если сеть сменилась
                // (появилась, пропала, Wi-Fi ↔ LTE), проверяем сразу: ждать
                // 15 секунд после появления сети бессмысленно.
                let sigBefore = Self.networkSignature()
                let wait = healthy ? 15 : 10
                var waited = 0.0
                while waited < Double(wait), !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    waited += 1
                    if Self.networkSignature() != sigBefore {
                        TunnelLog.write("связь: сеть изменилась (" + sigBefore + " → " + Self.networkSignature() + ")")
                        self?.lastNetChangeAt = Date()
                        break
                    }
                }
                if Task.isCancelled { return }
                guard let self, !Task.isCancelled else { return }
                guard let meta = TunnelMeta.read() else { continue }
                // Автопереход выключен — только наблюдаем, раз в минуту.
                let probeGap = meta.failoverEnabled ? 5.0 : 60.0
                guard Date().timeIntervalSince(lastProbeAt) >= probeGap else { continue }
                lastProbeAt = Date()
                let tag = await ClashApi.selected(in: meta.selector)
                    ?? meta.tags[meta.selectedID] ?? ""
                guard !tag.isEmpty else { continue }
                let alive: Bool
                if self.xrayLink() != nil {
                    // Xray-режим: Clash API нет — пробуем через локальный socks Xray.
                    let result = await Probe.timed(port: XrayConfig.socksPort, timeout: 10)
                    alive = result?.ok == true
                } else if let port = meta.ports[tag] {
                    alive = await Probe.timed(port: port, timeout: 4) != nil
                } else {
                    // Пробного входа нет (цепочка) — спрашиваем задержку у Clash API.
                    let millis = await ClashApi.delay(tag: tag,
                                                      url: "https://www.cloudflare.com/cdn-cgi/trace",
                                                      timeout: 5_000)
                    alive = millis != nil
                }
                let name = meta.names[tag] ?? tag

                if alive {
                    failed = 0
                    if !healthy {
                        healthy = true
                        TunnelLog.write("связь: вернулась (\(name))")
                        Self.notifyWatchdog(title: "Warden: VPN на связи",
                                            body: "Связь вернулась: \(name) отвечает", tag: tag)
                    }
                    continue
                }

                // Grace-период после смены сети или старта туннеля: первые секунды
                // пробы дают ложные провалы — не считаем их и решений не принимаем.
                if self.inNetGrace() { continue }

                failed += 1
                if healthy {
                    healthy = false
                    TunnelLog.write("связь: проба не прошла (\(name)) — повтор через 10 с")
                }
                guard failed >= 2 else { continue }

                // Xray-режим: селектора нет, переключать некому — сообщаем и
                // предлагаем выбрать другой сервер вручную.
                if self.xrayLink() != nil {
                    failed = 0
                    if Date().timeIntervalSince(networkWarnedAt) > 300 {
                        networkWarnedAt = Date()
                        TunnelLog.write("связь: XHTTP-сервер не отвечает — автопереход недоступен (Xray)")
                        Self.notifyWatchdog(title: "Warden: связь через VPN пропала",
                                            body: "\(name) не отвечает. XHTTP-серверы не переключаются автоматически — выбери другой сервер",
                                            tag: tag)
                    }
                    continue
                }

                // Защита от ложных срабатываний: сначала убеждаемся, что сеть
                // на телефоне вообще есть. Смена сервера при пропавшей сети
                // только рвёт соединения и прячет настоящую причину.
                guard Self.hasPhysicalNetwork() else {
                    failed = 0
                    if Date().timeIntervalSince(networkWarnedAt) > 300 {
                        networkWarnedAt = Date()
                        TunnelLog.write("связь: нет ни Wi-Fi, ни сотовой — переключение не нужно")
                        Self.notifyWatchdog(title: "Warden: нет сети",
                                            body: "Пропали и Wi-Fi, и сотовая — сервер тут ни при чём")
                    }
                    continue
                }

                guard meta.failoverEnabled else {
                    // Автопереход выключен: сообщаем, но ничего не меняем.
                    if Date().timeIntervalSince(networkWarnedAt) > 300 {
                        networkWarnedAt = Date()
                        TunnelLog.write("связь: \(name) не отвечает, автопереход выключен")
                        Self.notifyWatchdog(title: "Warden: связь через VPN пропала",
                                            body: "\(name) не отвечает. Автопереход выключен — сервер не меняю",
                                            tag: tag)
                    }
                    failed = 0
                    continue
                }

                // Приоритет пуст: сторож не знает, куда идти, и не должен трогать
                // случайные серверы подписки. Говорим об этом один раз в пять минут.
                guard !meta.failoverPool.isEmpty else {
                    failed = 0
                    if Date().timeIntervalSince(emptyPoolWarnedAt) > 300 {
                        emptyPoolWarnedAt = Date()
                        TunnelLog.write("связь: приоритет пуст — переключение не настроено")
                        Self.notifyWatchdog(title: "Warden: переключение не настроено",
                                            body: "\(name) не отвечает, а «Приоритет серверов» пуст — сторож не знает, куда переключаться")
                    }
                    continue
                }

                // Перебор уже идёт из другого монитора — второй ход пропускаем,
                // чтобы не плодить параллельные пробы и гонку за селектор.
                guard await self.failoverGate.tryEnter() else {
                    TunnelLog.write("связь: перебор уже идёт — пропускаю ход")
                    continue
                }
                let moved = await self.failoverFromCurrent(meta: meta)
                await self.failoverGate.exit()
                if let moved {
                    failed = 0
                    healthy = true
                    TunnelLog.write("связь: \(moved.from) не отвечает — переключился на \(moved.to)")
                    Self.notifyWatchdog(title: "Warden: смена сервера",
                                        body: "\(moved.from) не отвечает — переключился на \(moved.to)",
                                        tag: tag)
                } else {
                    failed = 0
                    // Обход списка не удался: сообщаем, но не чаще раза в пять минут,
                    // иначе при мёртвом пуле баннеры идут каждые 20 секунд.
                    if Date().timeIntervalSince(noServersWarnedAt) > 300 {
                        noServersWarnedAt = Date()
                        TunnelLog.write("связь: нет рабочих серверов в приоритете")
                        Self.notifyWatchdog(title: "Warden: похоже, проблема в сети",
                                            body: "Не отвечает ни текущий сервер, ни серверы из «Приоритета». Скорее всего дело в сети оператора, а не в серверах")
                    }
                }
            }
        }
    }

    /// Grace-период: сеть сменилась или туннель поднялся меньше 15 секунд назад.
    /// Первые секунды после такого пробы дают ложные провалы — решений не принимаем.
    private func inNetGrace() -> Bool {
        Date().timeIntervalSince(lastNetChangeAt) < 15 || Date().timeIntervalSince(startedAt) < 15
    }

    /// «Отпечаток» сети: какие физические интерфейсы подняты и с какими адресами.
    /// По нему видно, что связь появилась, пропала или переехала на другую сеть.
    static func networkSignature() -> String {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return "нет" }
        defer { freeifaddrs(head) }
        var parts: [String] = []
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            let flags = Int32(current.pointee.ifa_flags)
            let name = String(cString: current.pointee.ifa_name)
            let up = (flags & IFF_UP) != 0
            let loopback = (flags & IFF_LOOPBACK) != 0
            if up, !loopback, name.hasPrefix("en") || name.hasPrefix("pdp_ip") {
                parts.append(name)
            }
            pointer = current.pointee.ifa_next
        }
        return parts.isEmpty ? "нет" : parts.sorted().joined(separator: ",")
    }

    /// Есть ли у телефона живой физический канал: Wi-Fi (`en*`) или сотовая (`pdp_ip*`).
    /// Туннельные и служебные интерфейсы не считаем — это наши же utun.
    static func hasPhysicalNetwork() -> Bool {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return false }
        defer { freeifaddrs(head) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            let flags = Int32(current.pointee.ifa_flags)
            let name = String(cString: current.pointee.ifa_name)
            let up = (flags & IFF_UP) != 0
            let loopback = (flags & IFF_LOOPBACK) != 0
            if up, !loopback, current.pointee.ifa_addr != nil,
               name.hasPrefix("en") || name.hasPrefix("pdp_ip") {
                return true
            }
            pointer = current.pointee.ifa_next
        }
        return false
    }

    /// Ядро перестало отвечать? Туннель при этом «подключён», а трафика нет:
    /// это самый частый вид «VPN есть, интернета нет». Перезапускаем сервис
    /// по последнему конфигу, не трогая сам туннель и адреса/DNS.
    private func checkCoreHealth() async {
        guard !lastConfig.isEmpty, !coreRestartDisabled else { return }
        if await ClashApi.alive() {
            coreFailures = 0
            return
        }
        coreFailures += 1
        guard coreFailures >= 3 else { return }
        coreFailures = 0
        coreRestarts += 1
        TunnelLog.write("ядро не отвечает — перезапуск сервиса №\(coreRestarts)")
        Self.notifyWatchdog(title: "Warden: ядро зависло",
                            body: "Ядро не отвечало — поднимаю сервис заново")
        do {
            _ = try commandServer?.closeService()
            try startService(config: lastConfig)
            TunnelLog.write("ядро поднято заново, память \(Self.footprintMB) МБ")
        } catch {
            TunnelLog.write("перезапуск ядра не удался: \(Self.describe(error))")
        }
        // Сервер здесь не виноват: падает ядро, а не выход. Переключать сервер
        // бессмысленно — это рвёт рабочие соединения и прячет причину.
        // Вместо этого: пауза растёт, а после шести подряд перезапусков останавливаемся,
        // чтобы не крутиться в цикле, и говорим об этом прямо.
        if coreRestarts >= 6 {
            coreRestarts = 0
            coreRestartDisabled = true
            TunnelLog.write("ядро перезапускалось 6 раз — автоперезапуск приостановлен")
            Self.notifyWatchdog(title: "Warden: ядро падает",
                                body: "Автоперезапуск приостановлен после 6 попыток. Переподключите VPN — если повторится, пришлите журнал")
            return
        }
        let backoff = min(30, coreRestarts * 3)
        if backoff > 0 { Thread.sleep(forTimeInterval: TimeInterval(backoff)) }
    }

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.localizedDescription) [\(ns.domain) \(ns.code)]"
    }

    private func refreshStats() async {
        await checkCoreHealth()
        // Память у предела расширения — предупреждаем в журнале заранее,
        // а не по факту вылета туннеля системой.
        if Self.footprintMB >= 42 {
            TunnelLog.write("память расширения \(Self.footprintMB) МБ — близко к лимиту")
        }
        let snapshot = await ClashApi.snapshot()
        var stats = TunnelStats()
        stats.at = Date()
        // Память расширения: приложение показывает её в «Нагрузке», иначе лимит
        // iOS виден только по факту вылета туннеля.
        stats.memoryBytes = Int64(Usage.memoryBytes())
        stats.downTotal = snapshot.totals.download
        stats.upTotal = snapshot.totals.upload
        stats.connections = snapshot.list.map { item in
            var conn = TunnelStats.Conn()
            conn.id = item.id
            conn.host = item.host
            conn.ip = item.ip
            conn.port = item.port
            conn.source = item.source
            conn.network = item.network
            conn.proto = item.proto
            conn.process = item.process
            conn.rule = item.rule
            conn.rulePayload = item.rulePayload
            conn.chain = item.chain
            conn.upload = item.upload
            conn.download = item.download
            conn.start = item.start
            return conn
        }
        if let meta = TunnelMeta.read() {
            stats.tagNames = meta.names
            stats.selectedTag = meta.tags[meta.selectedID] ?? ""
        }
        if let now = await ClashApi.selected(in: stats.selector) {
            stats.selectedTag = now
        }
        TunnelStats.write(stats)
    }

    /// Сторож обрыва. Логика та же, что была в приложении, но живёт в процессе расширения:
    /// работает с погашенным экраном и не зависит от того, открыт ли экран «Серверы».
    private func startWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task {
            var streak = 0
            var previous: (up: Int64, down: Int64)?
            var checkedAt = Date.distantPast
            /// «Отпечаток» сети на прошлом ходе: смена сети обнуляет серию.
            var lastSignature = Self.networkSignature()
            var noteLogged = false
            /// Когда сторож ушёл с сервера, выбранного пользователем.
            var switchedAwayAt: Date?
            /// Сколько серверов подряд оказались нерабочими в текущем обходе.
            var deadRun = 0
            var deadReportedAt = Date.distantPast
            /// Какой сервер уже предложен к возврату: второй раз не надоедаем.
            var offeredTag = ""
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let meta = TunnelMeta.read(), meta.failoverEnabled,
                      !meta.failoverPool.isEmpty else { continue }
                let interval = TimeInterval(max(10, meta.failoverInterval))
                guard Date().timeIntervalSince(checkedAt) >= interval else { continue }
                checkedAt = Date()

                // Сеть сменилась — пробы врут: сбрасываем серию и ждём, пока устаканится.
                let signature = Self.networkSignature()
                if signature != lastSignature {
                    lastSignature = signature
                    lastNetChangeAt = Date()
                    streak = 0
                    TunnelLog.write("сторож: сеть изменилась — серия обрыва сброшена")
                }
                guard Date().timeIntervalSince(lastNetChangeAt) >= 15,
                      Date().timeIntervalSince(startedAt) >= 15 else { continue }

                let snapshot = await ClashApi.snapshot()
                let up = snapshot.totals.upload
                let down = snapshot.totals.download
                let last = previous
                previous = (up, down)
                guard let last else { continue }
                let sent = up - last.up
                let received = down - last.down
                if sent < 0 || received < 0 { continue }
                // Ничего не шло — судить не о чем: тишина не обрыв.
                if sent + received < 16_384 { continue }
                if sent > 0 && received > 0 {
                    streak = 0
                    noteLogged = false
                    deadRun = 0
                    continue
                }
                // Отправка тоже встала: это тишина или чистая загрузка (стрим,
                // скачивание), а не обрыв — судить о сервере по таким окнам нельзя.
                if sent == 0 {
                    streak = 0
                    continue
                }
                guard let current = await ClashApi.selected(in: "proxy") else { continue }

                // Через 10 минут после ухода проверяем сервер, выбранный пользователем.
                // Сам не переключаем: предлагаем вернуться кнопкой в уведомлении.
                let preferred = meta.tags[meta.selectedID] ?? ""
                if !preferred.isEmpty, preferred != current, preferred != offeredTag,
                   let away = switchedAwayAt, Date().timeIntervalSince(away) >= 600,
                   await Self.isAlive(tag: preferred, meta: meta) {
                    offeredTag = preferred
                    let name = meta.names[preferred] ?? preferred
                    TunnelLog.write("сторож: \(name) снова отвечает — предлагаю вернуться")
                    Self.notifyReturnOffer(name: name, tag: preferred)
                    continue
                }

                if await Self.isAlive(tag: current, meta: meta) {
                    if !noteLogged {
                        TunnelLog.write("сторож: " + current + " — трафик в одну сторону, сервер отвечает")
                        noteLogged = true
                    }
                    streak = 0
                    continue
                }
                streak += 1
                guard streak >= max(1, meta.failoverProbes) else { continue }
                streak = 0
                // Перебор уже идёт из другого монитора — второй ход пропускаем,
                // чтобы не плодить параллельные пробы и гонку за селектор.
                guard await failoverGate.tryEnter() else {
                    TunnelLog.write("сторож: перебор уже идёт — пропускаю ход")
                    continue
                }
                let moved = await failoverFromCurrent(meta: meta)
                await failoverGate.exit()
                if let moved {
                    TunnelLog.write("сторож: " + moved.from + " не отвечает — переключился на " + moved.to)
                    Self.notifyWatchdog(title: "Warden: смена сервера",
                                        body: "\(moved.from) не отвечает — переключился на \(moved.to)")
                    noteLogged = false
                    switchedAwayAt = switchedAwayAt ?? Date()
                    deadRun += 1
                    // Обошли весь пользовательский список и все молчат — говорим прямо.
                    if deadRun >= max(1, meta.failoverPool.count),
                       Date().timeIntervalSince(deadReportedAt) > 600 {
                        deadReportedAt = Date()
                        TunnelLog.write("сторож: все \(deadRun) серверов приоритета не отвечают")
                        Self.notifyWatchdog(title: "Warden: нет рабочих серверов",
                                            body: "Серверы из «Приоритета» молчат — ни один не отвечает. Проверьте сеть или зайдите в приложение")
                    }
                }
            }
        }
    }

    /// Прямой TCP-пинг адреса сервера — как «Пинг все» в приложении. Две попытки:
    /// разовый таймаут (радио спит, потеря пакета) не объявляет сервер мёртвым.
    /// Для UDP-протоколов (Hysteria2, WireGuard) TCP может не пройти — тогда
    /// проверяем старым способом, полной пробой через ядро.
    private static func tcpAlive(_ tag: String, meta: TunnelMeta) async -> Bool {
        guard let endpoint = meta.endpoints[tag] else {
            return await Self.isAlive(tag: tag, meta: meta)
        }
        let parts = endpoint.split(separator: "|")
        guard parts.count == 2, let port = Int(parts[1]) else {
            return await Self.isAlive(tag: tag, meta: meta)
        }
        let host = String(parts[0])
        if await TcpPing.measure(host: host, port: port, timeout: 10) != nil { return true }
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        return await TcpPing.measure(host: host, port: port, timeout: 10) != nil
    }

    /// Сервер отвечает? Сначала полная проба через его вход, иначе задержка через Clash API.
    /// Один провал не считаем: разовый таймаут не должен объявлять сервер мёртвым.
    /// После паузы пробуем ещё раз и только по двум молчаниям признаём мёртвым.
    /// Таймаут 10 с: на мобильном интернете и в зоне белых списков первый хендшейк
    /// через CDN-сервер легко живёт дольше 5 с — «пингуется вручную, а сторож
    /// не смог» именно из-за этого.
    private static func isAlive(tag: String, meta: TunnelMeta) async -> Bool {
        if await Self.aliveOnce(tag: tag, meta: meta) { return true }
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        return await Self.aliveOnce(tag: tag, meta: meta)
    }

    private static func aliveOnce(tag: String, meta: TunnelMeta) async -> Bool {
        if let port = meta.ports[tag] {
            let result = await Probe.timed(port: port, timeout: 10)
            return result?.ok == true
        }
        let delay = await ClashApi.delay(tag: tag, url: "https://1.1.1.1/cdn-cgi/trace", timeout: 10_000)
        return delay != nil
    }

    // MARK: - Возврат сервера

    private static func markDead(_ tag: String) {
        deadLock.lock()
        deadSince[tag] = Date()
        aliveStreak[tag] = 0
        deadLock.unlock()
    }

    /// Раз в полминуты проверяем, не ожили ли серверы, с которых ушёл сторож.
    /// Уведомляем, только если сервер молчал не меньше десяти минут и ответил дважды подряд.
    /// Схема возврата: через 10 минут после ухода проверяем сначала прежний
    /// выбранный сервер, затем пул сторожа по порядку. Первый живой (две пробы
    /// подряд) — предложение «снова отвечает» в уведомлении, само не переключает.
    /// Если весь пул молчит — пробуем XHTTP-кандидаты приоритета прямым TCP:
    /// на белых списках их адрес обычно доступен; живой — предлагаем выбрать
    /// вручную (раз в 10 минут, без автопереключения).
    private func startRecovery() {
        recoveryTask?.cancel()
        recoveryTask = Task {
            var xhttpOfferedAt = Date.distantPast
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let meta = TunnelMeta.read() else { continue }
                Self.deadLock.lock()
                let pending = Self.deadSince
                Self.deadLock.unlock()
                guard !pending.isEmpty else { continue }
                // Порядок проверки: прежний выбранный сервер, затем пул сторожа.
                var order: [String] = []
                if let preferred = meta.tags[meta.selectedID] { order.append(preferred) }
                for tag in meta.failoverPool where !order.contains(tag) { order.append(tag) }
                var returnedAny = false
                for tag in order {
                    guard let since = pending[tag],
                          Date().timeIntervalSince(since) >= 600 else { continue }
                    let alive = await Self.isAlive(tag: tag, meta: meta)
                    var returned = false
                    Self.deadLock.lock()
                    if alive {
                        let streak = (Self.aliveStreak[tag] ?? 0) + 1
                        Self.aliveStreak[tag] = streak
                        if streak >= 2 {
                            Self.deadSince.removeValue(forKey: tag)
                            Self.aliveStreak.removeValue(forKey: tag)
                            returned = true
                        }
                    } else {
                        Self.aliveStreak[tag] = 0
                    }
                    Self.deadLock.unlock()
                    if returned {
                        Self.notifyReturn(name: meta.names[tag] ?? tag, tag: tag)
                        returnedAny = true
                        break
                    }
                }
                if returnedAny || meta.xrayCandidates.isEmpty { continue }
                guard Date().timeIntervalSince(xhttpOfferedAt) >= 600 else { continue }
                for (name, payload) in meta.xrayCandidates {
                    guard let link = try? VLESSLink.parse(payload) else { continue }
                    let millis = await TcpPing.measure(host: link.host, port: link.port)
                    guard let millis else { continue }
                    xhttpOfferedAt = Date()
                    TunnelLog.write("возврат: XHTTP «\(name)» доступен (TCP \(millis) мс) — переключение вручную")
                    Self.notifyWatchdog(title: "Warden: XHTTP-сервер доступен",
                                        body: "Пул молчит, но «\(name)» пингуется (\(millis) мс). Выбери его в приложении",
                                        tag: name)
                    break
                }
            }
        }
    }

    /// Уведомление о событии сторожа: переключение сервера, перезапуск ядра.
    ///
    /// Расширение может показать баннер само, но система вправе его не пропустить —
    /// поэтому событие дублируется в App Group и попадёт в журнал приложения.
    private static var lastNotifyAt = Date.distantPast
    private static func notifyWatchdog(title: String, body: String, tag: String = "") {
        // Один баннер не чаще раза в минуту: при флаппинге иначе завалит экран.
        guard Date().timeIntervalSince(lastNotifyAt) > 60 else {
            TunnelLog.write("сторож: \(title) — \(body) (без баннера, слишком часто)")
            return
        }
        lastNotifyAt = Date()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: "warden.watchdog." + UUID().uuidString,
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                TunnelLog.write("уведомление: не показалось — " + error.localizedDescription)
            }
        }
        var event = TunnelEvent()
        event.at = Date()
        event.title = title
        event.body = body
        event.tag = tag
        TunnelEventsStore.append(event)
    }

    /// Предложение вернуться на сервер, выбранный пользователем: кнопка «Вернуться».
    ///
    /// Сами не переключаем — решение за человеком. Кнопка отправляет тег приложению,
    /// оно и меняет выход через селектор.
    private static func notifyReturnOffer(name: String, tag: String) {
        let content = UNMutableNotificationContent()
        content.title = "Warden: свой сервер снова работает"
        content.body = "«\(name)» отвечает. Вернуться на него?"
        content.sound = .default
        content.categoryIdentifier = "warden.switch"
        content.userInfo = ["tag": tag]
        let request = UNNotificationRequest(identifier: "warden.offer." + tag + "." + UUID().uuidString,
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                TunnelLog.write("уведомление: не показалось — " + error.localizedDescription)
            }
        }
        var event = TunnelEvent()
        event.at = Date()
        event.title = "Свой сервер снова работает"
        event.body = name + " — можно вернуться"
        event.tag = tag
        TunnelEventsStore.append(event)
    }

    /// Баннер «сервер вернулся». Из расширения система может его не показать —
    /// тогда событие останется в App Group и попадёт в журнал приложения.
    private static func notifyReturn(name: String, tag: String) {
        TunnelLog.write("возврат: " + name + " снова отвечает")
        let content = UNMutableNotificationContent()
        content.title = "Warden"
        content.body = "«" + name + "» снова отвечает"
        content.sound = .default
        let request = UNNotificationRequest(identifier: "throne.return." + tag + "." + UUID().uuidString,
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                TunnelLog.write("уведомление: не показалось — " + error.localizedDescription)
            }
        }
        var event = TunnelEvent()
        event.at = Date()
        event.title = "Сервер вернулся"
        event.body = name
        event.tag = tag
        TunnelEventsStore.append(event)
    }

    /// Команды приложения: пинг одного сервера, пинг всех, переключение выхода, снимок.
    private func perform(_ command: String, _ object: [String: Any]) async -> Data? {
        let target = object["url"] as? String ?? "https://1.1.1.1/cdn-cgi/trace"
        let timeout = object["timeout"] as? Int ?? 3000
        switch command {
        case "ping":
            let tag = object["tag"] as? String ?? ""
            let delay = await ClashApi.delay(tag: tag, url: target, timeout: timeout)
            return Self.json(["delay": delay ?? -1])
        case "pingAll":
            let tags = object["tags"] as? [String] ?? []
            var result: [String: Int] = [:]
            for tag in tags {
                if let delay = await ClashApi.delay(tag: tag, url: target, timeout: timeout) {
                    result[tag] = delay
                }
            }
            return Self.json(["delays": result])
        case "switch":
            let tag = object["tag"] as? String ?? ""
            let selector = object["selector"] as? String
                ?? TunnelMeta.read()?.selector ?? "proxy"
            let previous = await ClashApi.selected(in: selector)
            var ok = await ClashApi.select(tag: tag, in: selector)
            // Проверяем результат, а не только код ответа: селектор может
            // ответить 200 и оставить прежний выбор, если тега в нём нет.
            if ok {
                let now = await ClashApi.selected(in: selector)
                if let now, now != tag {
                    TunnelLog.write("переключение: селектор оставил \(now) вместо \(tag)")
                    ok = false
                }
            }
            // Соединения прежнего выхода закрываем после переключения: иначе
            // «застрявшие» сокеты продолжают висеть и тянуть новый сервер в никуда.
            if ok, let previous, previous != tag {
                let closed = await ClashApi.closeConnections(on: previous)
                if closed > 0 {
                    TunnelLog.write("переключение: закрыто \(closed) соединений на \(previous)")
                }
            }
            return ok ? Self.json(["ok": true])
                      : Self.json(["ok": false, "error": "селектор \(selector) не принял \(tag)"])
        case "probe":
            // Полная проба через пробный вход этого сервера: задержка, выходной IP и страна.
            let tag = object["tag"] as? String ?? ""
            guard let port = TunnelMeta.read()?.ports[tag] else {
                return Self.json(["ok": false, "error": "нет пробного входа"])
            }
            let seconds = max(2.0, Double(timeout) / 1000)
            let result = await Probe.timed(port: port, timeout: seconds)
            var reply: [String: Any] = ["ok": result?.ok == true]
            reply["millis"] = result?.millis ?? 0
            reply["ip"] = result?.ip ?? ""
            reply["country"] = result?.country ?? ""
            reply["countryCode"] = result?.countryCode ?? ""
            reply["error"] = result?.error ?? ""
            return Self.json(reply)
        case "speed":
            // Замер скорости через пробный вход конкретного сервера: выход не переключаем.
            let tag = object["tag"] as? String ?? ""
            guard let port = TunnelMeta.read()?.ports[tag] else {
                return Self.json(["ok": false, "error": "нет пробного входа"])
            }
            let url = object["url"] as? String ?? "https://speed.cloudflare.com/__down?bytes=10000000"
            let limit = max(10.0, Double(timeout) / 1000)
            let measured = await Self.measureSpeed(port: port, url: url, limit: limit)
            var reply: [String: Any] = ["ok": measured != nil]
            reply["mbps"] = measured?.mbps ?? 0
            reply["bytes"] = measured?.bytes ?? 0
            reply["seconds"] = measured?.seconds ?? 0
            return Self.json(reply)
        case "stats":
            await refreshStats()
            guard let url = TunnelStats.url, let data = try? Data(contentsOf: url) else { return nil }
            return data
        default:
            return nil
        }
    }

    /// Скачивание через локальный вход: меряем, сколько пришло за отведённое время.
    private static func measureSpeed(port: Int, url: String,
                                     limit: Double) async -> (mbps: Double, bytes: Int, seconds: Double)? {
        guard let target = URL(string: url) else { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = Probe.proxySettings(port: port)
        configuration.timeoutIntervalForRequest = limit
        configuration.timeoutIntervalForResource = limit
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration)
        let clock = Date()
        guard let (data, response) = try? await session.data(from: target),
              (response as? HTTPURLResponse)?.statusCode == 200,
              data.count > 50_000 else { return nil }
        let seconds = max(Date().timeIntervalSince(clock), 0.05)
        return (Double(data.count) * 8 / seconds / 1_000_000, data.count, seconds)
    }

    private static func json(_ object: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: object)
    }

    private func setupCore() throws {
        let container = Shared.containerURL ?? FileManager.default.temporaryDirectory
        let base = container.appendingPathComponent("libbox", isDirectory: true)
        let working = base.appendingPathComponent("working", isDirectory: true)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("libbox-temp", isDirectory: true)

        // Лимит памяти расширения раньше ставился через LibboxSetMemoryLimit(true);
        // в новом API этой функции нет — при необходимости передаётся в SetupOptions.

        // Лимит открытых файлов: у расширения он низкий, а каждый поток через туннель —
        // это 2+ дескриптора (входящий + исходящий), плюс QUIC-потоки и DNS-сокеты.
        // TikTok-трафик выедает лимит за минуты — дальше «too many open files»,
        // сломанные пробы и «пьяный» пинг. Поднимаем мягкий лимит до жёсткого.
        var fileLimit = rlimit(cur: 0, max: 0)
        getrlimit(RLIMIT_NOFILE, &fileLimit)
        if fileLimit.rlim_cur < fileLimit.rlim_max {
            fileLimit.rlim_cur = fileLimit.rlim_max
            setrlimit(RLIMIT_NOFILE, &fileLimit)
        }
        TunnelLog.write("setupCore: RLIMIT_NOFILE \(fileLimit.rlim_cur) (жёсткий \(fileLimit.rlim_max))")

        let platform = PlatformInterface(provider: self)
        self.platform = platform

        // Через LibboxBoot: control-сокет libbox переведён на loopback-TCP,
        // иначе unix-путь упирается в лимит sun_path.
        commandServer = try LibboxBoot.start(base: base, working: working, temp: temp,
                                             debug: true, platform: platform)
        TunnelLog.write("setupCore: command server started")
    }

    /// Режим Xray задаёт приложение: ядро и ссылку кладёт в providerConfiguration.
    private func xrayLink() -> String? {
        let stored = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration
        guard (stored?[Shared.coreKey] as? String) == "xray" else { return nil }
        return stored?[Shared.xrayLinkKey] as? String
    }

    /// Уровень журнала ядра в расширении всегда `warn`.
    ///
    /// Конфиг приходит из четырёх мест, и в некоторых уже стоит info/debug — тогда
    /// один сеанс даёт тысячи строк, журнал забивается и хвост с причиной смерти
    /// туннеля теряется. Ошибки и предупреждения при этом остаются.
    private func quietLog(_ json: String) -> String {
        guard !json.isEmpty,
              var config = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        else { return json }
        // Уровень приходит от приложения: warn по умолчанию, debug — если включён
        // «Подробный журнал». Так набор строк одинаковый при любом источнике конфига.
        let level = (protocolConfiguration as? NETunnelProviderProtocol)?
            .providerConfiguration?[Shared.logLevelKey] as? String ?? "warn"
        if level != "warn" {
            TunnelLog.write("журнал: уровень \(level) — включён подробный режим")
        }
        config["log"] = ["level": level, "timestamp": true]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return json }
        return text
    }

    private func resolveConfig(options: [String: NSObject]?) throws -> String {
        // После обновления приложения iOS селит его в новую папку (новый UUID в пути),
        // а сохранённый конфиг помнит старые абсолютные пути к rule-set'ам — ядро
        // падает с «no such file». Переписываем старый префикс на актуальный бандл.
        func fixStaleBundlePaths(_ config: String) -> String {
            let appRoot = Bundle.main.bundleURL
                .deletingLastPathComponent()   // .../Warden.app/PlugIns
                .deletingLastPathComponent()   // .../Warden.app
            let pattern = "/(?:private/)?var/containers/Bundle/Application/[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]-){11}[0-9A-Fa-f]{12}/Warden\\.app"
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return config }
            let range = NSRange(config.startIndex..., in: config)
            return regex.stringByReplacingMatches(in: config, range: range,
                                                  withTemplate: appRoot.path)
        }
        if let inline = options?[Shared.configKey] as? String, !inline.isEmpty {
            TunnelLog.write("config: из options")
            return quietLog(fixStaleBundlePaths(inline))
        }
        if let stored = (protocolConfiguration as? NETunnelProviderProtocol)?
            .providerConfiguration?[Shared.configKey] as? String, !stored.isEmpty {
            TunnelLog.write("config: из providerConfiguration")
            return quietLog(fixStaleBundlePaths(stored))
        }
        if let fromDisk = P0Config.loadFromContainer(), !fromDisk.isEmpty {
            TunnelLog.write("config: из App Group")
            return quietLog(fixStaleBundlePaths(fromDisk))
        }
        TunnelLog.write("config: не найден, беру встроенный P0")
        P0Config.prepareInContainer()
        return quietLog(P0Config.json)
    }

    private func startService(config: String) throws {
        guard let commandServer else {
            throw NSError(
                domain: "com.criticles.warden.tunnel",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "command server не создан"]
            )
        }
        try commandServer.startOrReloadService(config, options: LibboxOverrideOptions())
        TunnelLog.write("startService: конфиг принят (\(config.count) символов)")
    }
}

/// Последовательный доступ к перебору серверов: «занято» — второй монитор
/// пропускает ход. Актор, потому что два наблюдателя могут сработать одновременно.
actor FailoverGate {
    private var busy = false

    /// Захватить перебор. false — уже идёт, вызывающий пропускает свой ход.
    func tryEnter() -> Bool {
        guard !busy else { return false }
        busy = true
        return true
    }

    /// Отпустить перебор. Вызывается строго после успешного tryEnter.
    func exit() {
        busy = false
    }
}
