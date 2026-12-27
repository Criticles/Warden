import Darwin
import Libbox
import Network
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
    /// Когда транспорт Turnable набрал пул пиров (`active peers … to=10 wanted=10`).
    fileprivate static var turnableReadyAt: Date?
    /// Когда пришёл `first peer connected` — страховка, если пул не наберётся целиком.
    fileprivate static var turnableFirstPeerAt: Date?
    /// Квота VK на TURN-аллокации исчерпана (`failed to allocate turn relay`):
    /// транспорт живёт, но новую релей-сессию не выдали — нужна пауза ~2 минуты.
    fileprivate static var turnableQuotaExhausted = false
    private static let turnableReadySink = TurnableReadySink()

    /// Готовность транспорта по его журналу: ждём пул пиров, а не первый пир —
    /// в момент `first peer connected` пути (`link added`) ещё добавляются, и первый
    /// WG-хендшейк, ушедший туда же, теряется: проба получает «нет ответа» ровно
    /// по таймауту. Сама страховка (3 с после первого пира) — в `measureTransport`.
    fileprivate static func noteTurnablePeers(_ message: String) {
        if !turnableQuotaExhausted, TurnableLog.quotaDenied(message) {
            turnableQuotaExhausted = true
            TunnelLog.write("сторож: Turnable: квота TURN исчерпана — нужна пауза ~2 минуты")
        }
        guard let seen = TurnableLog.peers(in: message) else { return }
        if message.contains("first peer connected"), turnableFirstPeerAt == nil {
            turnableFirstPeerAt = Date()
        }
        guard turnableReadyAt == nil else { return }
        if seen.wanted > 0, seen.peers >= seen.wanted {
            turnableReadyAt = Date()
            TunnelLog.write("turnable: транспорт готов (пиров \(seen.peers) из \(seen.wanted))")
        }
    }

    /// Страховка готовности: пул не набрался целиком, но с первого пира прошло 3 с —
    /// часть путей не поднялась, канал через первые пиры есть.
    fileprivate static func noteTurnableSettle() {
        guard turnableReadyAt == nil, let first = turnableFirstPeerAt,
              Date().timeIntervalSince(first) >= 3 else { return }
        turnableReadyAt = Date()
        TunnelLog.write("turnable: транспорт готов (пул не набран, с первого пира 3 с)")
    }

    /// Счётчик смен сети: NWPathMonitor ловит переход Wi-Fi ↔ сотовая, даже когда
    /// набор имён интерфейсов (`en0`, `pdp_ip*`) не меняется — старый signature
    /// такую смену не видел, и сторож считал переходный провал смертью сервера.
    fileprivate static var networkGeneration = 0
    private static let pathMonitor = NWPathMonitor()
    private static var pathMonitorStarted = false
    private static var lastPathKind = ""

    private static func startPathMonitor() {
        guard !pathMonitorStarted else { return }
        pathMonitorStarted = true
        lastPathKind = ""
        pathMonitor.pathUpdateHandler = { path in
            let kind: String
            if path.status != .satisfied {
                kind = "нет сети"
            } else if path.usesInterfaceType(.wifi) {
                kind = "Wi-Fi"
            } else if path.usesInterfaceType(.cellular) {
                kind = "сотовая"
            } else if path.usesInterfaceType(.wiredEthernet) {
                kind = "кабель"
            } else {
                kind = "другая сеть"
            }
            guard kind != lastPathKind else { return }
            lastPathKind = kind
            networkGeneration &+= 1
            TunnelLog.write("сторож: сеть сменилась — \(kind)")
        }
        pathMonitor.start(queue: DispatchQueue(label: "warden.path"))
    }
    private var recoveryTask: Task<Void, Never>?
    private var startedAt = Date()
    /// Последний рабочий конфиг: по нему поднимаем сервис заново, если ядро зависло.
    private var lastConfig = ""
    /// Замок на перебор серверов: одновременные переборы не должны гонять
    /// селектор вдвоём — иначе двойные пробы и гонка за выбор.
    private let failoverGate = FailoverGate()
    /// Фаза жизненного цикла: iOS может вызвать `startTunnel` повторно, пока
    /// предыдущий старт ещё идёт (приложение сохранило preferences с onDemand).
    /// Без фазы поднимались два ядра и два utun в одном процессе.
    private enum TunnelPhase { case idle, starting, started }
    private var phase: TunnelPhase = .idle
    /// Поколение старта: растёт при каждом startTunnel/stopTunnel/teardownCore.
    /// Асинхронный блок старта сверяется с ним после каждой паузы — вытесненный
    /// старт больше не поднимет ядро и мониторы поверх новых.
    private var startGeneration = 0

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        let buildID = Bundle.main.object(forInfoDictionaryKey: "WardenBuild") as? String
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "?"
        TunnelLog.write("startTunnel: begin (билд \(buildID))")
        Self.startPathMonitor()
        // Повторный вызов, пока предыдущий старт не завершился: гасим недостроенное
        // начисто — задачи мониторов, сервис, Xray. Новый вызов несёт более свежий
        // конфиг, и два ядра в одном процессе нам ни к чему.
        if phase != .idle {
            TunnelLog.write("startTunnel: повторный вызов — гашу предыдущий запуск и стартую заново")
            teardownCore()
        }
        phase = .starting
        // Поколение старта: любой новый startTunnel/stopTunnel/teardownCore
        // инвалидирует предыдущий асинхронный блок — иначе старый блок после
        // вытеснения продолжил бы жить и поднял второе ядро с мониторами.
        startGeneration += 1
        let generation = startGeneration
        var completionDone = false
        func finish(_ error: Error?) {
            guard !completionDone else { return }
            completionDone = true
            completionHandler(error)
        }
        // Ядро стартуем на своей очереди. Внутри openTun ждём колбэк
        // setTunnelNetworkSettings, а он приходит на очередь провайдера: если
        // стартовать в ней, получаем взаимную блокировку и «Подключение…» навсегда.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else {
                completionHandler(nil)
                return
            }
            do {
                guard self.startGeneration == generation else {
                    TunnelLog.write("startTunnel: старт вытеснен более новым вызовом — выхожу")
                    finish(nil)
                    return
                }
                // XHTTP-серверы пула обслуживает Xray-helper (socks-входы, как в
                // Throne): поднимаем его до sing-box, чтобы селектор сразу мог
                // переключиться на любой сервер, включая CDN.
                self.startXrayHelper()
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
                    guard self.startGeneration == generation else {
                        TunnelLog.write("startTunnel: старт вытеснен во время паузы — выхожу")
                        finish(nil)
                        return
                    }
                    try self.startService(config: config)
                }
                guard self.startGeneration == generation else {
                    TunnelLog.write("startTunnel: старт вытеснен перед запуском мониторов — выхожу")
                    finish(nil)
                    return
                }
                self.startedAt = Date()
                self.phase = .started
                self.startHeartbeat()
                self.startStats()
                self.startWatchdog()
                self.startRecovery()
                // Страховка: селектор после старта должен стоять на сервере, который
                // выбрал пользователь. В логе был случай, когда при старте на FI
                // активным оказался тег Turnable (s1), транспорт при этом «отложен» —
                // трафик не шёл, пока сторож не переключил вручную по приоритету.
                if let meta = TunnelMeta.read(), let want = meta.tags[meta.selectedID] {
                    Task {
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        if let now = await ClashApi.selected(in: meta.selector), now != want {
                            if await ClashApi.select(tag: want, in: meta.selector) {
                                TunnelLog.write("старт: селектор был на \(now) — ставлю выбранный \(want)")
                            }
                        }
                    }
                }
                TunnelLog.write("startTunnel: service started, libbox \(LibboxVersion()), память \(Self.footprintMB) МБ")
                finish(nil)
            } catch {
                TunnelLog.write("startTunnel: failed — \(Self.describe(error))")
                self.phase = .idle
                finish(error)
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
        recoveryTask?.cancel()
        recoveryTask = nil
        Self.deadLock.lock()
        Self.deadSince.removeAll()
        Self.aliveStreak.removeAll()
        Self.deadLock.unlock()
        Self.resetQuarantine()
        TunnelStats.clear()
        phase = .idle
        let lived = Int(Date().timeIntervalSince(startedAt))
        TunnelLog.write("stopTunnel: \(Self.stopReasonText(reason)) (\(reason.rawValue)), "
            + "жил \(lived) с, память \(Self.footprintMB) МБ")
        // Транспорт Turnable гасим вместе с туннелем, иначе UDP-сокет живёт вхолостую.
        var turnableStopError: NSError?
        if LibboxTurnableStop(&turnableStopError) {
            TunnelLog.write("turnable: транспорт остановлен")
        } else if let turnableStopError {
            TunnelLog.write("turnable: ошибка остановки — \(turnableStopError.localizedDescription)")
        }
        Self.turnableReadyAt = nil
        LibboxTurnableSetLogSink(nil)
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
        let lived = Int(Date().timeIntervalSince(startedAt))
        TunnelLog.write("рестарт: гашу прошлое ядро и мониторы (работало \(lived) с, память \(Self.footprintMB) МБ)")
        heartbeat?.cancel()
        heartbeat = nil
        statsTimer?.cancel()
        statsTimer = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        Self.deadLock.lock()
        Self.deadSince.removeAll()
        Self.aliveStreak.removeAll()
        Self.deadLock.unlock()
        Self.resetQuarantine()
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
        var limit = rlimit(rlim_cur: 0, rlim_max: 0)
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
    private let statsGate = StatsGate()

    private func startStats() {
        statsTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "throne.stats"))
        timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            // Медленный /connections раньше копил по Task каждые 2 с — каждый со своим
            // разобранным JSON в памяти. Теперь новый запуск ждёт завершения прежнего.
            guard let self, self.statsGate.tryBegin() else { return }
            Task {
                await self.refreshStats()
                self.statsGate.end()
            }
        }
        timer.resume()
        statsTimer = timer
    }

    /// Уйти с текущего сервера на следующий по «Приоритету».
    ///
    /// Порядок списка — главный: берётся ПЕРВЫЙ сервер сверху, который прошёл
    /// проверку, а не самый быстрый. Раньше «прошёл» значило «открылся TCP-порт»; в
    /// зоне плохого покрытия порт открыт у многих, а прокси через него не ходит —
    /// сторож переезжал на такой сервер. Теперь проверка настоящая:
    ///  1. запрос через ядро (то же, что «Пинг»), отклик не выше потолка;
    ///  2. после переключения сервер проверяется ещё раз; не прошёл — откат к
    ///     прежнему выбору, карантин с нарастающей паузой и следующий по списку.
    /// Кандидаты меряются по очереди, строго в порядке «Приоритета»: первый живой
    /// (и уложившийся в потолок) и становится новым выходом, дальше не идём. Порядок
    /// задан пользователем, поэтому пачками по четыре больше не меряем — иначе
    /// «быстрый» кандидат из низа списка мог обогнать верхнего и порядок терял смысл.
    /// `degradedMs` — режим «текущий жив, но плох»: берём первого по списку, кто
    /// заметно лучше текущего.
    private enum FailoverOutcome {
        case moved(from: String, to: String)
        /// Сеть сменилась посреди перебора — бросаем его и начинаем заново (текущий
        /// снова проверяется после паузы 5 с, затем перебор с первого по приоритету).
        case restart
        case none
    }

    private func failoverFromCurrent(meta: TunnelMeta, currentDead: Bool = true,
                                     degradedMs: Int? = nil) async -> FailoverOutcome {
        let generation = Self.networkGeneration
        guard let current = await ClashApi.selected(in: meta.selector) else { return .none }
        let pool = meta.failoverPool.filter { $0 != current && !Self.isQuarantined($0) }
        if pool.isEmpty {
            TunnelLog.write("сторож: нет кандидатов (все в карантине или список пуст)")
            return .none
        }
        let transportTag = meta.transportTag
        for candidate in pool {
            if Self.networkGeneration != generation {
                TunnelLog.write("сторож: сеть сменилась во время перебора — начинаю заново")
                return .restart
            }
            let cname = meta.names[candidate] ?? candidate
            let isTransport = candidate == transportTag
            if isTransport {
                // Turnable держим лениво: 9000 свободен, пока он не нужен. Поднимаем
                // перед проверкой. Не встал (порт занят пингом приложения?) — не
                // вина сервера, просто пропускаем в этом заходе, без карантина.
                guard Self.startTurnableLazily() else {
                    TunnelLog.write("сторож: Turnable «\(cname)» не поднялся — пропускаю в этот раз")
                    continue
                }
            }
            let ms: Int? = isTransport
                ? await Self.measureTransport(candidate)
                : await Self.measure(candidate)
            guard let ms, ms <= Self.maxAcceptableMs else {
                // Провал кандидата — только в журнал: баннер на каждый мёртвый
                // сервер превращает перебор в спам. Turnable не «мёртвый»: если не
                // поднялся в этот раз — просто пропускаем, проверится в следующий раз
                // (без карантина: у нас и так есть перепроверка упавших).
                if isTransport {
                    Self.stopTurnableIfRunning()
                    TunnelLog.write("сторож: Turnable «\(cname)» не ответил — пропускаю, проверю в следующий раз")
                    continue
                }
                Self.quarantineBad(candidate)
                TunnelLog.write("сторож: кандидат «\(cname)» не отвечает через ядро — пропускаю")
                continue
            }
            if let degradedMs, !Self.clearlyBetter(ms, than: degradedMs) {
                if isTransport { Self.stopTurnableIfRunning() }
                TunnelLog.write("сторож: «\(cname)» \(ms) мс — не настолько лучше текущего (\(degradedMs) мс), пропускаю")
                continue
            }
            if Self.networkGeneration != generation {
                TunnelLog.write("сторож: сеть сменилась во время перебора — начинаю заново")
                return .restart
            }
            guard await ClashApi.select(tag: candidate, in: meta.selector) else {
                if isTransport { Self.stopTurnableIfRunning() }
                continue
            }
            // Даём переключению устояться и проверяем уже выбранный сервер заново.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let again = isTransport
                ? await Self.measureTransport(candidate)
                : await Self.measure(candidate)
            if let again, again <= Self.maxAcceptableMs {
                Self.quarantineGood(candidate)
                if currentDead { Self.markDead(current) }
                _ = await ClashApi.closeConnections(on: current)
                // Ушли с Turnable на обычный сервер — гасим транспорт, 9000 снова
                // свободен для пинга Turnable из приложения.
                if !isTransport, current == transportTag { Self.stopTurnableIfRunning() }
                TunnelLog.write("сторож: «\(cname)» подтверждён после переключения — \(again) мс")
                return .moved(from: meta.names[current] ?? current, to: cname)
            }
            if isTransport {
                TunnelLog.write("сторож: Turnable «\(cname)» не прошёл проверку после переключения — откат, без карантина")
            } else {
                Self.quarantineBad(candidate)
                TunnelLog.write("сторож: «\(cname)» не прошёл проверку после переключения — откат, карантин")
            }
            _ = await ClashApi.select(tag: current, in: meta.selector)
            if isTransport { Self.stopTurnableIfRunning() }
        }
        // Никто не подошёл — выбор остаётся прежним.
        _ = await ClashApi.select(tag: current, in: meta.selector)
        return .none
    }

    /// Итог предложения вернуться на сервер выше по приоритету.
    private enum HigherOffer {
        case offered(String)
        /// Сеть сменилась посреди проверки — бросить и начать заново.
        case restart
        case none
    }

    /// Предложение вернуться на сервер выше по приоритету, когда текущий работает.
    /// Пользователь не должен застрять на CDN до конца дня: сторож смотрит серверы
    /// ВЫШЕ текущего — с первого по «Приоритету» — и, если кто-то из них прошёл
    /// проверку передачей (≤ maxAcceptableMs), показывает баннер с кнопкой «Вернуться».
    /// Сам не переключает: решение за человеком, кнопка работает без открытия приложения.
    /// Выключается настройкой «Возвращаться на сервер выше по приоритету»
    /// (meta.preferHigherPriority).
    private func offerHigherPriority(meta: TunnelMeta, current: String) async -> HigherOffer {
        let generation = Self.networkGeneration
        let pool = meta.failoverPool
        guard let index = pool.firstIndex(of: current), index > 0 else { return .none }
        let candidates = pool.prefix(index).filter { !Self.isQuarantined($0) }
        if candidates.isEmpty {
            TunnelLog.write("сторож: выше по приоритету никого нет (все в карантине)")
            return .none
        }
        let transportTag = meta.transportTag
        for candidate in candidates {
            if Self.networkGeneration != generation {
                TunnelLog.write("сторож: сеть сменилась во время возврата — начинаю заново")
                return .restart
            }
            let cname = meta.names[candidate] ?? candidate
            let isTransport = candidate == transportTag
            if isTransport {
                guard Self.startTurnableLazily() else {
                    TunnelLog.write("сторож: Turnable «\(cname)» не поднялся — пропускаю в этот раз")
                    continue
                }
            }
            let ms: Int? = isTransport
                ? await Self.measureTransport(candidate)
                : await Self.measure(candidate)
            // Транспорт проверен — гасим: 9000 остаётся свободным. Кнопка «Вернуться»
            // поднимет его заново сама (команда switch).
            if isTransport { Self.stopTurnableIfRunning() }
            guard let ms, ms <= Self.maxAcceptableMs else {
                if isTransport {
                    TunnelLog.write("сторож: Turnable «\(cname)» не ответил — пропускаю, проверю в следующий раз")
                } else {
                    Self.quarantineBad(candidate)
                    TunnelLog.write("сторож: «\(cname)» выше по приоритету не отвечает — пропускаю")
                }
                continue
            }
            Self.quarantineGood(candidate)
            TunnelLog.write("сторож: «\(cname)» выше по приоритету отвечает (\(ms) мс) — предлагаю вернуться")
            Self.notifyReturnOffer(name: cname, tag: candidate,
                                   title: "Warden: сервер выше по приоритету работает",
                                   body: "«\(cname)» отвечает. Вернуться на него?")
            return .offered(cname)
        }
        return .none
    }

    // MARK: - Turnable: ленивый транспорт на 9000

    /// Поднять Turnable по требованию. Пока выбран обычный сервер, порт 9000 свободен
    /// (его занимает приложение, когда пингует Turnable), а транспорт поднимается только
    /// здесь — сторожем перед проверкой/переключением на этого кандидата. VK-авторизация
    /// и SRTP занимают секунды, зато это происходит только когда основной сервер в БС.
    @discardableResult
    private static func startTurnableLazily() -> Bool {
        guard let meta = TunnelMeta.read(), let json = meta.turnableConfig, !json.isEmpty else {
            TunnelLog.write("turnable: нет конфига транспорта в мете")
            return false
        }
        if LibboxTurnableIsRunning() { return true }
        var setupError: NSError?
        let basePath = Shared.containerURL?.path
            ?? FileManager.default.temporaryDirectory.path
        guard LibboxTurnableSetup(basePath, false, &setupError) else {
            TunnelLog.write("turnable: setup не удался — " + (setupError?.localizedDescription ?? "?"))
            return false
        }
        var startError: NSError?
        turnableReadyAt = nil
        turnableFirstPeerAt = nil
        turnableQuotaExhausted = false
        LibboxTurnableSetLogSink(turnableReadySink)
        guard LibboxTurnableStart(json, "127.0.0.1:9000", &startError) else {
            LibboxTurnableSetLogSink(nil)
            TunnelLog.write("turnable: старт по требованию не удался — "
                + (startError?.localizedDescription ?? "?"))
            return false
        }
        TunnelLog.write("turnable: транспорт поднят по требованию (127.0.0.1:9000)")
        return true
    }

    /// Погасить Turnable, если он поднят (освобождаем 9000 для пинга Turnable приложением).
    private static func stopTurnableIfRunning() {
        guard LibboxTurnableIsRunning() else { return }
        var error: NSError?
        if LibboxTurnableStop(&error) {
            TunnelLog.write("turnable: транспорт остановлен — 9000 свободен")
        } else {
            TunnelLog.write("turnable: ошибка остановки — " + (error?.localizedDescription ?? "?"))
        }
        turnableReadyAt = nil
        turnableFirstPeerAt = nil
        LibboxTurnableSetLogSink(nil)
    }

    /// Замер Turnable: ждём готовность транспорта по его журналу — пул пиров
    /// (`active peers … to=10 wanted=10`), а не первый пир; предел ожидания —
    /// настройка «Ожидание Turnable» (по умолчанию 30 с). После готовности —
    /// секунда устояться и проверка передачей («Объём проверки», 64 КиБ, на сотовой)
    /// с временем проверки (4 с) + 15 с на холодный хендшейк через Turnable.
    private static func measureTransport(_ tag: String, deadlineSeconds: Double = 0) async -> Int? {
        let meta = TunnelMeta.read()
        let limit = TimeInterval(max(5, meta?.turnableWaitSec ?? 30))
        let started = Date()
        let deadline = started.addingTimeInterval(limit)
        while turnableReadyAt == nil {
            if turnableQuotaExhausted {
                TunnelLog.write("сторож: Turnable: квота TURN исчерпана — нужна пауза ~2 минуты")
                return nil
            }
            if !LibboxTurnableIsRunning() {
                TunnelLog.write("сторож: Turnable остановлен, не дождавшись подъёма")
                return nil
            }
            Self.noteTurnableSettle()
            if turnableReadyAt != nil { break }
            if Date() >= deadline {
                TunnelLog.write("сторож: Turnable не поднялся за \(Int(limit)) с")
                return nil
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        TunnelLog.write("сторож: Turnable готов, подъём занял "
            + String(format: "%.1f", Date().timeIntervalSince(started)) + " с")
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        if let port = meta?.ports[tag] {
            // Время проверки (4 с) — на передачу, +15 с — на установку соединения:
            // холодный путь Turnable (хендшейк WG через TURN 5.4–6.2 с, худший 10.7 с;
            // на телефоне judith turnable доходил до 16 с), как и в пробе приложения.
            return await Probe.aliveMillis(port: port, limit: Self.probeTime(meta),
                                           bytes: Self.probeVolume(meta), setup: 15,
                                           viaTransfer: meta?.probeTransfer ?? true)
        }
        return nil
    }

    // MARK: - Качество и карантин серверов

    /// Потолок отклика, выше которого кандидат считается непригодным для переезда.
    /// Около половины секунды: в зоне БС даже живой сервер легко отдаёт 600–1500 мс,
    /// и переключаться на такое — менять шило на мыло.
    private static let maxAcceptableMs = 500
    /// Отклик, при котором текущий сервер уже «плох» (не мёртв, но жить неприятно).
    private static let poorMs = 500
    private static let latencyURL = "https://1.1.1.1/cdn-cgi/trace"

    private static var quarantine: [String: (until: Date, level: Int)] = [:]
    private static let quarantineLock = NSLock()

    private static func isQuarantined(_ tag: String) -> Bool {
        quarantineLock.lock()
        defer { quarantineLock.unlock() }
        guard let entry = quarantine[tag] else { return false }
        return entry.until > Date()
    }

    /// Не прошёл проверку: пауза 2 → 4 → 8 → … минут, не больше 15.
    private static func quarantineBad(_ tag: String) {
        quarantineLock.lock()
        let level = (quarantine[tag]?.level ?? 0) + 1
        let pause = min(900.0, 120.0 * pow(2.0, Double(level - 1)))
        quarantine[tag] = (Date().addingTimeInterval(pause), level)
        quarantineLock.unlock()
    }

    /// Прошёл проверку: уровень падает, карантин снимается.
    private static func quarantineGood(_ tag: String) {
        quarantineLock.lock()
        quarantine.removeValue(forKey: tag)
        quarantineLock.unlock()
    }

    private static func resetQuarantine() {
        quarantineLock.lock()
        quarantine.removeAll()
        quarantineLock.unlock()
    }

    /// Отклик через сервер — той же проверкой передачи, что у кнопки «Пинг»
    /// («Объём проверки», 64 КиБ с Cloudflare speed + HEAD по keep-alive, время
    /// проверки 4 с), но без trace: сторожу гео не нужно. Одна попытка за цикл —
    /// на провал сторож повторит через 15 с.
    /// Нет пробного входа (старая мета) — прежний ClashApi.delay.
    /// Запас на хендшейк тот же, что у кандидатов (`aliveOnce`, `measureTransport`)
    /// и у пробы приложения: Turnable +15 с, эндпоинты WG/AWG +5 с. Без него
    /// активный Turnable мерился базовым окном (4 с) и живой сервер успевал
    /// «не ответить» на ровном месте — сторож перебирал «Приоритет» и возвращался.
    private static func measure(_ tag: String) async -> Int? {
        let meta = TunnelMeta.read()
        if let port = meta?.ports[tag] {
            let margin: TimeInterval
            if tag == meta?.transportTag {
                margin = 15
            } else if meta?.endpointTags.contains(tag) == true {
                margin = 5
            } else {
                margin = 0
            }
            return await Probe.aliveMillis(port: port, limit: Self.probeTime(meta),
                                           bytes: Self.probeVolume(meta), setup: margin,
                                           viaTransfer: meta?.probeTransfer ?? true)
        }
        return await ClashApi.delay(tag: tag, url: latencyURL, timeout: 6000)
    }

    /// Объём проверки передачи: из меты (настройка «Объём проверки»), иначе
    /// значение по умолчанию (64 КиБ). В расширении UserDefaults приложения не видны.
    private static func probeVolume(_ meta: TunnelMeta?) -> Int {
        if let stored = meta?.probeBytes, stored >= 4096 { return stored }
        return Probe.probeBytes
    }

    /// Время проверки передачи: из меты (настройка «Время проверки»), иначе
    /// значение по умолчанию (4 с). В расширении UserDefaults приложения не видны,
    /// поэтому настройка едет в мете вместе с объёмом.
    private static func probeTime(_ meta: TunnelMeta?) -> TimeInterval {
        if let stored = meta?.probeTimeSec, stored > 0 { return TimeInterval(min(stored, 60)) }
        return Probe.transferTimeout
    }

    /// Новый сервер должен быть заметно лучше текущего, иначе переезд не стоит
    /// обрыва соединений: быстрее минимум на 30 % и не меньше чем на 150 мс.
    /// (Пороги штатные ~500 мс, поэтому разница в 400 мс из старой настройки
    /// делала условие невыполнимым почти всегда.)
    private static func clearlyBetter(_ candidate: Int, than current: Int) -> Bool {
        candidate * 10 <= current * 7 && current - candidate >= 150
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

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.localizedDescription) [\(ns.domain) \(ns.code)]"
    }

    private func refreshStats() async {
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

/// Сетевой детектор — единственный цикл сторожа (схема 2026-12-10).
///
/// Раз в N минут прямые пинги мимо туннеля отвечают на три вопроса: доступно ли
/// зарубежное (8.8.8.8, 1.1.1.1), доступен ли российский (77.88.8.8), работает
/// ли активный сервер (проба через туннель). По матрице — перебор «Приоритета»,
/// уведомление или тишина. Трафик-судья и монитор связи удалены: одна матрица
/// решений вместо трёх соревнующихся циклов.
private func startWatchdog() {
    watchdogTask?.cancel()
    watchdogTask = Task {
        var lastSignature = Self.networkSignature()
        var lastSelected: String?
        /// «Работа окончена»: весь приоритет молчал или сети нет. Будят только
        /// внешние события — смена сети или ручной выбор другого сервера.
        var gaveUp = false
        var lastRun = Date.distantPast
        /// Момент последнего переключения: новому серверу — 90 секунд тишины.
        var lastSwitchAt = Date.distantPast
        /// Момент последней попытки вернуться на сервер выше по приоритету.
        var lastUpgradeAt = Date.distantPast
        /// Когда последний раз менялась сеть (Wi-Fi ↔ сотовая): после перехода туннель
        /// ещё переустанавливается, и проба текущего сервера может ложно провалиться.
        var lastNetworkChange = Date.distantPast
        /// Поколение сети на прошлом круге: NWPathMonitor ловит смену Wi-Fi↔сотовая.
        var lastGeneration = Self.networkGeneration
        /// Интернета нет: сторож молчит и ждёт. Одно уведомление при потере и одно
        /// при возвращении — без повторов на каждом цикле и на каждой смене сети.
        var offline = false
        var offlineNotified = false
        var offlineChecked = Date.distantPast
        /// Когда интернет пропал: баннер о потере — только если пропажа затянулась
        /// (в зоне БС «мигает» на секунды, и каждый моргок баннером — это спам).
        var offlineSince = Date.distantPast
        var lastOfflineBanner = Date.distantPast
        var lastNoServersBanner = Date.distantPast
        /// Серий подряд, когда текущий сервер жив, но плох (медленный).
        var poorStreak = 0
        /// «Напряжённый режим»: после тревоги или смены сети проверяем каждые 20 секунд
        /// несколько циклов подряд, а не раз в N минут — в БС ситуация меняется быстро.
        var tenseLeft = 0
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let meta = TunnelMeta.read(), meta.failoverEnabled,
                  !meta.failoverPool.isEmpty else { continue }
            let signature = Self.networkSignature()
            let generation = Self.networkGeneration
            let netChanged = signature != lastSignature || generation != lastGeneration
            if signature != lastSignature { lastSignature = signature }
            if generation != lastGeneration {
                lastGeneration = generation
                TunnelLog.write("сторож: смена сети — начинаю проверку заново через 5 с")
            }
            if netChanged {
                lastNetworkChange = Date()
                // Смена сети (Wi-Fi ↔ сотовая, новая БС): скоро проверяем сами,
                // не дожидаясь очередного интервала.
                tenseLeft = 3
                lastRun = Date.distantPast
                // Сеть мигает и при отсутствии интернета; «снова в работе» только если
                // он реально есть, иначе каждый флаппинг интерфейса будил бы сторожа.
                if gaveUp, !offline, await Self.internetReachable() {
                    TunnelLog.write("сторож: сеть изменилась — снова в работе")
                    gaveUp = false
                }
            }
            if offline {
                // Баннер о потере — только если пропажа длится дольше порога из настроек
                // (по умолчанию 5 минут; 0 — никогда): лифт, парковка и тоннель проходят
                // тихо. И не чаще раза в 5 минут.
                let threshold = TimeInterval(meta.offlineBannerMinutes * 60)
                if meta.offlineBannerMinutes > 0, !offlineNotified, Self.hasPhysicalNetwork(),
                   Date().timeIntervalSince(offlineSince) >= threshold,
                   Date().timeIntervalSince(lastOfflineBanner) >= 300 {
                    offlineNotified = true
                    lastOfflineBanner = Date()
                    TunnelLog.write("сторож: интернета нет уже \(meta.offlineBannerMinutes) мин — уведомляю один раз")
                    Self.notifyWatchdog(title: "Warden: нет интернета",
                                        body: "Сеть пропала. Больше напоминать не буду — сообщу, когда интернет появится.",
                                        force: true)
                }
                // Ждём молча: лёгкая проверка раз в 10 секунд.
                guard Date().timeIntervalSince(offlineChecked) >= 10 else { continue }
                offlineChecked = Date()
                guard await Self.internetReachable() else { continue }
                // Интернет вернулся — подтверждаем второй проверкой, чтобы не принять
                // за возвращение единичный ответ в момент переподключения радио.
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard await Self.internetReachable() else { continue }
                offline = false
                gaveUp = false
                lastRun = Date.distantPast
                lastSwitchAt = Date.distantPast
                TunnelLog.write("сторож: интернет появился — продолжаю наблюдение")
                tenseLeft = 3
                if offlineNotified {
                    Self.notifyWatchdog(title: "Warden: интернет появился",
                                        body: "Сеть снова доступна — сторож продолжает наблюдение.",
                                        force: true)
                }
                offlineNotified = false
                continue
            }
            let selected = await ClashApi.selected(in: meta.selector)
            if let selected {
                if selected != lastSelected, gaveUp {
                    TunnelLog.write("сторож: сервер сменился вручную — снова в работе")
                }
                lastSelected = selected
            }
            guard !gaveUp else { continue }
            // Первые полминуты после старта туннеля пробы врут (хендшейк через
            // LTE только поднимается) — детектор молчит, как и при смене сети.
            guard Date().timeIntervalSince(startedAt) >= 30 else { continue }
            // И после каждого переключения: новому серверу даём 90 секунд на
            // установку, иначе детектор тут же объявит мёртвым и перебор
            // закрутится по кругу (в БС прямой TCP у многих проходит, а прокси нет).
            guard Date().timeIntervalSince(lastSwitchAt) >= 90 else { continue }
            // После смены сети туннель пересобирает соединения на новом интерфейсе:
            // даём 5 секунд устояться, иначе проба сразу после перехода даёт ✗.
            guard Date().timeIntervalSince(lastNetworkChange) >= 5 else { continue }
            guard let current = selected ?? meta.tags[meta.selectedID] else { continue }
            // failoverNetCheck == 0 — сетевой детектор молчит по таймеру:
            // циклы идут только после смены сети («напряжённый режим»).
            if meta.failoverNetCheck == 0, tenseLeft == 0 { continue }
            let gap: TimeInterval = tenseLeft > 0 ? 20 : TimeInterval(max(1, meta.failoverNetCheck) * 60)
            guard Date().timeIntervalSince(lastRun) >= gap else { continue }
            lastRun = Date()

            var foreign = await Self.directAlive("8.8.8.8", 53)
            if !foreign { foreign = await Self.directAlive("1.1.1.1", 53) }
            var ru = await Self.directAlive("77.88.8.8", 53)
            if !ru { ru = await Self.directAlive("77.88.8.8", 443) }
            let name = meta.names[current] ?? current
            // Реальный отклик через текущий сервер: жив ли и насколько быстр.
            var currentMs = await Self.measure(current)
            // Подробный отчёт каждого цикла — в журнал, всегда.
            TunnelLog.write("сторож: цикл — зарубежное \(foreign ? "✓" : "✗") · "
                            + "российское \(ru ? "✓" : "✗") · "
                            + "сервер «\(name)» " + (currentMs.map { "\($0) мс" } ?? "✗"))
            if !foreign && !ru {
                // Единичный провал — не «интернета нет»: перепроверяем другими
                // адресами и портами, прежде чем объявлять потерю.
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if await Self.internetReachable() {
                    TunnelLog.write("сторож: прямые пинги не прошли, но перепроверка успешна — ложная тревога")
                    foreign = true
                } else {
                    offline = true
                    offlineChecked = Date()
                    offlineSince = Date()
                    offlineNotified = false
                    TunnelLog.write("сторож: интернета нет — жду молча, баннер — если пропажа затянется дольше порога")
                    continue
                }
            }
            // Сервер жив и быстр — всё хорошо.
            if let ms = currentMs, ms <= Self.poorMs {
                poorStreak = 0
                tenseLeft = max(0, tenseLeft - 1)
                Self.quarantineGood(current)
                // Текущий сервер ниже по приоритету: раз в failoverInterval минут
                // смотрим, не заработал ли кто-то из тех, что ВЫШЕ (с первого).
                // Вернулись — переезжаем; нашли кого-то — это уже переезд.
                if meta.preferHigherPriority != false,
                   let index = meta.failoverPool.firstIndex(of: current), index > 0,
                   Date().timeIntervalSince(lastUpgradeAt) >= TimeInterval(max(10, meta.failoverInterval) * 60),
                   Date().timeIntervalSince(lastSwitchAt) >= 90 {
                    lastUpgradeAt = Date()
                    if await failoverGate.tryEnter() {
                        let offer = await offerHigherPriority(meta: meta, current: current)
                        await failoverGate.exit()
                        switch offer {
                        case .offered(let to):
                            TunnelLog.write("сторож: предложил вернуться на «\(to)» (выше по приоритету) — жду кнопку")
                        case .restart:
                            lastNetworkChange = Date()
                            lastRun = Date.distantPast
                            TunnelLog.write("сторож: возврат прерван сменой сети — начну заново через 5 с")
                        case .none:
                            TunnelLog.write("сторож: выше по приоритету никто не ответил — остаюсь на «\(name)»")
                        }
                    } else {
                        TunnelLog.write("сторож: перебор уже идёт — пропускаю ход")
                    }
                }
                continue
            }
            tenseLeft = 3
            // Не тревожим по одному провалу: слабый сигнал и переключение радио
            // дают «не ответил» или «медленно» на секунды. Вторая проверка через 15 с.
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            currentMs = await Self.measure(current)
            if let ms = currentMs, ms <= Self.poorMs {
                TunnelLog.write("сторож: сервер «\(name)» пришёл в норму (\(ms) мс) — ложная тревога")
                poorStreak = 0
                continue
            }
            guard await failoverGate.tryEnter() else {
                TunnelLog.write("сторож: перебор уже идёт — пропускаю ход")
                continue
            }
            var moved: FailoverOutcome = .none
            if let ms = currentMs {
                // Жив, но плох. Переезжаем лишь если так второй цикл подряд и
                // нашёлся заметно лучший: иначе в зоне БС сторож бегал бы по серверам.
                poorStreak += 1
                guard poorStreak >= 2 else {
                    TunnelLog.write("сторож: «\(name)» медленный (\(ms) мс), 1/2 — проверю ещё раз")
                    await failoverGate.exit()
                    continue
                }
                poorStreak = 0
                TunnelLog.write("сторож: «\(name)» медленный (\(ms) мс) два цикла подряд — ищу заметно лучший")
                moved = await failoverFromCurrent(meta: meta, currentDead: false, degradedMs: ms)
                await failoverGate.exit()
                switch moved {
                case .moved(let from, let to):
                    lastSwitchAt = Date()
                    TunnelLog.write("сторож: \(from) медленный — переключился на \(to)")
                    Self.notifyWatchdog(title: "Warden: смена сервера",
                                        body: "«\(from)» работал медленно — переключился на «\(to)»")
                case .restart:
                    // Сеть сменилась посреди перебора — через 5 с проверяем текущий заново.
                    lastNetworkChange = Date()
                    lastRun = Date.distantPast
                    poorStreak = 0
                    TunnelLog.write("сторож: перебор прерван сменой сети — начну заново через 5 с")
                case .none:
                    TunnelLog.write("сторож: лучше текущего никого нет — остаюсь на «\(name)»")
                }
                continue
            }

            // Мёртв. Баннера «не отвечает — проверяю» нет: только итог перебора.
            poorStreak = 0
            TunnelLog.write("сторож: сервер «\(name)» [тег \(current)] не отвечает"
                            + (foreign ? "" : " (зарубежный доступ режется сетью)") + " — перебираю «Приоритет»")
            moved = await failoverFromCurrent(meta: meta, currentDead: true)
            await failoverGate.exit()
            switch moved {
            case .moved(let from, let to):
                lastSwitchAt = Date()
                TunnelLog.write("сторож: " + from + " не отвечает — переключился на " + to)
                Self.notifyWatchdog(title: "Warden: смена сервера",
                                    body: "«\(from)» не отвечает — переключился на «\(to)»")
            case .restart:
                lastNetworkChange = Date()
                lastRun = Date.distantPast
                TunnelLog.write("сторож: перебор прерван сменой сети — начну заново через 5 с")
            case .none:
                TunnelLog.write("сторож: ни один сервер из «Приоритета» не прошёл — жду")
                // Баннер не чаще раза в 10 минут: при флаппинге сети повторять его незачем.
                if Date().timeIntervalSince(lastNoServersBanner) >= 600 {
                    lastNoServersBanner = Date()
                    Self.notifyWatchdog(title: "Warden: живых серверов нет",
                                        body: foreign
                                            ? "Никто из «Приоритета» не ответил. Жду смены сети или твоего выбора."
                                            : "Сеть блокирует зарубежный трафик, из «Приоритета» никто не ответил. Жду.",
                                        tag: current, force: true)
                }
                gaveUp = true
            }
        }
    }
}

/// Есть ли интернет вообще: хотя бы один из нескольких адресов отвечает напрямую.
/// Разные адреса и порты (53 и 443), потому что сеть оператора нередко режет
/// какой-то один, а в остальном интернет работает.
private static func internetReachable() async -> Bool {
    guard hasPhysicalNetwork() else { return false }
    let targets: [(String, Int)] = [("1.1.1.1", 443), ("8.8.8.8", 53), ("77.88.8.8", 53),
                                    ("1.1.1.1", 53), ("77.88.8.8", 443), ("8.8.8.8", 443)]
    for (host, port) in targets {
        if await TcpPing.measure(host: host, port: port, timeout: 3) != nil { return true }
    }
    return false
}

/// Прямой TCP-пинг мимо туннеля: сокеты расширения ходят через физический
/// интерфейс, поэтому это честная проверка доступности сети, а не туннеля.
private static func directAlive(_ host: String, _ port: Int) async -> Bool {
    await TcpPing.measure(host: host, port: port, timeout: 5) != nil
}

    /// Сервер отвечает? N попыток из настроек («Неудачных проб подряд» →
    /// «Попыток пробы»): живым считаем при ≥2 успехах — разовый таймаут
    /// не объявляет сервер мёртвым, но и один успех на трёх мёртвых тоже.
    /// Пауза между попытками 1 с: на мобильном хендшейк легко живёт дольше 5 с.
    private static func isAlive(tag: String, meta: TunnelMeta) async -> Bool {
        let attempts = max(3, meta.failoverProbes)
        var hits = 0
        for index in 0..<attempts {
            if await Self.aliveOnce(tag: tag, meta: meta) {
                hits += 1
                if hits >= 2 { return true }
            }
            if index < attempts - 1 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        return false
    }

    private static func aliveOnce(tag: String, meta: TunnelMeta) async -> Bool {
        if let port = meta.ports[tag] {
            // Время проверки + 5 с на хендшейк (было окно 10 с — примерно то же).
            return await Probe.aliveMillis(port: port, limit: Self.probeTime(meta),
                                           bytes: Self.probeVolume(meta), setup: 5,
                                           viaTransfer: meta.probeTransfer ?? true) != nil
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
    private func startRecovery() {
        recoveryTask?.cancel()
        recoveryTask = Task {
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
                // failoverRecheck == 0 — упавшие не перепроверяются вовсе:
                // вернуться можно только выбором вручную.
                guard meta.failoverRecheck > 0 else { continue }
                for tag in order {
                    guard let since = pending[tag],
                          Date().timeIntervalSince(since) >= TimeInterval(meta.failoverRecheck) else { continue }
                    let alive: Bool
                    if tag == meta.transportTag {
                        // Транспорт ленивый: поднимаем только чтобы проверить, и сразу
                        // гасим — 9000 остаётся свободным. Кнопка «вернуться» поднимет
                        // его заново сама (команда switch).
                        if Self.startTurnableLazily() {
                            alive = await Self.measureTransport(tag) != nil
                        } else {
                            alive = false
                        }
                        Self.stopTurnableIfRunning()
                    } else {
                        alive = await Self.isAlive(tag: tag, meta: meta)
                    }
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
                        // Предложение с кнопкой: «Вернуться на него?» — сам не переключает.
                        Self.notifyReturnOffer(name: meta.names[tag] ?? tag, tag: tag)
                        returnedAny = true
                        break
                    }
                }
            }
        }
    }

    /// Уведомление о событии сторожа: переключение сервера, перезапуск ядра.
    ///
    /// Расширение может показать баннер само, но система вправе его не пропустить —
    /// поэтому событие дублируется в App Group и попадёт в журнал приложения.
    private static var lastNotifyAt = Date.distantPast
    /// Статик читают и пишут сторож, монитор связи и перебор из разных задач.
    private static let notifyLock = NSLock()
    private static func notifyWatchdog(title: String, body: String, tag: String = "", force: Bool = false) {
        // Один баннер не чаще раза в минуту: при флаппинге иначе завалит экран.
        notifyLock.lock()
        // `force` — для редких переходов «интернет пропал / появился»: они не должны
        // теряться из-за минутного ограничителя и приходят строго по одному.
        let allowed = force || Date().timeIntervalSince(lastNotifyAt) > 60
        if allowed { lastNotifyAt = Date() }
        notifyLock.unlock()
        guard allowed else {
            TunnelLog.write("сторож: \(title) — \(body) (без баннера, слишком часто)")
            return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: "warden.watchdog.status", // новый баннер заменяет прежний, а не копится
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

    /// Предложение вернуться на сервер: баннер с кнопкой «Вернуться» (категория
    /// `warden.switch`). Сами не переключаем — решение за человеком. Кнопка работает
    /// без выхода приложения на экран: обработчик в приложении шлёт расширению
    /// команду `switch` (см. NotificationRouter).
    private static func notifyReturnOffer(name: String, tag: String,
                                          title: String = "Warden: свой сервер снова работает",
                                          body: String? = nil) {
        let text = body ?? "«\(name)» отвечает. Вернуться на него?"
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = text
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
        event.title = title
        event.body = name + " — можно вернуться"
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
            // Параллельно, но не более 6 одновременно: последовательный перебор
            // 12 мёртвых серверов с таймаутом 3 с занимал по полминуты.
            await withTaskGroup(of: (String, Int?).self) { group in
                var iterator = tags.makeIterator()
                var running = 0
                while running < 6, let tag = iterator.next() {
                    group.addTask { (tag, await ClashApi.delay(tag: tag, url: target, timeout: timeout)) }
                    running += 1
                }
                while let (tag, delay) = await group.next() {
                    if let delay { result[tag] = delay }
                    if let next = iterator.next() {
                        group.addTask { (next, await ClashApi.delay(tag: next, url: target, timeout: timeout)) }
                    }
                }
            }
            return Self.json(["delays": result])
        case "switch":
            let tag = object["tag"] as? String ?? ""
            let selector = object["selector"] as? String
                ?? TunnelMeta.read()?.selector ?? "proxy"
            let previous = await ClashApi.selected(in: selector)
            // Переключаемся на Turnable (кнопка «вернуться» из уведомления и т.п.) —
            // транспорт поднимаем по требованию: 9000 держим свободным, пока он не нужен.
            if let meta = TunnelMeta.read(), tag == meta.transportTag {
                if !Self.startTurnableLazily() {
                    TunnelLog.write("переключение: Turnable не поднялся — 9000 занят?")
                }
            }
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
            // Ушли с Turnable на обычный сервер — гасим транспорт, 9000 свободен.
            if ok, let meta = TunnelMeta.read(), tag != meta.transportTag {
                Self.stopTurnableIfRunning()
            }
            return ok ? Self.json(["ok": true])
                      : Self.json(["ok": false, "error": "селектор \(selector) не принял \(tag)"])
        case "probe":
            // Полная проба через пробный вход этого сервера: задержка, выходной IP и страна.
            let tag = object["tag"] as? String ?? ""
            guard let port = TunnelMeta.read()?.ports[tag] else {
                return Self.json(["ok": false, "error": "нет пробного входа"])
            }
            // literal — проба по IP-литералу 1.1.1.1 без DNS (эндпоинтам: WG/AWG/WARP).
            let literal = object["literal"] as? Bool ?? false
            let seconds = timeout > 0 ? max(1.0, Double(timeout) / 1000) : Probe.baseTimeout
            let result = await Probe.timed(port: port, timeout: seconds, addressOnly: literal)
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
        defer { session.invalidateAndCancel() }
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
        var fileLimit = rlimit(rlim_cur: 0, rlim_max: 0)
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

    /// Xray-helper для XHTTP-серверов пула: socks-входы, в которые ходит sing-box.
    /// Без helper'а эти outbound'ы не подключаются (sing-box не умеет XHTTP).
    private func startXrayHelper() {
        guard let meta = TunnelMeta.read(), !meta.xhttpLinks.isEmpty else { return }
        let config = XrayConfig.helperConfig(links: meta.xhttpLinks, ports: meta.xhttpPorts)
        if XrayTunnel.startHelper(config: config) {
            TunnelLog.write("xray helper: поднят, XHTTP-серверов \(meta.xhttpLinks.count)")
        }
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
            // Шаг 1 — смена UUID бандла (обновление приложения).
            let appRoot = Bundle.main.bundleURL
                .deletingLastPathComponent()   // .../Warden.app/PlugIns
                .deletingLastPathComponent()   // .../Warden.app
            // Шаг 2 — любой несуществующий путь rule-set'а: перебазируем на
            // актуальный бандл/каталог sets по имени файла; если файла нет нигде —
            // выкидываем набор и его ссылки из правил. Туннель обязан стартовать.
            guard var root = (try? JSONSerialization.jsonObject(with: Data(config.utf8))) as? [String: Any],
                  var route = root["route"] as? [String: Any],
                  let ruleSets = route["rule_set"] as? [[String: Any]] else {
                return regexRewritten(config, appRoot: appRoot)
            }
            var kept: [[String: Any]] = []
            var keptTags: Set<String> = []
            var rebased = 0
            var dropped: [String] = []
            for var set in ruleSets {
                guard let tag = set["tag"] as? String else { kept.append(set); continue }
                let raw = set["path"] as? String ?? ""
                if let existing = RuleStore.existingPath(forStalePath: raw) {
                    if existing != raw {
                        set["path"] = existing
                        rebased += 1
                    }
                    kept.append(set)
                    keptTags.insert(tag)
                } else {
                    dropped.append(tag)
                }
            }
            route["rule_set"] = kept
            if !dropped.isEmpty {
                route["rules"] = (route["rules"] as? [[String: Any]] ?? []).compactMap { rule in
                    guard let refs = rule["rule_set"] as? [String] else { return rule }
                    let keep = refs.filter { keptTags.contains($0) }
                    if keep.isEmpty { return nil }
                    if keep.count == refs.count { return rule }
                    var copy = rule
                    copy["rule_set"] = keep
                    return copy
                }
                // DNS-правила ссылаются на те же теги: не отфильтровать их —
                // ядро падает на первом dns rule («rule-set not found») и туннель
                // не поднимается вовсе, сколько ни повторяй старт.
                var dnsDropped = 0
                if var dns = root["dns"] as? [String: Any],
                   let dnsRules = dns["rules"] as? [[String: Any]] {
                    // changed — любое отличие от исходных правил: и полное выпадение,
                    // и подрезка списка наборов. Раньше подрезка считалась «без изменений»
                    // (число правил то же), правка не записывалась, и ядро падало
                    // на dns rule с отсутствующим набором — бесконечный рестарт туннеля.
                    var changed = false
                    let filtered = dnsRules.compactMap { rule -> [[String: Any]]? in
                        guard let refs = rule["rule_set"] as? [String] else { return [rule] }
                        let keep = refs.filter { keptTags.contains($0) }
                        if keep.isEmpty { dnsDropped += 1; changed = true; return nil }
                        if keep.count == refs.count { return [rule] }
                        changed = true
                        var copy = rule
                        copy["rule_set"] = keep
                        return [copy]
                    }
                    if changed {
                        dns["rules"] = filtered.flatMap { $0 }
                        root["dns"] = dns
                    }
                }
                TunnelLog.write("config: наборы без файла сброшены — " + dropped.joined(separator: ", ")
                                + (dnsDropped > 0 ? " (dns-правил: \(dnsDropped))" : ""))
            }
            if rebased > 0 {
                TunnelLog.write("config: перебазировал \(rebased) rule-set на актуальные пути")
            }
            root["route"] = route
            guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]),
                  let json = String(data: data, encoding: .utf8) else { return regexRewritten(config, appRoot: appRoot) }
            return json
        }

        /// Старый шаг: только замена UUID бандла в строке (оставлен как запасной путь,
        /// если конфиг не разбирается как JSON).
        func regexRewritten(_ config: String, appRoot: URL) -> String {
            let pattern = "/(?:private/)?var/containers/Bundle/Application/[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}/Warden\\.app"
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
        // Turnable-транспорт до ядра: wireguard-эндпоинт конфига смотрит на
        // 127.0.0.1:9000, и без него подключение WireTurn-профиля молча не живёт.
        // Но держим 9000 занятым только когда он реально нужен (выбран этот транспорт):
        // при обычном сервере порт свободен для пинга Turnable из приложения, а
        // транспорт поднимется по требованию — сторожем перед проверкой кандидата
        // или при переключении на него.
        if let meta = TunnelMeta.read(), let turnableJSON = meta.turnableConfig,
           !turnableJSON.isEmpty {
            var setupError: NSError?
            let basePath = Shared.containerURL?.path
                ?? FileManager.default.temporaryDirectory.path
            if LibboxTurnableSetup(basePath, false, &setupError) {
                if let transportTag = meta.transportTag,
                   meta.tags[meta.selectedID] == transportTag {
                    var startError: NSError?
                    Self.turnableReadyAt = nil
                    Self.turnableQuotaExhausted = false
                    LibboxTurnableSetLogSink(Self.turnableReadySink)
                    if LibboxTurnableStart(turnableJSON, "127.0.0.1:9000", &startError) {
                        TunnelLog.write("turnable: транспорт поднят в расширении (127.0.0.1:9000)")
                    } else {
                        LibboxTurnableSetLogSink(nil)
                        TunnelLog.write("turnable: старт не удался — "
                            + (startError?.localizedDescription ?? "?"))
                    }
                } else {
                    TunnelLog.write("turnable: отложен — 9000 свободен (активен обычный сервер)")
                }
            } else {
                TunnelLog.write("turnable: setup не удался — "
                    + (setupError?.localizedDescription ?? "?"))
            }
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


/// Пропускает не больше одного сбора статистики за раз.
final class StatsGate {
    private let lock = NSLock()
    private var busy = false

    func tryBegin() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if busy { return false }
        busy = true
        return true
    }

    func end() {
        lock.lock()
        busy = false
        lock.unlock()
    }
}

/// Лог-сивок Turnable в расширении: ловим событие подъёма транспорта
/// (`first peer connected`), чтобы сторож мерил его пробой сразу после старта,
/// а не по фиксированному таймеру.
final class TurnableReadySink: NSObject, LibboxLibboxLogSinkProtocol {
    func writeLog(_ message: String?) {
        guard let message else { return }
        // Готовность — по пулу пиров (`active peers … to=10 wanted=10`), а не по
        // первому пиру: в момент `first peer connected` пути ещё добавляются.
        PacketTunnelProvider.noteTurnablePeers(message)
    }
}
