import Foundation

/// Сбор статистики трафика вне экранов: тикает всё время, пока приложение живо.
///
/// Источников два: ядро внутри приложения (Clash API на loopback) и системный туннель
/// (его Clash API живёт в процессе расширения, поэтому приложение читает снимок из App Group).
@MainActor
final class TrafficSampler: ObservableObject {
    static let shared = TrafficSampler()

    /// История для графика: 10 минут плюс запас.
    @Published private(set) var samples: [TrafficSample] = []
    /// Трафик с момента включения ядра (с учётом перезапусков).
    @Published private(set) var sessionDown: Int64 = 0
    @Published private(set) var sessionUp: Int64 = 0
    /// Скорость «на данный момент» — единственный источник для обеих вкладок.
    @Published private(set) var currentDown: Double = 0
    @Published private(set) var currentUp: Double = 0

    private weak var engine: DevEngine?
    private weak var tunnel: TunnelController?
    private weak var store: ProfileStore?
    private var task: Task<Void, Never>?
    /// Тег, который в прошлый раз был выбран в туннеле: по его смене понимаем,
    /// что сервер переключил сторож, и подтягиваем выбор в интерфейс.
    private var lastTunnelTag = ""

    private var coreDown: Int64 = 0
    private var coreUp: Int64 = 0
    private var baseDown: Int64 = 0
    private var baseUp: Int64 = 0
    private var prevDown: Int64 = 0
    private var prevUp: Int64 = 0
    private var prevAt: Date?
    /// Откуда берём цифры: «tunnel», «engine» или пусто. При смене источника счётчики
    /// ядра начинаются с нуля, а накопленное остаётся в базе.
    private var source = ""

    func attach(engine: DevEngine, tunnel: TunnelController? = nil, store: ProfileStore? = nil) {
        self.engine = engine
        if let tunnel { self.tunnel = tunnel }
        if let store { self.store = store }
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                await self?.tick()
            }
        }
    }

    private func tick() async {
        let tunnelStats = tunnel?.isConnected == true ? TunnelStats.read() : nil
        let engineRunning = engine?.running == true

        var running = false
        var down: Int64 = 0
        var up: Int64 = 0
        var activeName: String?
        var nowSource = ""

        if let tunnelStats {
            running = true
            nowSource = "tunnel"
            down = tunnelStats.downTotal
            up = tunnelStats.upTotal
            activeName = tunnelStats.tagNames[tunnelStats.selectedTag] ?? tunnelStats.selectedTag

            // Сторож в расширении мог переключить сервер: подтягиваем выбор в интерфейс.
            if tunnelStats.selectedTag != lastTunnelTag {
                lastTunnelTag = tunnelStats.selectedTag
                if let store, let meta = TunnelMeta.read(),
                   let pair = meta.tags.first(where: { $0.value == tunnelStats.selectedTag }),
                   let id = UUID(uuidString: pair.key), store.selectedID != id {
                    store.select(id)
                }
            }
        } else if engineRunning {
            let clash = await ClashApi.snapshot()
            running = true
            nowSource = "engine"
            down = clash.totals.download
            up = clash.totals.upload
            activeName = engine?.activeName
        }

        let now = Date()

        if nowSource != source {
            // Источник сменился (включили туннель или вернулись на ядро в приложении):
            // чужие счётчики не смешиваем, накопленное уходит в базу.
            baseDown = sessionDown
            baseUp = sessionUp
            coreDown = 0
            coreUp = 0
            source = nowSource
        }

        if running {
            if down < coreDown || up < coreUp {
                // Ядро перезапустилось (замеры пинга пересобирают конфиг): накопленное не теряем.
                baseDown += coreDown
                baseUp += coreUp
            }
            coreDown = down
            coreUp = up
            sessionDown = baseDown + coreDown
            sessionUp = baseUp + coreUp
        }

        let deltaDown = max(sessionDown - prevDown, 0)
        let deltaUp = max(sessionUp - prevUp, 0)
        let elapsed = prevAt.map { now.timeIntervalSince($0) } ?? 0

        if prevAt == nil {
            // Первая точка: скорость неизвестна, ставим ноль — иначе всплеск на старте.
            append(at: now, down: 0, up: 0, bytesDown: 0, bytesUp: 0)
        } else if elapsed > 0.5, elapsed < 10 {
            let downRate = Double(deltaDown) / elapsed
            let upRate = Double(deltaUp) / elapsed
            currentDown = downRate
            currentUp = upRate
            append(at: now, down: downRate, up: upRate, bytesDown: deltaDown, bytesUp: deltaUp)
            // Учёт «за всё время» по профилю — здесь же, без отдельного websocket.
            if running, let name = activeName, !name.isEmpty, deltaDown + deltaUp > 0 {
                TrafficStatsStore.shared.record(profile: name, up: deltaUp, down: deltaDown)
            }
        } else if elapsed >= 10 {
            // Был перерыв (фон, сон): вставляем нулевую точку, иначе линия графика
            // обрывается, и в коротком окне «пропадает» трафик, который был.
            currentDown = 0
            currentUp = 0
            append(at: now, down: 0, up: 0, bytesDown: 0, bytesUp: 0)
        }

        prevAt = now
        prevDown = sessionDown
        prevUp = sessionUp
    }

    /// Очистить историю графика: счётчики «с включения» и «за всё время» не трогаем.
    func clearHistory() {
        samples.removeAll()
        prevAt = nil
        currentDown = 0
        currentUp = 0
    }

    private func append(at date: Date, down: Double, up: Double,
                        bytesDown: Int64, bytesUp: Int64) {
        samples.append(TrafficSample(at: date, down: down, up: up,
                                     bytesDown: bytesDown, bytesUp: bytesUp,
                                     totalDown: sessionDown, totalUp: sessionUp,
                                     byOutbound: [:], bytesByOutbound: [:]))
        let horizon = date.addingTimeInterval(-620)
        if let first = samples.first, first.at < horizon {
            samples.removeAll { $0.at < horizon }
        }
    }

    /// Трафик за окно — разница итогов ядра между границами окна.
    func bytes(in seconds: TimeInterval, until: Date) -> (down: Int64, up: Int64) {
        let from = until.addingTimeInterval(-seconds)
        guard let last = samples.last else { return (0, 0) }
        guard let index = samples.firstIndex(where: { $0.at >= from }) else { return (0, 0) }
        let base = index > 0 ? samples[index - 1] : samples[index]
        return (max(last.totalDown - base.totalDown, 0), max(last.totalUp - base.totalUp, 0))
    }

    func samples(in seconds: TimeInterval, until: Date) -> [TrafficSample] {
        let from = until.addingTimeInterval(-seconds)
        return samples.filter { $0.at >= from }
    }
}
