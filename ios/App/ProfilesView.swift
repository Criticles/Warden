import SwiftUI
import UIKit

/// Доносит вертикальную прокрутку списка до SwiftUI. List — это UICollectionView,
/// то есть UIScrollView: подписываемся на его contentOffset через KVO. Прежний
/// способ с GeometryReader-строкой внутри списка не работал на iOS 15 — свёртка
/// шапки не срабатывала никогда.
private struct ScrollOffsetObserver: UIViewRepresentable {
    let onChange: (CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onChange: onChange) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        context.coordinator.attach(to: view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onChange = onChange
        context.coordinator.attach(to: uiView)
    }

    final class Coordinator: NSObject {
        var onChange: (CGFloat) -> Void
        private weak var scrollView: UIScrollView?
        private var observation: NSKeyValueObservation?

        init(onChange: @escaping (CGFloat) -> Void) { self.onChange = onChange }

        func attach(to view: UIView) {
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view, let found = view.enclosingScrollView() else { return }
                guard self.scrollView !== found else { return }
                self.scrollView = found
                self.observation = found.observe(\.contentOffset, options: [.new]) { [weak self] scroll, _ in
                    let y = scroll.contentOffset.y
                    DispatchQueue.main.async { self?.onChange(y) }
                }
            }
        }
    }
}

private extension UIView {
    /// Ближайший объемлющий UIScrollView (у List это UICollectionView).
    func enclosingScrollView() -> UIScrollView? {
        var current: UIView? = superview
        while let view = current {
            if let scroll = view as? UIScrollView { return scroll }
            current = view.superview
        }
        return nil
    }
}

/// Главный экран: подключение, быстрый сервер, папки и список серверов.
struct ProfilesView: View {
    @EnvironmentObject private var store: ProfileStore
    @EnvironmentObject private var engine: DevEngine
    @EnvironmentObject private var prefs: Prefs
    @EnvironmentObject private var rules: RuleStore
    @EnvironmentObject private var tunnel: TunnelController
    @Environment(\.scenePhase) private var scenePhase
    /// Скорости «на данный момент» — из общего сборщика, те же, что в «Соединениях».
    @ObservedObject private var sampler = TrafficSampler.shared

    @State private var folderID: UUID? = nil
    @State private var query = ""
    @State private var probeLine = ""
    /// Причина, по которой подключиться не удалось: показываем в карточке соединения.
    @State private var tunnelProblem: String?
    /// Якорь сортировки по пингу: место строки до старта её замера. Пока строка
    /// в тесте, она держится по якорю (кружок вместо числа, не прыгает вниз);
    /// результат пришёл — сортируется по новому пингу.
    @State private var placeAnchor: [UUID: Int] = [:]
    /// Список прокручен вниз: шапка свернулась до карточки соединения и кнопки
    /// «Подключиться к быстрому» включительно.
    @State private var headerCollapsed = false
    /// Content offset списка, когда он был наверху (отсчёт сворачивания шапки).
    @State private var scrollBaseline: CGFloat?
    /// Порядок строк, замороженный на время одиночного пинга: пока результата нет,
    /// список по пингу не пересортировывается — строка, которую меряем, стоит на месте.
    @State private var frozenOrder: [UUID]?
    /// Активный сервер, поднятый наверх после запуска приложения (выше избранных).
    /// Снимается, когда список начинает сортироваться сам (пинг, смена сортировки).
    @State private var launchTop: UUID?
    /// Ставим активный сервер наверх один раз за запуск процесса: статик переживает
    /// пересоздание экрана внутри одной сессии, а после полного закрытия — сбрасывается.
    private static var launchTopApplied = false
    /// Один лист на экран: iOS 15 держит только последний `.sheet` из цепочки, остальные
    /// молча не открываются.
    private enum Sheet: Identifiable {
        case add, scanner, subscriptions, log, newFolder, chain, warp
        case qr(Profile), note(Profile), details(Profile), rename(Profile)

        var id: String {
            switch self {
            case .add: return "add"
            case .scanner: return "scanner"
            case .subscriptions: return "subscriptions"
            case .log: return "log"
            case .newFolder: return "newFolder"
            case .chain: return "chain"
            case .warp: return "warp"
            case .qr(let profile): return "qr-\(profile.id.uuidString)"
            case .note(let profile): return "note-\(profile.id.uuidString)"
            case .details(let profile): return "details-\(profile.id.uuidString)"
            case .rename(let profile): return "rename-\(profile.id.uuidString)"
            }
        }
    }

    @State private var sheet: Sheet?
    @State private var createFolderPicker = false
    /// Сколько проверок WARP подряд не прошло — на третьей меняем эндпоинт.
    @State private var warpFailures = 0
    /// Сервер, который переносим или копируем в другую папку.
    @State private var movingProfile: Profile?
    @State private var copyingProfile: Profile?
    private let warpWatchdog = Timer.publish(every: 45, on: .main, in: .common).autoconnect()
    /// Пользователь явно выбрал «＋ Новая папка» — показываем поле имени даже без ссылки.
    @State private var customFolder = false
    @State private var addText = ""
    @State private var addTitle = ""
    @State private var createFolder = true
    @State private var noteText = ""
    @State private var renameText = ""
    /// Панель про транспорт рисуем поверх списка, а не отдельным окном: полноэкранный
    /// sheet превращал весь экран в тёмное пятно, и было непонятно, что происходит.
    @State private var transportAskShown = false
    @State private var transportMoveShown = false
    /// Сколько проб подряд не ответило и когда проверяли в прошлый раз.
    @State private var failStreak = 0
    @State private var failoverCheckedAt = Date.distantPast
    /// Счётчики ядра на прошлой проверке: по разнице видно, ушёл трафик и вернулось ли что-то.
    @State private var failoverTraffic: (up: Int64, down: Int64)?
    /// Запись «трафик идёт в одну сторону» — один раз на эпизод, чтобы не забивать журнал.
    @State private var failoverNoteLogged = false
    /// Сколько транспортных профилей в текущей серии и запомнить ли ответ.
    @State private var transportCount = 0
    @State private var transportRemember = false
    /// Серия, отложенная до ответа на вопрос про транспорт.
    @State private var pendingSeries: [Profile] = []
    @State private var folderName = ""
    /// Куда класть новую подписку, когда выбрано «в существующую папку».
    @State private var targetFolderID: UUID?

    @StateObject private var stats = TrafficStatsStore.shared

    // MARK: - Данные

    private var rowsByID: [UUID: DevEngine.BulkRow] {
        var map: [UUID: DevEngine.BulkRow] = [:]
        for row in engine.bulk { map[row.id] = row }
        // Прошлые удачные замеры с диска: без них после перезапуска приложения
        // все строки снова показывают «Пинг», хотя серверы уже измерялись.
        for profile in store.profiles where map[profile.id] == nil {
            guard let cached = ProbeCache.result(for: profile.id) else { continue }
            map[profile.id] = DevEngine.BulkRow(id: profile.id, name: profile.name,
                                                badge: profile.badge ?? profile.kind.title,
                                                result: cached, note: nil, done: true)
        }
        return map
    }

    private var visible: [Profile] {
        var filtered: [Profile] = []
        for profile in store.profiles {
            let inFolder = folderID == nil || profile.folderID == folderID
            guard inFolder else { continue }
            if query.isEmpty {
                filtered.append(profile)
            } else if profile.name.localizedCaseInsensitiveContains(query)
                        || (profile.badge ?? profile.kind.title).localizedCaseInsensitiveContains(query) {
                filtered.append(profile)
            }
        }
        let map = rowsByID
        var ordered = filtered
        switch prefs.sortOrder {
        case .name:
            // Сортируем по самому названию сервера: флаг и код страны в начале строки
            // сбивали порядок, потому что сравнивались бы эмодзи, а не текст.
            ordered.sort {
                let left = Self.sortKey($0)
                let right = Self.sortKey($1)
                let byName = left.localizedCaseInsensitiveCompare(right)
                if byName == .orderedSame {
                    return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
                return byName == .orderedAscending
            }
        case .kind:
            ordered.sort {
                ($0.badge ?? $0.kind.title).localizedCaseInsensitiveCompare($1.badge ?? $1.kind.title) == .orderedAscending
            }
        case .ping:
            // Автосортировка: строка в замере держит прежнее место (кружок вместо
            // числа), результат пришёл — встаёт на своё место по новому пингу.
            // На время одиночного пинга порядок заморожен: строка, которую меряем,
            // не переезжает, пока не придёт результат.
            if let frozen = frozenOrder, !frozen.isEmpty {
                ordered.sort {
                    (frozen.firstIndex(of: $0.id) ?? Int.max) < (frozen.firstIndex(of: $1.id) ?? Int.max)
                }
            } else {
                ordered.sort { ping($0, map) < ping($1, map) }
            }
        case .country:
            ordered.sort { country($0, map) < country($1, map) }
        }
        if prefs.favoriteFirst {
            ordered.sort { $0.favorite && !$1.favorite }
        }
        // После запуска приложения активный сервер — выше всех, даже избранных.
        // Флаг снимается, как только список начинает сортироваться сам.
        if let top = launchTop, let index = ordered.firstIndex(where: { $0.id == top }) {
            let item = ordered.remove(at: index)
            ordered.insert(item, at: 0)
        }
        return ordered
    }

    /// «🇩🇪 DE marianne-martindale vless» → «marianne-martindale vless»:
    /// убираем флаг и двухбуквенный код страны, чтобы сортировка шла по имени.
    private static func sortKey(_ profile: Profile) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in profile.name.unicodeScalars where !(0x1F1E6...0x1F1FF).contains(scalar.value) {
            scalars.append(scalar)
        }
        let stripped = String(scalars).trimmingCharacters(in: .whitespaces)
        let parts = stripped.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        if parts.count == 2 {
            let code = String(parts[0])
            if code.count == 2, code.uppercased() == code, code.allSatisfy({ $0.isLetter }) {
                return String(parts[1])
            }
        }
        return stripped
    }

    private var aliveCount: Int { aliveCount(rowsByID) }

    /// Сколько видимых серверов ответило в последнем замере. Карту строк передаём
    /// готовой: иначе на каждый заголовок и каждую строку список заново собирался бы.
    private func aliveCount(_ map: [UUID: DevEngine.BulkRow]) -> Int {
        var count = 0
        for profile in visible {
            // Считаем по свежему замеру: строка есть — смотрим только её результат
            // (старые пинги стёрты на старте теста, провал — не активен). Раньше
            // при провале подставлялся прошлый удачный результат, и счётчик не менялся.
            guard let row = map[profile.id] else { continue }
            if row.failed != true, row.result?.ok == true { count += 1 }
        }
        return count
    }

    /// Один размер шрифта на все названия сразу.
    ///
    /// Если самое длинное название не помещается в строку, уменьшаем шрифт у всего списка —
    /// иначе названия в соседних строках выглядят по-разному. Считаем по реальной ширине
    /// текста, а не по числу символов: кириллица и эмодзи флагов меряются по-разному.
    private var nameFontSize: CGFloat {
        let base: CGFloat = 15
        // Экран минус отступы строки (16+16), кружок выбора (18), отступы HStack и колонка пинга.
        let available = UIScreen.main.bounds.width - 32 - 18 - 10 - 6 - ServerRow.pillWidth
        guard available > 60 else { return base }
        let font = UIFont.systemFont(ofSize: base, weight: .medium)
        var needed = base
        for profile in visible {
            let width = (profile.name as NSString).size(withAttributes: [.font: font]).width
            guard width > available else { continue }
            needed = min(needed, base * available / width)
        }
        // Ниже 12,5 pt текст перестаёт читаться, поэтому дальше не уменьшаем: слишком длинное
        // имя обрезается многоточием (одна строка), а целиком видно в подробностях по долгому нажатию.
        return max(12.5, (needed * 10).rounded(.down) / 10)
    }

    private var fastest: Profile? {
        var best: Profile?
        var bestMillis = Int.max
        let map = rowsByID
        for profile in visible {
            guard let millis = map[profile.id]?.result?.millis else { continue }
            if millis < bestMillis {
                bestMillis = millis
                best = profile
            }
        }
        return best
    }

    /// Трафик выбранной папки: сумма по всем её серверам («Все» — по всем серверам).
    private var folderTraffic: (up: Int64, down: Int64) {
        var up: Int64 = 0
        var down: Int64 = 0
        for profile in store.profiles where folderID == nil || profile.folderID == folderID {
            let total = stats.total(profile: profile.name)
            up += total.up
            down += total.down
        }
        return (up, down)
    }

    var body: some View {
        NavigationView {
            // Шапка снова внутри списка (заголовок секции): экран листается целиком,
            // строки уходят под шапку. Поля списка у заголовка снимает listRowInsets —
            // иначе фон шапки рисовался «квадратом» с полосами по краям.
            serverList
            .background(Color(uiColor: .systemBackground).ignoresSafeArea())
            // Непрозрачная панель навигации (iOS 16+): иначе при прокрутке списка под
            // неё iOS накладывает материал-размытие. Средствами SwiftUI, а не глобальным
            // UINavigationBarAppearance — тот убирал заголовок «Серверы».
            .modifier(OpaqueNavigationBar())
            // После полного перезапуска приложения активный сервер поднимается
            // в самый верх списка (выше избранных) — один раз за запуск процесса.
            .onAppear {
                guard !Self.launchTopApplied else { return }
                Self.launchTopApplied = true
                launchTop = store.selectedID
            }
            .onReceive(NotificationCenter.default.publisher(for: .throneOpenGroups)) { _ in
                sheet = .subscriptions
            }
            .onReceive(warpWatchdog) { _ in
                Task {
                    await checkWARPHealth()
                    await checkFailover()
                }
            }

            // Заголовок «Серверы» — свой, внутри шапки (см. pinnedHeader): системный
            // large title в List с закреплённым заголовком секции не рисовался, и сверху
            // оставалась пустая чёрная полоса. Панель навигации — только с кнопками.
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            // Вернулся в приложение — старая строка статуса уже неактуальна: она
            // оставалась висеть после серии замеров и читалась как текущее состояние.
            .onChange(of: scenePhase) { phase in
                guard phase == .active else { return }
                probeLine = ""
                // Пока приложение спало, VPN мог подняться или упасть: уведомлений
                // об этом не приходило, и карточка показывала устаревшее состояние.
                tunnel.refreshNow()
            }
            .onChange(of: prefs.sortOrder) { _ in
                placeAnchor = [:]
                launchTop = nil
            }
            // Серия или одиночный пинг закончились — снимаем заморозку порядка,
            // список пересобирается по свежим пингам.
            .onChange(of: engine.bulkRunning) { running in
                if running { launchTop = nil }
                if !running { frozenOrder = nil }
            }
            .searchable(text: $query, prompt: "Сервер или протокол")
            .toolbar { toolbarContent }
            .overlay(
                Group {
                    if let moving = movingProfile ?? copyingProfile {
                        let isCopy = copyingProfile != nil
                        FolderChoiceSheet(
                            title: isCopy ? "Куда скопировать" : "Куда переместить",
                            defaultTitle: "В новую папку",
                            defaultDetail: moving.name,
                            // Папка, где сервер уже лежит, в списке не нужна:
                            // «переместить туда, где он и так есть» — пустое действие.
                            options: store.folders.filter { $0.id != moving.folderID }.map { folder in
                                FolderChoiceSheet.Option(id: folder.id,
                                                         title: folder.name,
                                                         detail: String(store.count(in: folder.id)),
                                                         isDefault: false)
                            },
                            onDefault: {
                                let folder = store.addFolder(name: moving.name).id
                                finishMove(moving, to: folder, copy: isCopy)
                            },
                            onPick: { option in
                                finishMove(moving, to: option.id, copy: isCopy)
                            },
                            onNew: {
                                let folder = store.addFolder(name: moving.name).id
                                finishMove(moving, to: folder, copy: isCopy)
                            },
                            onCancel: {
                                withAnimation(.easeOut(duration: 0.15)) {
                                    movingProfile = nil
                                    copyingProfile = nil
                                }
                            }
                        )
                    }
                    if transportAskShown {
                        TransportPromptSheet(mode: .ask, count: transportCount,
                                             remember: $transportRemember,
                                             onConfirm: {
                            if transportRemember { prefs.transportProbe = "yes" }
                            let targets = pendingSeries
                            withAnimation(.easeOut(duration: 0.15)) { transportAskShown = false }
                            startSeries(targets)
                        },
                                             onDecline: {
                            if transportRemember { prefs.transportProbe = "no" }
                            let targets = pendingSeries.filter { !Self.isTransport($0) }
                            pendingSeries = []
                            withAnimation(.easeOut(duration: 0.15)) { transportAskShown = false }
                            startSeries(targets)
                            // Транспорт остался за бортом — предлагаем убрать его в отдельную папку.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                withAnimation(.easeOut(duration: 0.2)) { transportMoveShown = true }
                            }
                        })
                    }
                    if transportMoveShown {
                        TransportPromptSheet(mode: .move, count: transportCount,
                                             remember: .constant(false),
                                             onConfirm: {
                            moveTransportToFolder()
                            withAnimation(.easeOut(duration: 0.15)) { transportMoveShown = false }
                        },
                                             onDecline: {
                            withAnimation(.easeOut(duration: 0.15)) { transportMoveShown = false }
                        })
                    }
                }
            )
            .sheet(item: $sheet) { item in
                switch item {
                case .add:
                    addSheet
                case .newFolder:
                    newFolderSheet
                case .chain:
                    ChainSheet()
                case .warp:
                    WARPSheet()
                case .scanner:
                    scannerSheet
                case .subscriptions:
                    SubscriptionEditorView()
                case .log:
                    NavigationView { LogsView() }
                case .qr(let profile):
                    QRCodeSheet(title: "QR сервера", text: shareLink(profile) ?? profile.payload)
                case .note(let profile):
                    noteSheet(for: profile)
                case .details(let profile):
                    ServerDetailsView(profile: profile)
                case .rename(let profile):
                    renameSheet(for: profile)
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    // MARK: - Подключение

    /// Верхний блок: кнопка питания по центру, слева скорость и статус, справа страна,
    /// где находится пользователь. Часть закреплённой шапки списка, поэтому не Section.
    private var connectionBlock: some View {
        // Как в Throne на Android: слева от кнопки — скорость и статус, справа — страна,
        // где находится сам пользователь (регион устройства), а не выходная.
        let homeText = Probe.countryName(code: Self.deviceCountryCode, fallback: nil)
        let isOn = engine.running || tunnel.isActive
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                // Слева: ▲ отдача, ▼ приём, статус.
                VStack(alignment: .leading, spacing: 2) {
                    Text("▲ " + Format.rate(sampler.currentUp))
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    Text("▼ " + Format.rate(sampler.currentDown))
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    Text(isOn ? "Подключено" : "Выключено")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // Кнопка питания — по центру. Не блокируется на время «Пинга всех»:
                // нажатие останавливает замер (см. toggle), а не переключает VPN.
                // Во время пинга/замера скорости на кнопке крутится индикатор —
                // видно, что замер идёт; нажатие его и прекращает, VPN не трогая.
                PowerButton(on: isOn,
                            busy: engine.bulkRunning || engine.speedRunning != nil || tunnel.isConnecting) {
                    Task { await toggle() }
                }
                // Справа: страна, где находится пользователь (флаг + название).
                VStack(alignment: .trailing, spacing: 2) {
                    if let homeText {
                        Text(homeText)
                            .font(.footnote.weight(.medium))
                            .multilineTextAlignment(.trailing)
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.vertical, 8)

            // Короткие сообщения о ходе действий («туннель поднимается…», «меряю выход…»)
            // остались здесь — показываются, только пока непустые.
            if !probeLine.isEmpty {
                Text(probeLine)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .multilineTextAlignment(.center)
            }

            if let problem = tunnelProblem {
                VStack(alignment: .leading, spacing: 6) {
                    Text(problem)
                        .font(.caption)
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 14) {
                        Button("Повторить") { Task { await toggle() } }
                            .font(.caption.weight(.semibold))
                        Button("Журнал") { sheet = .log }
                            .font(.caption)
                    }
                }
            }

            if let error = engine.lastError, !engine.running, !error.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                    Spacer(minLength: 0)
                    Button("Журнал") { sheet = .log }
                        .font(.caption)
                }
            }
        }
    }

    // MARK: - Быстрый сервер

    private var fastestBlock: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let fastest, let result = rowsByID[fastest.id]?.result, result.ok {
                VStack(alignment: .leading, spacing: 7) {
                    Button {
                        Task {
                            await connect(fastest)
                            // Активный (быстрейший) сервер сразу встаёт в самый верх списка.
                            launchTop = fastest.id
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "bolt.horizontal.circle.fill")
                            Text("Подключиться к быстрому").font(.subheadline.weight(.semibold))
                            Spacer()
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 11)
                        .frame(maxWidth: .infinity)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.accent))
                    }
                    .buttonStyle(.plain)

                    // Подпись быстрого сервера (имя, страна, пинг) видна и в свёрнутой
                    // шапке: при прокрутке остаются карточка, кнопка и этот сервер.
                    HStack(spacing: 6) {
                        Text(fastest.name).font(.caption.weight(.medium)).lineLimit(1)
                        ProtocolBadge(text: fastest.badge ?? fastest.kind.title)
                    }
                    HStack(spacing: 6) {
                        Text(Probe.countryName(code: result.countryCode, fallback: result.country) ?? "—")
                            .font(.caption2)
                        Text((result.millis.map { String($0) + " мс" } ?? ""))
                            .font(.caption2.weight(.medium))
                            .foregroundColor(Theme.pingColor(result.millis))
                    }
                }
                .padding(.vertical, 2)
            } else if !headerCollapsed {
                Text("быстрый сервер появится после проверки — нажмите «Пинг всех»")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - Папки и кнопки

    private var folderBlock: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                FolderChip(title: "Все", count: store.profiles.count, selected: folderID == nil) {
                    folderID = nil
                }
                ForEach(store.folders) { item in
                    FolderChip(title: item.name,
                               count: store.count(in: item.id),
                               selected: folderID == item.id) {
                        folderID = item.id
                    }
                }
                Button {
                    folderName = ""
                    sheet = .newFolder
                } label: {
                    Image(systemName: "plus")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(Theme.accent)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color(uiColor: .tertiarySystemFill)))
                }
                .buttonStyle(.plain)
            }
            .padding(.vertical, 2)
            .padding(.horizontal, 16)
        }
        .padding(.vertical, 2)
    }

    /// Что показать вместо пустого списка: пустая папка, пустой поиск или вообще нет серверов.
    private var emptyText: String {
        if store.profiles.isEmpty { return "пока пусто — нажмите + сверху" }
        if let folderID, store.count(in: folderID) == 0 {
            return store.subscription(in: folderID) == nil
                ? "в этой папке пока нет серверов — добавьте их при импорте подписки"
                : "папка пустая — обновите подписку кнопкой ↻ в заголовке"
        }
        return "в этой папке ничего не нашлось"
    }

    /// Вторая строка заголовка: имя подписки из панели и сколько дней до её окончания.
    private var subscriptionSummary: String {
        guard let folderID, let subscription = store.subscription(in: folderID) else {
            return store.subscriptions.isEmpty ? "подписки нет" : ""
        }
        let name = subscription.name.isEmpty ? store.folderName(folderID) : subscription.name
        guard let expire = subscription.expire else { return name }
        let days = Calendar.current.dateComponents([.day], from: Date(), to: expire).day ?? 0
        return name + " · " + (days <= 0 ? "истекла" : String(days) + " дн.")
    }

    /// Закреплённая шапка: соединение, быстрый сервер, папки и шапка списка
    /// (счётчик, кнопки, подписка, трафик). Живёт вне List — поэтому фон идёт
    /// на всю ширину и до самого верха, а прокручиваются только строки.
    private var pinnedHeader: some View {
        let map = rowsByID
        let list = visible
        return VStack(alignment: .leading, spacing: 0) {
                // Крупный заголовок экрана — в самой шапке: системный large title в List
                // с закреплённым заголовком секции не рисовался (оставалась пустая полоса).
                if !headerCollapsed {
                    Text("Серверы")
                        .font(.system(size: 34, weight: .bold))
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                }
                connectionBlock
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                // «Подключиться к быстрому» — для всех сортировок, кроме «по пингу»:
                // там быстрейший и так вверху списка, блок не нужен.
                if prefs.sortOrder != .ping {
                    Divider().padding(.leading, 16)
                    fastestBlock
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                }
                // Вокруг папок — без разделителей: только отступ, сверху чуть больше.
                // При прокрутке всё, что ниже кнопки «Подключиться к быстрому»
                // (подпись, папки, шапка списка), убирается — шапка ниже.
                if !headerCollapsed {
                folderBlock
                    .padding(.top, 18)
                    .padding(.bottom, 14)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        // Заголовок папки тоже переносится, если не влезает в строку.
                        Text(folderID == nil ? "Все серверы" : store.folderName(folderID))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(String(list.count) + "/" + String(aliveCount(map)))
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer(minLength: 4)
                        if engine.bulkRunning || engine.speedRunning != nil {
                            HeaderButton(icon: "xmark", tint: .red) {
                                engine.cancelMeasurements()
                                probeLine = ""
                            }
                        } else {
                            HeaderButton(icon: "speedometer", tint: Theme.accent) {
                                speedAll()
                            }
                            .disabled(visible.isEmpty)
                            HeaderButton(icon: "waveform.path.ecg", tint: Theme.accent) {
                                checkAll()
                            }
                            .disabled(visible.isEmpty)
                        }
                        HeaderButton(icon: "arrow.clockwise", tint: Theme.accent) {
                            Task { await refreshCurrent() }
                        }
                        .disabled(store.subscriptions.isEmpty || store.loading)
                        Menu {
                            Picker("Сортировка", selection: $prefs.sortOrder) {
                                ForEach(Prefs.SortOrder.allCases) { order in
                                    Text(order.title).tag(order)
                                }
                            }
                        } label: {
                            Image(systemName: "arrow.up.arrow.down")
                                .font(.caption.weight(.semibold))
                                .frame(width: 26, height: 26)
                        }
                    }
                    if !subscriptionSummary.isEmpty {
                        Text(subscriptionSummary)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    Text("Трафик за всё время: ↑ " + Self.size(folderTraffic.up)
                         + " · ↓ " + Self.size(folderTraffic.down))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .systemBackground))
            .animation(.easeInOut(duration: 0.15), value: headerCollapsed)
    }

    /// Строки серверов — единственное, что прокручивается.
    private var serverList: some View {
        // Карта строк и размер шрифта считаются один раз на отрисовку: до этого каждая
        // строка пересчитывала их заново (25 строк × 25 серверов), и при «Пинг всех»,
        // когда список пересобирается на каждом результате, интерфейс заметно подвисал.
        let map = rowsByID
        let list = visible
        let size = nameFontSize
        return List {
            Section {
                if list.isEmpty {
                    Text(emptyText)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                ForEach(list) { profile in
                    row(profile, map: map, size: size)
                }
            } header: {
                // Шапка — заголовок секции: List закрепляет её сверху, а строки идут
                // под ней (листается весь экран). listRowInsets снимает поля списка
                // у заголовка — фон шапки от края до края, без полос по бокам.
                pinnedHeader
                    .listRowInsets(EdgeInsets())
            }
        }
        .listStyle(.plain)
        .background(Color(uiColor: .systemBackground))
        // Прокрутку ловим у самого UIScrollView списка (KVO по contentOffset):
        // по ней закреплённая шапка сворачивается до кнопки «Подключиться к быстрому».
        .background(ScrollOffsetObserver { y in
            if scrollBaseline == nil { scrollBaseline = y }
            let collapsed = y - (scrollBaseline ?? y) > 24
            if collapsed != headerCollapsed { headerCollapsed = collapsed }
        })
    }

    private func row(_ profile: Profile, map: [UUID: DevEngine.BulkRow], size: CGFloat) -> some View {
        // Активный сервер: его данные переехали из карточки в эту строку.
        let active = store.selectedID == profile.id
        let result = map[profile.id]?.result
        let activeIP: String? = {
            guard active, let raw = result?.ip, !raw.isEmpty else { return nil }
            return revealIP ? raw : masked(raw)
        }()
        // Над пингом — результат теста скорости этого сервера, когда он есть:
        // тот же вид, что у трафика за всё время, только зелёный и в объёме за секунду.
        let speedLine: String? = {
            // Идёт замер — показываем скорость по ходу, как в спид-тесте: сначала
            // растёт только ↓, с началом отдачи — ↑ рядом с итоговым ↓.
            if let live = engine.speedLive[profile.id] {
                if live.up > 0 {
                    return "↑ " + Self.tenthsRate(live.up) + " · ↓ " + Self.tenthsRate(live.down)
                }
                if live.down > 0 { return "↓ " + Self.tenthsRate(live.down) }
                return nil
            }
            guard let s = engine.speed[profile.id] else { return nil }
            // Мбит/с → байт/с и всегда один знак после запятой (округление до десятых).
            return "↑ " + Self.tenthsRate(s.upMbps * 125_000)
                + " · ↓ " + Self.tenthsRate(s.downMbps * 125_000)
        }()
        let traffic: String? = {
            guard active else { return nil }
            let total = stats.total(profile: profile.name)
            return "↑ " + Self.size(total.up) + " · ↓ " + Self.size(total.down)
        }()
        return ServerRow(profile: profile,
                  selected: active,
                  bulk: map[profile.id],
                  busy: engine.bulkRunning || engine.speedRunning != nil,
                  nameSize: size,
                  onPing: { ping(profile) },
                  ipText: activeIP,
                  speedText: speedLine,
                  trafficText: traffic,
                  speedBusy: engine.speedRunning == profile.id,
                  onIP: { withAnimation(.easeInOut(duration: 0.12)) { revealIP.toggle() } })
            // Строка во всю ширину телефона: без отступов карточки, как в настройках iOS.
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color(uiColor: .secondarySystemGroupedBackground))
            .contentShape(Rectangle())
            .onTapGesture { tap(profile) }
            .onLongPressGesture { sheet = .details(profile) }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button(role: .destructive) {
                    store.delete(profile)
                } label: {
                    Label("Удалить", systemImage: "trash")
                }
                Button {
                    Task { await connect(profile) }
                } label: {
                    Label("Подключить", systemImage: "power")
                }
                .tint(.green)
            }
            .swipeActions(edge: .leading) {
                Button {
                    store.toggleFavorite(profile)
                } label: {
                    Label(profile.favorite ? "Убрать" : "В избранное", systemImage: "star")
                }
                .tint(.yellow)
            }
            .contextMenu {
                Button { sheet = .details(profile) } label: {
                    Label("Сведения", systemImage: "info.circle")
                }
                Button { Task { await connect(profile) } } label: {
                    Label("Подключиться", systemImage: "power")
                }
                Button { ping(profile) } label: {
                    Label("Пинг", systemImage: "waveform.path.ecg")
                }
                Button { engine.runSpeedAll(profiles: [profile]) } label: {
                    Label("Скорость", systemImage: "speedometer")
                }
                Button {
                    movingProfile = profile
                } label: {
                    Label("Переместить в папку", systemImage: "folder")
                }
                Button {
                    copyingProfile = profile
                } label: {
                    Label("Скопировать в папку", systemImage: "doc.on.doc")
                }
                Button {
                    store.toggleFavorite(profile)
                } label: {
                    Label(profile.favorite ? "Убрать из избранного" : "В избранное",
                          systemImage: profile.favorite ? "star.slash" : "star")
                }
                Button {
                    renameText = profile.name
                    sheet = .rename(profile)
                } label: {
                    Label("Переименовать", systemImage: "pencil")
                }
                Button {
                    noteText = profile.userNote ?? ""
                    sheet = .note(profile)
                } label: {
                    Label(profile.userNote == nil ? "Добавить заметку" : "Изменить заметку",
                          systemImage: "text.bubble")
                }
                if shareLink(profile) != nil {
                    Button { UIPasteboard.general.string = shareLink(profile) } label: {
                        Label("Скопировать ссылку", systemImage: "doc.on.doc")
                    }
                    Button { UIPasteboard.general.string = deepLink(for: profile) } label: {
                        Label("Скопировать для Throne", systemImage: "link.badge.plus")
                    }
                    Button { sheet = .qr(profile) } label: {
                        Label("Показать QR", systemImage: "qrcode")
                    }
                }
                Divider()
                Button(role: .destructive) {
                    store.delete(profile)
                } label: {
                    Label("Удалить", systemImage: "trash")
                }
            }
    }

    // MARK: - Тулбар

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            DrawerButton()
        }
        ToolbarItem(placement: .navigationBarLeading) {
            // «Изм» только при меню снизу (вкладки): в боковом режиме она не нужна.
            if prefs.menuStyle == .tabs {
                Button("Изм") { sheet = .subscriptions }
            }
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            // Пункты меню рисуем через item(): у Label без явного цвета система при
            // открытии меню перекрашивает подписи и они «моргают» белым.
            Menu {
                Button {
                    // Буфер не читаем сами: вставка — только по кнопке в открывшемся окне.
                    addText = ""
                    addTitle = ""
                    targetFolderID = folderID
                    createFolder = true
                    sheet = .add
                } label: {
                    item("Добавить подписку", "plus.circle")
                }
                Button {
                    sheet = .chain
                } label: {
                    item("Создать цепочку", "link")
                }
                Button {
                    sheet = .warp
                } label: {
                    item("Создать WARP", "circle.grid.cross")
                }
                // Тот же разделитель, что над «Удалить все серверы».
                Divider()
                Button { Task { await refreshAll() } } label: {
                    item("Обновить серверы", "arrow.triangle.2.circlepath")
                }
                Button { checkAll() } label: {
                    item("Замерить пинг", "waveform.path.ecg")
                }
                Button { speedAll() } label: {
                    item("Замерить скорость", "speedometer")
                }
                Divider()
                Button(role: .destructive) {
                    store.removeAll()
                    folderID = nil
                    probeLine = ""
                } label: {
                    item("Удалить все серверы", "trash")
                }
            } label: {
                Image(systemName: "plus.circle.fill")
                    .font(.title3)
                    .foregroundColor(Theme.accent)
            }
            .transaction { $0.animation = nil }
        }
    }

    /// Пункт меню с постоянным цветом: подпись не перекрашивается при открытии меню.
    private func item(_ title: String, _ symbol: String) -> some View {
        Label {
            Text(title).foregroundColor(Color.primary)
        } icon: {
            Image(systemName: symbol)
        }
        .labelStyle(StaticMenuLabelStyle())
    }

    // MARK: - Шторки

    private var addSheet: some View {
        NavigationView {
            Form {
                Section {
                    TextField("https://…/sub/<токен>", text: $addText)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .keyboardType(.URL)
                }
                Section {
                    // Поле нужно только для новой папки; выбрал существующую — его нет.
                    if createFolder {
                        TextField(defaultFolderTitle, text: $addTitle)
                    }
                    // Кнопка открывает панель выбора папки.
                    Button {
                        withAnimation(.easeOut(duration: 0.15)) { createFolderPicker = true }
                    } label: {
                        HStack {
                            Text("Или выбрать существующую")
                                .foregroundColor(.primary)
                            Spacer()
                            if !createFolder {
                                Text(store.folderName(targetFolderID))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } header: {
                    Text("Куда добавить")
                } footer: {
                    Text(createFolder
                         ? "По умолчанию — новая папка с именем подписки. Одну и ту же подписку можно добавить сколько угодно раз: папки не сольются."
                         : "Серверы добавятся в выбранную папку рядом с теми, что там уже есть.")
                }
                Section {
                    Button {
                        let text = (UIPasteboard.general.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty { addText = text }
                    } label: {
                        Label("Взять из буфера обмена", systemImage: "doc.on.clipboard")
                    }
                    Button {
                        // Второй лист поверх первого iOS 15 не открывает: закрываем и ждём.
                        sheet = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { sheet = .scanner }
                    } label: {
                        Label("Сканировать QR", systemImage: "qrcode.viewfinder")
                    }
                } footer: {
                    Text("QR подписки или сервера — то же, что ссылка в поле выше.")
                }
            }
            .navigationTitle("Новая подписка")
            .navigationBarTitleDisplayMode(.inline)
            .overlay(
                Group {
                    if createFolderPicker {
                        FolderChoiceSheet(
                            title: "Куда добавить",
                            defaultTitle: "По умолчанию",
                            defaultDetail: defaultFolderTitle,
                            clearTitle: createFolder ? nil : "Отменить выбор",
                            options: store.folders.map { folder in
                                FolderChoiceSheet.Option(id: folder.id,
                                                         title: folder.name,
                                                         detail: String(store.count(in: folder.id)),
                                                         isDefault: false)
                            },
                            onDefault: {
                                createFolder = true
                                customFolder = false
                                withAnimation(.easeOut(duration: 0.15)) { createFolderPicker = false }
                            },
                            onPick: { option in
                                createFolder = false
                                targetFolderID = option.id
                                withAnimation(.easeOut(duration: 0.15)) { createFolderPicker = false }
                            },
                            onNew: {
                                createFolder = true
                                customFolder = true
                                withAnimation(.easeOut(duration: 0.15)) { createFolderPicker = false }
                            },
                            onClear: {
                                createFolder = true
                                customFolder = false
                                withAnimation(.easeOut(duration: 0.15)) { createFolderPicker = false }
                            },
                            onCancel: { withAnimation(.easeOut(duration: 0.15)) { createFolderPicker = false } }
                        )
                    }
                }
            )
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { sheet = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Добавить") { addSubscription() }
                        .disabled(addText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    /// Своя пустая папка: серверы можно добавить в неё потом, а имя поменять в «Изм.».
    private var newFolderSheet: some View {
        NavigationView {
            Form {
                Section {
                    TextField("Название папки", text: $folderName)
                } footer: {
                    Text("Одинаковые названия разрешены: папки различаются внутренне. Переименовать можно в «Изм.».")
                }
            }
            .navigationTitle("Новая папка")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { sheet = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Создать") {
                        let created = store.addFolder(name: folderName)
                        sheet = nil
                        folderID = created.id
                    }
                    .disabled(folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private var scannerSheet: some View {
        NavigationView {
            QRScannerView { code in
                sheet = nil
                // Тот же лист с выбором папки, что и для ссылки: скрытого создания нет.
                addText = code
                addTitle = ""
                targetFolderID = store.lastFolderID
                createFolder = true
                // Сканер закрылся — лист выбора папки открываем после закрытия.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    sheet = .add
                }
            }
            .ignoresSafeArea()
            .navigationTitle("Наведите камеру на QR")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { sheet = nil }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func renameSheet(for profile: Profile) -> some View {
        NavigationView {
            Form {
                Section {
                    TextField("Название", text: $renameText)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                } footer: {
                    Text("Своё имя сохранится и при следующем обновлении подписки.")
                }
            }
            .navigationTitle("Название сервера")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { sheet = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        store.setTitle(renameText, for: profile)
                        sheet = nil
                    }
                    .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func noteSheet(for profile: Profile) -> some View {
        NavigationView {
            Form {
                Section {
                    TextEditor(text: $noteText).frame(minHeight: 120)
                }
            }
            .navigationTitle("Заметка")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { sheet = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        store.setNote(noteText, for: profile)
                        sheet = nil
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    // MARK: - Действия

    /// Место провалившегося замера в списке: после всех, у кого пинг есть,
    /// но до тех, что ещё пингуются (у них Int.max — самый низ).
    private static let unavailableRank = 1_000_000_000

    private func ping(_ profile: Profile, _ map: [UUID: DevEngine.BulkRow]) -> Int {
        if let row = map[profile.id] {
            if !row.done {
                // «Пинг всех»: сортируем сразу по приходящим результатам;
                // те, что ещё пингуются, — в самом низу, ниже «Недоступен».
                if engine.seriesRunning { return Int.max }
                // Одиночный пинг: пока идёт тест, строка держит прежнее место.
                return placeAnchor[profile.id] ?? Int.max
            }
            if row.failed { return Self.unavailableRank }
            return row.result?.millis ?? Self.unavailableRank
        }
        return Int.max
    }

    /// Запомнить место строки перед замером: пока результат не пришёл, сортировка
    /// по пингу держит её на этом месте (раньше строка прыгала вниз на старте теста).
    private func rememberPlace(_ profile: Profile) {
        placeAnchor[profile.id] = rowsByID[profile.id]?.result?.millis ?? Int.max
    }

    private func country(_ profile: Profile, _ map: [UUID: DevEngine.BulkRow]) -> String {
        map[profile.id]?.result?.countryCode ?? "ZZ"
    }

    private static func size(_ bytes: Int64) -> String {
        Format.size(bytes)
    }

    /// Скорость в объёме за секунду, всегда с одним знаком после запятой — «32,1 МБ/с»:
    /// для строки скорости сервера нужно ровное округление до десятых.
    private static func tenthsRate(_ bytesPerSecond: Double) -> String {
        let units = ["Б/с", "КБ/с", "МБ/с", "ГБ/с", "ТБ/с"]
        var value = bytesPerSecond.isFinite ? max(bytesPerSecond, 0) : 0
        var index = 0
        while value >= 1024, index < units.count - 1 {
            value /= 1024
            index += 1
        }
        let text = String(format: "%.1f", value).replacingOccurrences(of: ".", with: ",")
        return text + " " + units[index]
    }

    /// Код страны, где находится сам пользователь (регион устройства) — для подписи
    /// справа от кнопки питания; это не страна выхода активного сервера.
    private static var deviceCountryCode: String? {
        if #available(iOS 16.0, *) {
            return Locale.current.region?.identifier
        }
        return Locale.current.regionCode
    }

    private static func duration(_ seconds: Int) -> String {
        let minutes = seconds / 60
        let hours = minutes / 60
        if hours > 0 { return String(hours) + " ч " + String(minutes % 60) + " мин" }
        if minutes > 0 { return String(minutes) + " мин" }
        return String(seconds) + " с"
    }

    private func addSubscription() {
        let input = addText.trimmingCharacters(in: .whitespacesAndNewlines)
        let typed = addTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        let target: UUID
        if createFolder {
            // Пустое имя — имя хоста панели; занятое имя не правим: одинаковые папки разрешены.
            let base = typed.isEmpty ? ProfileStore.folderName(for: input) : typed
            target = store.addFolder(name: base).id
        } else if let existing = targetFolderID ?? store.lastFolderID {
            target = existing
        } else {
            // Папок нет вовсе — первый импорт создаёт одну по имени подписки.
            target = store.addFolder(name: ProfileStore.folderName(for: input)).id
        }
        store.rememberFolder(target)
        sheet = nil
        folderID = target
        Task {
            if input.lowercased().hasPrefix("http") {
                await store.importFromURL(input, folderID: target)
            } else {
                store.importFromText(input, folderID: target)
            }
        }
    }

    /// Всё добавление идёт через лист с выбором папки: буфер и QR только заполняют его.

    /// Имя новой папки по умолчанию — из ссылки на подписку.
    private var defaultFolderTitle: String {
        let name = ProfileStore.folderName(for: addText)
        return name.isEmpty ? "Имя папки" : name
    }

    /// Поле имени нужно только для новой папки и только когда ссылка уже вставлена.

    private func refreshCurrent() async {
        if let folderID, let subscription = store.subscription(in: folderID) {
            await store.refresh(subscription)
        } else {
            await refreshAll()
        }
    }

    private func refreshAll() async {
        for subscription in store.subscriptions {
            await store.refresh(subscription)
        }
    }

    /// Системный туннель: поднимаем его или переключаем выход, если он уже работает.
    private func startTunnel(for profile: Profile) async -> Bool {
        #if CONTAINER
        // Сборка для LiveContainer: прав на туннель нет, всегда работаем ядром в приложении.
        return false
        #else
        // Недостающие наборы Throne просто пропускает — ведём себя так же: правило
        // без набора не попадает в конфиг, остальная маршрутизация работает.
        // Иначе один несуществующий набор блокировал весь VPN.
        var missing = rules.missingRuleSets(paths: rules.ruleSetPaths())
        if !missing.isEmpty {
            // Как в Throne: набор догружается сам по имени правила, пользователь
            // ничего не скачивает вручную.
            TunnelLog.write("маршрут: догружаю наборы — " + missing.joined(separator: ", "))
            for name in missing.prefix(12) { await rules.ensureSet(named: name) }
            missing = rules.missingRuleSets(paths: rules.ruleSetPaths())
        }
        if !missing.isEmpty {
            TunnelLog.write("маршрут: наборов нет — " + missing.joined(separator: ", ")
                + "; их правила пропущены")
        }
        tunnelProblem = nil
        // XHTTP-сервер больше не исключение: prepare включает его в пул как
        // socks-outbound на Xray-helper расширения (как в Throne), поэтому путь
        // тот же, что и для обычных серверов.
        // Turnable в живом туннеле — не селектором: его транспорт поднимается только при
        // выбранном Turnable, поэтому пересборка (ниже) поднимет его сама.
        if tunnel.isConnected, !DevEngine.needsTransport(profile),
           let tag = TunnelMeta.read()?.tags[profile.id.uuidString] {
            if await tunnel.switchServer(tag: tag) { return true }
        }
        guard let config = TunnelSetup.prepare(selected: profile, store: store, rules: rules,
                                               prefs: prefs) else {
            // Xray и Turnable-без-ключей живут только в ядре приложения: конфиг
            // системного туннеля из них не собирается. WireTurn и Turnable-с-ключами
            // теперь работают в системном туннеле — расширение поднимает транспорт.
            tunnelProblem = "\(profile.name): системный туннель для этого типа сервера не собирается. Выберите VLESS, Hysteria2, Mieru или WireGuard, либо запустите в локальном режиме."
            return false
        }
        await tunnel.toggle(config: config)
        // iOS поднимает расширение не мгновенно, а первый раз ещё спрашивает разрешение:
        // ждём до двадцати секунд и считаем «подключается» успехом — падать в dev-движок
        // посреди системного запроса нельзя.
        for _ in 0..<40 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if tunnel.isConnected { return true }
        }
        if tunnel.isConnected || tunnel.isConnecting { return true }
        // Расширение ответило ошибкой — показываем её текст, а не только «Отключено».
        tunnelProblem = tunnel.lastTunnelError() ?? "Туннель не поднялся. Подробности — в журнале."
        return false
        #endif
    }

    /// WARP в системном туннеле: эндпоинты «протухают», поэтому переписываем профиль
    /// на следующий и перезапускаем туннель, пока какой-нибудь не ответит.
    private func tunnelWARP(_ profile: Profile) async -> Profile? {
        var current = profile
        for _ in 0..<4 {
            await tunnelPing(current)
            if engine.bulk.first(where: { $0.id == current.id })?.result?.ok == true { return current }
            guard let account = WARPCreator.account(from: current.payload) else { return nil }
            let start = WARPCreator.endpointIndex(in: current.payload)
            let endpoint = WARPCreator.endpoints[(start + 1) % WARPCreator.endpoints.count]
            store.updateWARP(profile: current,
                             payload: WARPCreator.payload(account: account, endpoint: endpoint),
                             endpoint: endpoint)
            guard let updated = store.profiles.first(where: { $0.id == profile.id }) else { return nil }
            current = updated
            // Новый эндпоинт — это другой конфиг, значит туннель перезапускаем.
            await tunnel.toggle()
            // Старт поверх гаснущей сессии — гонка: ждём `.disconnected`.
            await tunnel.waitUntilDisconnected(timeout: 10)
            guard let config = TunnelSetup.prepare(selected: updated, store: store,
                                                   rules: rules, prefs: prefs) else { return nil }
            await tunnel.toggle(config: config)
            var up = false
            for _ in 0..<40 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if tunnel.isConnected { up = true; break }
            }
            if !up { return nil }
        }
        return nil
    }

    /// Пинг сервера — всегда своим ядром приложения, тем же путём, что и без VPN.
    /// При поднятом туннеле ядро встаёт рядом на сдвинутых портах и смотрит в
    /// физическую сеть, поэтому пул туннеля и «Приоритет» на замер не влияют:
    /// пробные входы расширения и Clash API для пинга больше не используются.
    private func tunnelPing(_ profile: Profile) async {
        // Пока идёт замер, строка держит прежнее место в сортировке по пингу.
        rememberPlace(profile)
        freezeOrderForSinglePing()
        await engine.checkOne(profile: profile)
    }

    /// Один пинг: одним и тем же путём — и с VPN, и без.
    private func ping(_ profile: Profile) {
        if tunnel.isConnecting {
            probeLine = "туннель поднимается — дождитесь «Подключено»"
            return
        }
        rememberPlace(profile)
        freezeOrderForSinglePing()
        engine.runCheck(profile: profile)
    }

    /// Одиночный пинг: пока результата нет, порядок списка (при сортировке по пингу)
    /// не пересобирается — строка, которую меряем, остаётся на своём месте.
    private func freezeOrderForSinglePing() {
        guard prefs.sortOrder == .ping, frozenOrder == nil else { return }
        frozenOrder = visible.map { $0.id }
    }

    /// Тап по серверу: выбираем его, а если VPN уже поднят — сразу переключаем выход.
    /// Раньше тап только менял галочку, и «нажал Германию, а остался в Финке» было нормой.
    private func tap(_ profile: Profile) {
        store.select(profile.id)
        guard tunnel.isConnected else { return }
        Task { await switchExit(to: profile) }
    }

    /// Переключение выхода в живом туннеле через селектор — без перезапуска VPN.
    private func switchExit(to profile: Profile) async {
        let meta = TunnelMeta.read()
        // Turnable тапнули — не селектором: транспорт поднимается только при выбранном
        // Turnable (ленивый, 9000 свободен при обычном сервере), поэтому идём путём
        // пересборки туннеля, где startService его поднимет.
        if !DevEngine.needsTransport(profile), let tag = meta?.tags[profile.id.uuidString],
           await tunnel.switchServer(tag: tag, selector: meta?.selector) {
            // Запоминаем выбор: сторож считает этот сервер «своим» и вернётся на него.
            if var updated = meta {
                updated.selectedID = profile.id.uuidString
                TunnelMeta.write(updated)
            }
            // Переключили выход — сразу меряем: страна и выходной IP в строке
            // и карточке иначе останутся от прежнего сервера.
            await probeAfterSwitch(profile)
            return
        }
        // Селектор не принял тег (профиля нет в пуле, это Xray или иной транспорт) —
        // пересобираем туннель на нужном сервере. Молча оставлять прежний выход нельзя:
        // человек нажал сервер и ждёт, что трафик пойдёт через него.
        guard let config = TunnelSetup.prepare(selected: profile, store: store,
                                               rules: rules, prefs: prefs) else {
            await connect(profile)
            return
        }
        probeLine = "переключаю туннель на " + profile.name
        TunnelLog.write("переключение: селектор не принял тег — пересобираю туннель на " + profile.name)
        await tunnel.restart(with: config)
        // iOS поднимает новую сессию не мгновенно: пинг в ту же секунду уходил
        // в ещё не поднятый туннель и падал с ошибкой (в логе — CFNetwork 310).
        // Ждём «Подключено», как это делает startTunnel, и только потом меряем.
        for _ in 0..<40 {
            if tunnel.isConnected { break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        // Туннель пересобран — сразу меряем выход, иначе карточка остаётся
        // со страной и IP прежнего сервера, а «переключаю туннель…» так и висит.
        await probeAfterSwitch(profile)
    }

    /// После переключения выхода (селектором или пересборкой): меряем выход и
    /// убираем строку статуса («переключаю туннель…» / «меряю выход…»), чтобы
    /// карточка показала «страна · IP · пинг». При провале — причина вместо IP.
    private func probeAfterSwitch(_ profile: Profile) async {
        probeLine = "меряю выход: " + profile.name
        await tunnelPing(profile)
        if let row = rowsByID[profile.id], let result = row.result, !result.ok,
           let error = result.error, !error.isEmpty {
            probeLine = "выход: " + profile.name + " — " + error
        } else {
            probeLine = ""
        }
    }

    private func connect(_ profile: Profile) async {
        store.select(profile.id)
        // Ядро в приложении держит 127.0.0.1:7891 и 19090 — туннель на них не встанет.
        if engine.running { engine.stop() }
        // Основной путь — системный туннель: только он живёт, когда приложение в фоне.
        if await startTunnel(for: profile) {
            probeLine = "определяю выход…"
            // WARP: эндпоинты Cloudflare «протухают» — в туннеле перебираем их перезапуском.
            if WARPCreator.isWARP(profile), prefs.autoEndpoint {
                if await tunnelWARP(profile) == nil {
                    probeLine = "ни один эндпоинт WARP не ответил"
                    return
                }
            } else {
                await tunnelPing(profile)
            }
            probeLine = ""
            return
        }
        // Туннель не поднялся (нет права на сетевой туннель — например, бесплатная подпись):
        // работаем ядром внутри приложения и говорим об этом прямо, чтобы не гадать.
        if !tunnel.statusText.isEmpty {
            LogStore.shared.append("туннель недоступен: " + tunnel.statusText)
        }
        engine.start(profile: profile, pool: store.profiles, plan: rules.plan,
                     quickPlan: rules.quickPlan,
                     ruleSetPaths: rules.ruleSetPaths(),
                     chainEntries: store.chainEntries())

        let isWARP = WARPCreator.isWARP(profile)
        var working: Profile? = profile
        if engine.running, !engine.transportOnly {
            probeLine = "определяю выход…"
            await engine.probeActive(profile: profile)
            let ok = engine.bulk.first(where: { $0.id == profile.id })?.result?.ok ?? false
            // WARP: эндпоинты у Cloudflare «протухают» — молча берём следующий рабочий.
            if !ok, isWARP, prefs.autoEndpoint {
                probeLine = "ищу рабочий эндпоинт WARP…"
                working = await WARPRotator.shared.findWorking(
                    profile: profile,
                    store: store,
                    engine: engine,
                    plan: rules.plan,
                    quickPlan: rules.quickPlan,
                    ruleSetPaths: rules.ruleSetPaths()
                )
                if working == nil { probeLine = "ни один эндпоинт WARP не ответил" }
            }
            if working != nil { probeLine = "" }
        } else {
            probeLine = engine.lastError ?? ""
        }

        // Соединение, которое не поднялось, не оставляем «висящим» в статусе.
        if working == nil, engine.running { engine.stop() }
        // Статус карточки не комментирует VPN: пользователю нужен результат
        // («немецкий сервер, 164 мс»), а не объяснение устройства туннеля.
    }

    /// Раз в 45 секунд смотрим, живёт ли WARP. Три неудачи подряд — переезжаем на другой эндпоинт.
    /// Завершает перенос или копирование и закрывает панель.
    private func finishMove(_ profile: Profile, to folderID: UUID, copy: Bool) {
        if copy {
            store.copy(profile, to: folderID)
        } else {
            store.move(profile, to: folderID)
        }
        withAnimation(.easeOut(duration: 0.15)) {
            movingProfile = nil
            copyingProfile = nil
        }
    }

    private func checkWARPHealth() async {
        guard prefs.autoEndpoint,
              engine.running, !engine.transportOnly,
              let selected = store.selected,
              WARPCreator.isWARP(selected)
        else { warpFailures = 0; return }

        await engine.probeActive(profile: selected)
        let ok = engine.bulk.first(where: { $0.id == selected.id })?.result?.ok ?? false
        if ok {
            warpFailures = 0
            return
        }
        warpFailures += 1
        guard warpFailures >= 3 else { return }
        warpFailures = 0
        probeLine = "WARP не отвечает — ищу другой эндпоинт…"
        _ = await WARPRotator.shared.findWorking(profile: selected, store: store, engine: engine,
                                                 plan: rules.plan, quickPlan: rules.quickPlan,
                                                 ruleSetPaths: rules.ruleSetPaths())
        probeLine = ""
    }

    /// Сторож: если активный сервер перестал отвечать, переключаемся на следующий
    /// из приоритета. Проверка идёт через сам сервер, без перезапуска ядра.
    private func checkFailover() async {
        guard prefs.autoFailover, engine.running, !engine.bulkRunning,
              engine.speedRunning == nil, let active = store.selected else {
            failStreak = 0
            return
        }
        let interval = TimeInterval(max(10, prefs.failoverInterval))
        guard Date().timeIntervalSince(failoverCheckedAt) >= interval else { return }
        failoverCheckedAt = Date()

        // Судим по реальному трафику: сколько ушло через сервер и сколько вернулось.
        let up = sampler.sessionUp
        let down = sampler.sessionDown
        let previous = failoverTraffic
        failoverTraffic = (up, down)
        guard let previous else { return }
        let sent = up - previous.up
        let received = down - previous.down
        // Ядро перезапускалось и счётчики обнулились — сравнивать нечего.
        if sent < 0 || received < 0 { return }
        // Тишина: ни запросов, ни ответов — это не обрыв, проверять нечего.
        if sent + received < 16_384 { return }
        // Трафик идёт в обе стороны — сервер работает.
        if sent > 0 && received > 0 {
            failStreak = 0
            failoverNoteLogged = false
            return
        }

        let seconds = Double(prefs.testTimeoutSec > 0 ? prefs.testTimeoutSec : 5)
        // Трафик идёт только в одну сторону: проверяем, работает ли сервер вообще.
        let ping = await Probe.timed(port: engine.proxyPort,
                                      timeout: max(3, seconds),
                                      addressOnly: ConfigBuilder.isEndpointProfile(active))
        if ping?.ok == true {
            // Сервер отвечает — переключаться не на что, но в журнал пишем один раз.
            if !failoverNoteLogged {
                LogStore.shared.append("отказоустойчивость: «" + active.name
                                       + "» трафик идёт в одну сторону, но сервер отвечает на пинг")
                failoverNoteLogged = true
            }
            failStreak = 0
            return
        }
        failStreak += 1
        guard failStreak >= max(1, prefs.failoverProbes) else { return }
        failStreak = 0
        failoverNoteLogged = false
        failoverTraffic = nil
        guard let nextID = PriorityStore.shared.next(after: active.id),
              let next = store.profiles.first(where: { $0.id == nextID }) else { return }
        LogStore.shared.append("отказоустойчивость: «" + active.name
                               + "» не отвечает — переключаюсь на «" + next.name + "»")
        await connect(next)
    }

    /// Показывать выходной IP целиком: по умолчанию он замазан, чтобы не светить
    /// адрес при показе экрана кому-то ещё. Нажатие на строку переключает.
    @State private var revealIP = false

    private func masked(_ ip: String) -> String {
        let parts = ip.split(separator: ".").map(String.init)
        guard parts.count == 4 else {
            // IPv6: оставляем первые две группы, остальное прячем.
            let groups = ip.split(separator: ":").map(String.init)
            guard groups.count >= 2 else { return "••••" }
            return groups.prefix(2).joined(separator: ":") + ":••••"
        }
        return parts[0] + "." + parts[1] + ".•••.•••"
    }

    private func toggle() async {
        // Идёт «Пинг всех» или тест скорости — кнопка питания останавливает замер,
        // а не переключает VPN (раньше на время серии она была заблокирована).
        if engine.bulkRunning || engine.speedRunning != nil {
            engine.cancelMeasurements()
            probeLine = ""
            return
        }
        // Ядро в приложении и туннель не живут вместе: гасим одно, поднимаем другое.
        if engine.running { engine.stop() }
        if tunnel.isConnected {
            await tunnel.toggle()
            probeLine = ""
            return
        }
        guard let profile = store.selected else {
            probeLine = "сначала выберите сервер"
            return
        }
        await connect(profile)
    }

    private func checkAll() {
        // VPN не трогаем: если он поднят, замеры делает расширение — каждому серверу
        // свой пробный вход, поэтому пинг идёт мимо активного выхода, а не через него.
        let targets = visible
        // Транспорты (WireTurn/Turnable-с-ключами) теперь входят в пул sing-box: у них
        // есть тег в конфиге туннеля, и «Пинг всех» меряет их через Clash API расширения
        // тем же путём, что и остальные серверы пула. Раньше они отбрасывались молча,
        // потому что замер требовал своего ядра рядом с туннелем.
        let transports = targets.filter { Self.isTransport($0) }
        guard !transports.isEmpty else {
            startSeries(targets)
            return
        }
        transportCount = transports.count
        switch prefs.transportProbe {
        case "yes":
            startSeries(targets)
        case "no":
            // Ответ уже запомнен: транспорт не проверяем, но папку предлагаем один раз за серию.
            startSeries(targets.filter { !Self.isTransport($0) })
            withAnimation(.easeOut(duration: 0.2)) { transportMoveShown = true }
        default:
            pendingSeries = targets
            transportRemember = false
            withAnimation(.easeOut(duration: 0.2)) { transportAskShown = true }
        }
    }

    private static func isTransport(_ profile: Profile) -> Bool {
        profile.kind == .wireturn || profile.kind == .turnable
    }

    /// Папка «Транспорт»: создаём, если её ещё нет, и переносим туда транспортные профили.
    private func moveTransportToFolder() {
        let existing = store.folders.first { $0.name == "Транспорт" }
        let folderID = existing?.id ?? store.addFolder(name: "Транспорт").id
        for profile in store.profiles where Self.isTransport(profile) {
            store.move(profile, to: folderID)
        }
    }

    private func startSeries(_ targets: [Profile]) {
        guard !targets.isEmpty else { return }
        // Прошлая серия ещё идёт (например, застряла) — гасим её как «стоп», чтобы
        // не оставить строки без результата, и только потом начинаем новую.
        if engine.bulkRunning { engine.cancelMeasurements() }
        // Сортировка по пингу автоматическая (результат пришёл — строка переехала),
        // но строки, которые ещё в тесте, держатся на прежних местах: запоминаем их
        // прежние пинги и показываем кружок вместо числа. Карту строк считаем один
        // раз, а не по разу на сервер.
        let placeMap = rowsByID
        var anchors = placeAnchor
        for profile in targets {
            anchors[profile.id] = placeMap[profile.id]?.result?.millis ?? Int.max
        }
        placeAnchor = anchors
        // Серия одна на все случаи: checkAll меряет своим ядром приложения, при
        // поднятом VPN — рядом с туннелем. Пул туннеля и «Приоритет» не при чём.
        engine.resetResults(for: targets)
        engine.runCheckAll(profiles: targets) { [engine, store, prefs] in
            guard prefs.autoFastest else { return }
            var best: (id: UUID, millis: Int)?
            for row in engine.bulk {
                guard row.result?.ok == true, let millis = row.result?.millis else { continue }
                if best == nil || millis < best!.millis { best = (row.id, millis) }
            }
            if let best { store.select(best.id) }
        }
    }

    /// Тест скорости по всем серверам папки — по очереди, своим ядром (при поднятом
    /// VPN — рядом с туннелем, привязка к физсети). Результат строки появляется
    /// сразу, как только сервер отработал, — не ждём конца серии.
    private func speedAll() {
        engine.runSpeedAll(profiles: visible)
    }

    private func shareLink(_ profile: Profile) -> String? {
        let text = profile.payload.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.contains("://") ? text : nil
    }

    private func deepLink(for profile: Profile) -> String {
        let link = shareLink(profile) ?? profile.payload
        let encoded = link.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? link
        return "throne://import?url=" + encoded
    }
}

/// Полоска выбранного сервера: прямой край слева, скругление справа.
struct SelectionBar: Shape {
    var cornerRadius: CGFloat = 2.5

    func path(in rect: CGRect) -> Path {
        let radius = min(cornerRadius, rect.width, rect.height / 2)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + radius),
                          control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - radius))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - radius, y: rect.maxY),
                          control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// Строка списка из трёх строк: название, бейдж протокола, флаг страны и выходной IP.
/// Справа — «Пинг»: после замера на его месте цифра (нажатие повторяет тест),
/// после теста скорости она поднимается, а под ней появляется скорость.
struct ServerRow: View {
    let profile: Profile
    let selected: Bool
    let bulk: DevEngine.BulkRow?
    let busy: Bool
    /// Размер шрифта названия — общий для всего списка (считается в ProfilesView).
    let nameSize: CGFloat
    let onPing: () -> Void
    /// Строка активного сервера: подпись выходного IP (замазана) рядом со страной,
    /// скорость — сверху от пинга, трафик за всё время этого сервера — снизу.
    let ipText: String?
    let speedText: String?
    let trafficText: String?
    /// Идёт тест скорости именно этого сервера — в строке крутится индикатор.
    let speedBusy: Bool
    /// Тап по выходному IP активного сервера — открыть/спрятать адрес.
    let onIP: () -> Void

    /// Плашка «Пинг» и результат замера — один и тот же размер: иначе строка «дёргается».
    static let pillWidth: CGFloat = 68
    static let pillHeight: CGFloat = 24
    /// Ширина колонки пинга: по образцу строки скорости, округлённой до десятых
    /// («↑ 99,9 МБ/с · ↓ 99,9 МБ/с»). Колонка одинаковая у всех строк, пинг/трафик
    /// в ней центрируются — даже когда теста скорости ещё не было.
    static let speedColumnWidth: CGFloat = {
        let font = UIFont.systemFont(ofSize: 10)
        let sample = "↑ 99,9 МБ/с · ↓ 99,9 МБ/с" as NSString
        return ceil(sample.size(withAttributes: [.font: font]).width) + 2
    }()

    private var result: ProbeResult? { bulk?.result }
    /// Идёт замер именно этого сервера: строка показывает кружок вместо «Пинг».
    private var checking: Bool { bulk != nil && bulk?.done == false }
    private var millis: Int? { result?.ok == true ? result?.millis : nil }

    /// Что показать в третьей строке по итогу последней попытки: страна при успехе,
    /// «Пинг не удался» при сорвавшейся/незавершённой пробе, иначе «Недоступен».
    /// Успех без страны (Clash API отдаёт только миллисекунды) строку не рисует.
    private var statusText: String? {
        guard let bulk, bulk.done else { return nil }
        if bulk.failed { return bulk.note == ProbeResult.cancelled ? ProbeResult.cancelled : ProbeResult.failed }
        guard let result = bulk.result else { return nil }
        if result.ok { return result.countryLine }
        return result.error == ProbeResult.failed ? ProbeResult.failed : ProbeResult.unavailable
    }

    private var statusOk: Bool { bulk?.failed != true && result?.ok == true }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    // Длинное название переносится на вторую строку, а не обрезается.
                    Text(profile.name)
                        .font(.system(size: nameSize, weight: .medium))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 6) {
                    ProtocolBadge(text: profile.badge ?? profile.kind.title)
                    if let note = profile.userNote {
                        Text(note).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                    }
                }

                // Третья строка — итог последней попытки: страна при успехе, «Пинг не удался»
                // при сорвавшемся замере (прежний пинг остаётся в плашке) или «Недоступен».
                if let line = statusText {
                    HStack(spacing: 4) {
                        Text(line)
                            .font(.caption2.weight(.medium))
                            .foregroundColor(statusOk ? .secondary : .red)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        // У активного сервера справа от страны — выходной IP (замазан);
                        // тап по нему открывает адрес целиком и прячет обратно.
                        if let ipText, statusOk {
                            Button(action: onIP) {
                                Text("· " + ipText)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }

            Spacer(minLength: 6)

            HStack(spacing: 6) {
                if profile.favorite {
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundColor(.yellow)
                }
            // Колонка пинга одинаковая у всех строк: скорость (если мерили) сверху,
            // пинг по центру, трафик за всё время активного сервера снизу.
            VStack(alignment: .center, spacing: 4) {
                if speedBusy {
                    ProgressView()
                        .scaleEffect(0.55)
                        .frame(height: 12)
                }
                if let speedText {
                    Text(speedText)
                        .font(.system(size: 10))
                        .foregroundColor(.green)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                pingControl
                if let trafficText {
                    Text(trafficText)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }
            // Колонка пинга — одинаковая у всех строк: пинг (и трафик активного)
            // центрируются в ней, «Пинг» во всех строках стоит на одной оси.
            .frame(width: Self.speedColumnWidth, alignment: .center)
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 16)
        // Полоска выбранного сервера: во всю высоту строки, слева прямой край,
        // справа скруглённый. Текст не сдвигается — полоска рисуется поверх.
        .overlay(alignment: .leading) {
            if selected {
                SelectionBar(cornerRadius: 2.5)
                    .fill(Theme.accent)
                    .frame(width: 3)
            }
        }
    }

    @ViewBuilder
    private var pingControl: some View {
        if checking {
            ProgressView()
                .scaleEffect(0.7)
                .frame(width: Self.pillWidth, height: Self.pillHeight)
        } else if let millis {
            Button(action: onPing) {
                Text("\(millis) мс")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.pingColor(millis))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    // Размер плашки один и тот же у «Пинг» и у результата.
                    .frame(width: Self.pillWidth, height: Self.pillHeight)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Theme.pingColor(millis).opacity(0.12))
                    )
            }
            .buttonStyle(.borderless)
            .disabled(busy)
        } else {
            Button(action: onPing) {
                Text("Пинг")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Theme.accent)
                    .lineLimit(1)
                    .frame(width: Self.pillWidth, height: Self.pillHeight)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Theme.accent.opacity(0.12))
                    )
            }
            .buttonStyle(.borderless)
            .disabled(busy)
        }
    }
}

/// Подпись пункта меню без системной перекраски: иконка слева фиксированной ширины,
/// текст всегда того же цвета, что и до открытия меню.
private struct StaticMenuLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 10) {
            configuration.icon
                .frame(width: 22, alignment: .center)
            configuration.title
        }
    }
}

/// Непрозрачная панель навигации (iOS 16+): при прокрутке списка под панель iOS
/// иначе накладывает материал-размытие и шапка выглядит полупрозрачной. Делаем
/// средствами SwiftUI, а не глобальным UINavigationBarAppearance — тот убирал
/// заголовок «Серверы».
private struct OpaqueNavigationBar: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content
                .toolbarBackground(Color(uiColor: .systemBackground), for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
        } else {
            content
        }
    }
}
