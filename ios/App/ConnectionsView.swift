import SwiftUI

/// Одна строка списка соединений = один адрес, а не один сокет.
///
/// Ядро отдаёт каждый TCP/UDP-сокет отдельно, поэтому браузер с несколькими
/// запросами к одному CDN выглядел одинаковыми строками. Тип объявлен на уровне
/// файла: его используют и список, и лист подробностей.
struct ConnectionGroup: Identifiable {
    let items: [ClashApi.Connection]
    var id: String { items[0].id }
    var head: ClashApi.Connection { items[0] }

    var key: String {
        let item = head
        return [item.host, item.ip, String(item.port), item.network,
                item.chain.joined(separator: ">"), item.process].joined(separator: "|")
    }
}

/// Соединения как в настольном клиенте: адрес и порт, откуда, протокол, объём,
/// сработавшее правило и через какой сервер. Фильтры — правило, сеть и поиск;
/// нажатие открывает адрес, а из него можно сразу добавить правило в профиль маршрутизации.
struct ConnectionsView: View {
    @EnvironmentObject private var engine: DevEngine
    @EnvironmentObject private var tunnel: TunnelController
    @EnvironmentObject private var rules: RuleStore
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var store: ProfileStore

    @State private var connections: [ClashApi.Connection] = []
    /// Когда трафик идёт через системный туннель, теги и выбранный сервер приходят
    /// из его снимка: Clash API расширения приложению недоступен.
    @State private var tunnelSelectedTag = ""
    @State private var tunnelTagNames: [String: String] = [:]
    @State private var query = ""
    @State private var networkFilter = 0        // 0 — все, 1 — tcp, 2 — udp
    @State private var ruleFilter = ""          // "" — все
    @State private var outboundFilter = ""      // "" — все
    @State private var refreshed = Date()
    /// Один активный лист на весь экран: несколько `.sheet` на одном виде в iOS 15 конфликтуют.
    @State private var activeSheet: ConnectionsSheet?
    /// Развернутые папки-сервисы: по умолчанию все свёрнуты.
    @State private var expandedServices: Set<String> = []

    /// Пауза: сбор соединений останавливается, список замирает на моменте нажатия —
    /// вместе с теми соединениями, что закрылись в последние пять секунд.
    /// Окно графика: 1/2/5/10 минут. Пауза — справа от кнопок окна.
    @State private var window: TrafficWindow = .two
    /// Статистику ведёт общий сборщик: он тикает всегда, а не только при открытой
    /// вкладке, и отдаёт одинаковые цифры и «Серверам», и «Соединениям».
    @ObservedObject private var sampler = TrafficSampler.shared
    @State private var paused = false
    @State private var recentlyClosed: [ClashApi.Connection] = []
    /// Обратные имена для адресов, у которых ядро не знает домена.
    @State private var reverseNames: [String: String] = [:]
    @State private var closedAt: [String: Date] = [:]
    @State private var notice = ""
    /// Порядок списка. Выбор запоминается: обычно человек один раз решает,
    /// что ему важнее — объём, свежесть или адрес.
    @AppStorage("connections.sort") private var sort: ConnectionsSort = .traffic

    /// Опрос Clash API — только пока экран на виду. Раньше это был Timer.publish: он
    /// продолжал стучаться в 19090 и после ухода с вкладки, в том числе во время серии
    /// проверок, когда ядро перезапускается десятки раз.
    @State private var polling: Task<Void, Never>?

    private var ruleNames: [String] {
        var names: [String] = []
        for item in connections where !names.contains(item.rule) { names.append(item.rule) }
        return names.sorted()
    }

    private var outboundNames: [String] {
        var names: [String] = []
        for item in connections where !names.contains(item.outbound) { names.append(item.outbound) }
        return names.sorted()
    }

    private var filterActive: Bool {
        !query.isEmpty || networkFilter != 0 || !ruleFilter.isEmpty || !outboundFilter.isEmpty
    }

    private var activeIDs: Set<String> { Set(connections.map { $0.id }) }

    /// Что показываем: активные сверху (по объёму), остановленные — снизу,
    /// в порядке «чем позже остановилось, тем выше».
    private var shown: [ClashApi.Connection] {
        var merged = connections
        for item in recentlyClosed where !merged.contains(where: { $0.id == item.id }) {
            merged.append(item)
        }
        return merged.sorted { left, right in
            // Активные всегда сверху: по ним и смотрят в первую очередь.
            let leftActive = activeIDs.contains(left.id)
            let rightActive = activeIDs.contains(right.id)
            if leftActive != rightActive { return leftActive }
            return ordered(left, right)
        }
    }

    /// Сравнение внутри группы по выбранному порядку.
    private func ordered(_ left: ClashApi.Connection, _ right: ClashApi.Connection) -> Bool {
        switch sort {
        case .traffic:
            return left.download + left.upload > right.download + right.upload
        case .newest:
            return (left.start ?? .distantPast) > (right.start ?? .distantPast)
        case .oldest:
            return (left.start ?? .distantFuture) < (right.start ?? .distantFuture)
        case .host:
            return left.destination.localizedCaseInsensitiveCompare(right.destination) == .orderedAscending
        case .exit:
            let leftExit = exitName(left)
            let rightExit = exitName(right)
            if leftExit != rightExit {
                return leftExit.localizedCaseInsensitiveCompare(rightExit) == .orderedAscending
            }
            return left.destination.localizedCaseInsensitiveCompare(right.destination) == .orderedAscending
        }
    }

    private var visible: [ClashApi.Connection] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return shown.filter { item in
            if !ruleFilter.isEmpty, item.rule != ruleFilter { return false }
            if !outboundFilter.isEmpty, item.outbound != outboundFilter { return false }
            switch networkFilter {
            case 1: if item.network.lowercased() != "tcp" { return false }
            case 2: if item.network.lowercased() != "udp" { return false }
            default: break
            }
            guard !text.isEmpty else { return true }
            return item.host.lowercased().contains(text)
                || item.ip.lowercased().contains(text)
                || String(item.port).contains(text)
                || item.outbound.lowercased().contains(text)
        }
    }

    /// Одна строка списка = один адрес, а не один сокет.
    ///
    /// Ядро отдаёт каждое TCP/UDP-соединение отдельно, поэтому браузер с пятью
    /// параллельными запросами к одному CDN выглядел пятью одинаковыми строками.
    /// Группируем по адресу, сети, выходу и процессу, а количество показываем значком.
    private var grouped: [ConnectionGroup] {
        var order: [String] = []
        var buckets: [String: [ClashApi.Connection]] = [:]
        for item in visible {
            let key = [item.host, item.ip, String(item.port), item.network,
                       item.chain.joined(separator: ">"), item.process].joined(separator: "|")
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(item)
        }
        return order.compactMap { key in
            guard let items = buckets[key] else { return nil }
            return ConnectionGroup(items: items)
        }
    }

    private var totalUp: Int64 {
        var total: Int64 = 0
        for item in shown { total += Int64(item.upload) }
        return total
    }

    private var totalDown: Int64 {
        var total: Int64 = 0
        for item in shown { total += Int64(item.download) }
        return total
    }

    var body: some View {
        NavigationView {
            List {
                // Нагрузка переехала из «Настроек»: это статистика, ей место рядом с трафиком.
                Section {
                    NavigationLink {
                        LoadView()
                    } label: {
                        Label("Нагрузка", systemImage: "gauge.with.dots.needle.67percent")
                    }
                }
                if paused || !notice.isEmpty { statusSection }
                trafficSection
                if filterActive { activeFilterSection }
                listSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Статистика")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            .onAppear {
                refresh()
                startPolling()
            }
            .onDisappear {
                polling?.cancel()
                polling = nil
            }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .detail(let item):
                    ConnectionDetailView(connection: item,
                                         folderName: folderName(item),
                                         exitName: exitName(item)) { attr, value, title in
                        activeSheet = nil
                        LogStore.shared.append("соединения: переносим «" + value + "» в правило")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            activeSheet = .insert(RouteInsertPrefill(title: title, attr: attr,
                                                                     value: value))
                        }
                    }
                case .detailGroup(let group):
                    ConnectionDetailView(connection: group.head,
                                         count: group.items.count,
                                         folderName: folderName(group.head),
                                         exitName: exitName(group.head)) { attr, value, title in
                        activeSheet = nil
                        LogStore.shared.append("соединения: переносим «" + value + "» в правило")
                        // Один и тот же лист на одном уровне: закрылись подробности —
                        // открылся выбор профиля и папки.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            activeSheet = .insert(RouteInsertPrefill(title: title, attr: attr,
                                                                     value: value))
                        }
                    }
                case .insert(let prefill):
                    RouteInsertSheet(prefill: prefill)
                case .filter:
                    ConnectionsFilterSheet(query: $query,
                                           network: $networkFilter,
                                           rule: $ruleFilter,
                                           outbound: $outboundFilter,
                                           rules: ruleNames,
                                           outbounds: outboundNames)
                case .export(let url):
                    ShareSheet(items: [url])
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            DrawerButton()
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            Menu {
                Button {
                    paused.toggle()
                    notice = paused ? "пауза: список не обновляется" : ""
                } label: {
                    Label(paused ? "Продолжить" : "Пауза",
                          systemImage: paused ? "play.fill" : "pause.fill")
                }
                Button {
                    activeSheet = .filter
                } label: {
                    Label(filterActive ? "Фильтр (включён)" : "Фильтр",
                          systemImage: "line.3.horizontal.decrease.circle")
                }
                Menu {
                    ForEach(ConnectionsSort.allCases) { item in
                        Button {
                            sort = item
                        } label: {
                            Label(item.title, systemImage: sort == item ? "checkmark" : item.icon)
                        }
                    }
                } label: {
                    Label("Сортировка: " + sort.title, systemImage: "arrow.up.arrow.down")
                }
                Divider()
                Button {
                    copySummary()
                } label: {
                    Label("Скопировать", systemImage: "doc.on.doc")
                }
                Button {
                    export()
                } label: {
                    Label("Экспорт в txt", systemImage: "square.and.arrow.up")
                }
                Divider()
                Button {
                    sampler.clearHistory()
                    notice = "история графика очищена"
                } label: {
                    Label("Очистить график", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
    }

    private var statusSection: some View {
        Section {
            if paused {
                Label("Пауза — список замер на \(Self.time.string(from: refreshed))", systemImage: "pause.circle")
                    .font(.footnote)
                    .foregroundColor(.orange)
            }
            if !notice.isEmpty {
                Text(notice).font(.caption2).foregroundColor(.secondary)
            }
        }
    }

    private var activeFilterSection: some View {
        Section {
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease.circle.fill")
                    .foregroundColor(Theme.accent)
                Text(filterSummary).font(.caption2)
                Spacer()
                Button("Сбросить") {
                    query = ""
                    networkFilter = 0
                    ruleFilter = ""
                    outboundFilter = ""
                }
                .font(.caption2.weight(.medium))
                .buttonStyle(.borderless)
            }
        } footer: {
            Text("Показано \(visible.count) из \(shown.count)")
        }
    }

    private var filterSummary: String {
        var parts: [String] = []
        if !query.isEmpty { parts.append("«\(query)»") }
        if networkFilter == 1 { parts.append("tcp") }
        if networkFilter == 2 { parts.append("udp") }
        if !ruleFilter.isEmpty { parts.append("правило: \(ruleFilter)") }
        if !outboundFilter.isEmpty { parts.append("сервер: \(outboundFilter)") }
        return parts.joined(separator: " · ")
    }

    // MARK: - Трафик

    /// Карточка как «Live graphs»: окно 1/2/5/10 минут, пауза справа от него,
    /// текущие скорости по выходам и график за выбранное окно.
    private var trafficSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text("Трафик").font(.headline)
                    Spacer()
                    ForEach(TrafficWindow.allCases) { item in
                        Button(item.rawValue) { window = item }
                            .font(.caption2.weight(.semibold))
                            .buttonStyle(.borderless)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(window == item ? Theme.accent.opacity(0.18) : Color.clear)
                            .foregroundColor(window == item ? Theme.accent : .primary)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    Button {
                        paused.toggle()
                        notice = paused ? "пауза: список и график замерли" : ""
                    } label: {
                        Image(systemName: paused ? "play.fill" : "pause.fill")
                            .font(.caption.weight(.semibold))
                            .frame(width: 26, height: 22)
                    }
                    .buttonStyle(.borderless)
                }

                // Крупно — сколько прошло за выбранный промежуток: окно графика
                // и это значение относятся к одному и тому же времени.
                Text("За " + window.rawValue)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                HStack(spacing: 16) {
                    Label(Self.size(windowBytes.down), systemImage: "arrow.down")
                        .font(.title3.weight(.semibold))
                        .foregroundColor(Theme.accent)
                    Label(Self.size(windowBytes.up), systemImage: "arrow.up")
                        .font(.title3.weight(.semibold))
                        .foregroundColor(.secondary)
                    Spacer(minLength: 4)
                }

                TrafficGraph(points: windowSamples.map { ($0.at, $0.down, $0.up) },
                             start: windowStart, end: windowEnd)

            }
            .padding(.vertical, 2)
        }
    }

    /// Почему список пуст. Раньше здесь стояло «ядро выключено» даже при поднятом
    /// туннеле: ядро живёт в расширении, а приложение его не видит.
    /// Туннель на ядре Xray: у него нет Clash API, поэтому списка соединений не будет
    /// никогда — об этом честнее сказать сразу, чем показывать пустоту.
    private var xrayTunnel: Bool {
        tunnel.isConnected && store.selected?.kind == .xray
    }

    private var emptyReason: String {
        if xrayTunnel {
            return "ядро Xray не ведёт список соединений: в этом режиме доступны журнал и общий трафик. Список появится на профилях sing-box"
        }
        if tunnel.isConnected {
            return "здесь только живые соединения: откройте сайт — они появятся"
        }
        if engine.running {
            return "живых соединений нет"
        }
        return "ничего не запущено — подключитесь на вкладке «Серверы»"
    }

    /// Папки-сервисы: домен соединения → известный сервис. Сопоставление по суффиксу
    /// домена из метаданных ядра (сниффер или DNS-память). Неизвестное — «Без папки».
    private static let serviceMap: [(suffix: String, name: String)] = [
        ("clashroyaleapp.com", "🎮 Clash Royale"),
        ("supercell.com", "🎮 Clash Royale"),
        ("supercellid.com", "🎮 Clash Royale"),
        ("googlevideo.com", "▶️ YouTube"),
        ("youtube.com", "▶️ YouTube"),
        ("ytimg.com", "▶️ YouTube"),
        ("instagram.com", "📸 Instagram"),
        ("cdninstagram.com", "📸 Instagram"),
        ("fbcdn.net", "📸 Instagram"),
        ("whatsapp.net", "💬 WhatsApp"),
        ("whatsapp.com", "💬 WhatsApp"),
        ("telegram.org", "📱 Telegram"),
        ("t.me", "📱 Telegram"),
        ("apple.com", "🍎 Apple"),
        ("icloud.com", "🍎 Apple"),
        ("aaplimg.com", "🍎 Apple"),
        ("mzstatic.com", "🍎 Apple"),
        ("github.com", "🐱 GitHub"),
        ("githubusercontent.com", "🐱 GitHub"),
        ("openai.com", "💬 OpenAI"),
        ("netflix.com", "🎥 Netflix"),
        ("nflxvideo.net", "🎥 Netflix"),
        ("spotify.com", "🎧 Spotify"),
        ("scdn.co", "🎧 Spotify"),
        ("tiktok.com", "🎵 TikTok"),
        ("tiktokcdn.com", "🎵 TikTok"),
        ("google.com", "🔎 Google"),
        ("gstatic.com", "🔎 Google"),
        ("googleapis.com", "🔎 Google"),
        ("vk.com", "Ⓜ️ VK"),
        ("userapi.com", "Ⓜ️ VK"),
        ("ya.ru", "🔍 Яндекс"),
        ("yandex.", "🔍 Яндекс"),
    ]

    /// Сервис соединения по домену; nil — неизвестно, летит в «Без папки».
    private func serviceName(_ item: ClashApi.Connection) -> String? {
        var domains: [String] = []
        let host = item.host.lowercased()
        if !host.isEmpty { domains.append(host) }
        if let parsed = parsedRule(item), parsed.attr.contains("domain") {
            domains.append(parsed.value.lowercased())
        }
        for domain in domains {
            for (suffix, name) in Self.serviceMap where domain.hasSuffix(suffix) {
                return name
            }
        }
        return nil
    }

    private struct ServiceBucket: Identifiable {
        let id: String
        let name: String
        /// Есть соединения, ушедшие мимо VPN: папка помечается «direct!».
        let leaks: Bool
        let groups: [ConnectionGroup]
    }

    /// Соединения, разложенные по сервисам. Сервисы — по алфавиту.
    /// Непонятые сервисом соединения в папки не попадают: висят в общем
    /// списке без заголовка (см. `unfoldered`), как до папок.
    private var serviceBuckets: [ServiceBucket] {
        var order: [String] = []
        var buckets: [String: (leaks: Bool, groups: [ConnectionGroup])] = [:]
        for group in grouped {
            guard let key = serviceName(group.head) else { continue }
            if buckets[key] == nil { order.append(key) }
            var entry = buckets[key] ?? (false, [])
            let leaked = group.head.outbound == "direct"
                || group.head.chain.last?.lowercased() == "direct"
            entry.leaks = entry.leaks || leaked
            entry.groups.append(group)
            buckets[key] = entry
        }
        return order.sorted().compactMap { key in
            guard let entry = buckets[key] else { return nil }
            return ServiceBucket(id: key, name: key, leaks: entry.leaks, groups: entry.groups)
        }
    }

    /// Соединения, чей сервис не опознали: в общем списке, без папки.
    private var unfoldered: [ConnectionGroup] {
        grouped.filter { serviceName($0.head) == nil }
    }

    /// Заголовок папки: тап — развернуть/свернуть соединения сервиса;
    /// иконка папки — создать правило со всеми доменами сервиса.
    private func serviceHeader(_ bucket: ServiceBucket) -> some View {
        HStack(spacing: 8) {
            Button {
                if expandedServices.contains(bucket.id) {
                    expandedServices.remove(bucket.id)
                } else {
                    expandedServices.insert(bucket.id)
                }
            } label: {
                HStack(spacing: 8) {
                    Text(bucket.name)
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(String(bucket.groups.count))
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.secondary)
                    Image(systemName: expandedServices.contains(bucket.id)
                          ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                activeSheet = .insert(servicePrefill(bucket))
            } label: {
                Image(systemName: "folder.badge.plus")
                    .font(.caption2)
                    .foregroundColor(Theme.accent)
                    .padding(4)
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 5)
    }

    /// Предзаполнение правила из папки-сервиса: вшитые домены сервиса плюс
    /// базовые домены живых соединений, которых в карте нет.
    private func servicePrefill(_ bucket: ServiceBucket) -> RouteInsertPrefill {
        let suffixes = Set(Self.serviceMap.filter { $0.name == bucket.name }.map(\.suffix))
        var values = Array(suffixes).sorted()
        for group in bucket.groups {
            let host = group.head.host.lowercased()
            guard !host.isEmpty,
                  !suffixes.contains(where: { host.hasSuffix($0) }) else { continue }
            let parts = host.split(separator: ".")
            guard parts.count >= 2 else { continue }
            let base = parts.suffix(2).joined(separator: ".")
            if !values.contains(base) { values.append(base) }
        }
        let clean = String(bucket.name.drop(while: { !$0.isLetter }))
        return RouteInsertPrefill(title: "Папка «\(clean)»", attr: "domain",
                                  value: values.first ?? "",
                                  values: values,
                                  folderName: clean)
    }

    private var listSection: some View {
        Section {
            if shown.isEmpty {
                // Пустой список — это не «сломалось»: в туннеле соединения живут,
                // пока открыт сайт, а снимок приходит раз в две секунды. Текст должен
                // объяснять, что происходит, а не отправлять искать выключенное ядро.
                VStack(alignment: .leading, spacing: 4) {
                    Text(emptyReason)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    if tunnel.isConnected, !xrayTunnel, let at = TunnelStats.read()?.at {
                        let age = Int(Date().timeIntervalSince(at))
                        Text(age > 10
                             ? "снимок из туннеля не обновлялся \(age) с — расширение не пишет статистику"
                             : "снимок из туннеля обновлён \(max(0, age)) с назад")
                            .font(.caption2)
                            .foregroundColor(age > 10 ? .red : .secondary)
                    }
                }
            }
            ForEach(unfoldered) { group in
                Button {
                    activeSheet = .detailGroup(group)
                } label: {
                    connectionRow(group: group)
                }
                .buttonStyle(.plain)
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button {
                        insertFromRow(group.head)
                    } label: {
                        Label("В правило", systemImage: "arrow.triangle.branch")
                    }
                    .tint(Theme.accent)
                }
            }
            ForEach(serviceBuckets) { bucket in
                serviceHeader(bucket)
                if expandedServices.contains(bucket.id) {
                ForEach(bucket.groups) { group in
                Button {
                    activeSheet = .detailGroup(group)
                } label: {
                    connectionRow(group: group)
                }
                .buttonStyle(.plain)
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button {
                        insertFromRow(group.head)
                    } label: {
                        Label("В правило", systemImage: "arrow.triangle.branch")
                    }
                    .tint(Theme.accent)
                }
                }
                }
            }
        } header: {
            VStack(alignment: .leading, spacing: 5) {
                // Итог с запуска ядра — отдельной строкой в том же стиле, что и «Соединения».
                HStack(spacing: 6) {
                    Text("С включения ядра")
                    Spacer(minLength: 6)
                    Text("↓ " + Self.size(sampler.sessionDown))
                        .foregroundColor(Theme.accent)
                    Text("↑ " + Self.size(sampler.sessionUp))
                        .foregroundColor(.secondary)
                }
                HStack(spacing: 6) {
                    Text("Соединения · " + String(activeIDs.count) + " активных")
                    Spacer(minLength: 6)
                    Text("↓ " + Self.rate(lastDown))
                        .foregroundColor(Theme.accent)
                    Text("↑ " + Self.rate(lastUp))
                        .foregroundColor(.secondary)
                }
            }
        } footer: {
            Text("Остановленные висят десять секунд и гаснут, если трафик не возобновился; возобновился — снова активны.")
        }
    }

    /// Свайп по строке: сразу в «добавить правило», без открытия подробностей.
    private func insertFromRow(_ item: ClashApi.Connection) {
        let host = item.host.trimmingCharacters(in: .whitespacesAndNewlines)
        activeSheet = .insert(RouteInsertPrefill(
            title: host.isEmpty ? "IP → правило" : "домен → правило",
            attr: host.isEmpty ? "ip_cidr" : "domain",
            value: host.isEmpty ? item.ip : host))
    }

    /// Строка: точка активности, адрес с портом, сколько живёт, правило и выход.
    private func connectionRow(group: ConnectionGroup) -> some View {
        let item = group.head
        let count = group.items.count
        let active = group.items.contains { activeIDs.contains($0.id) }
        // Живёт столько же, сколько самое старое соединение группы.
        let oldest = group.items.compactMap(\.start).min()
        return HStack(alignment: .center, spacing: 8) {
            Circle()
                .fill(active ? Color.green : Color(uiColor: .tertiaryLabel))
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(displayName(item))
                        .font(.footnote.weight(.medium))
                        .lineLimit(1)
                    if count > 1 {
                        // Несколько сокетов к одному адресу — одна строка и счётчик.
                        Text("×" + String(count))
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color(uiColor: .tertiarySystemFill))
                            .clipShape(Capsule())
                    }
                }
                HStack(spacing: 4) {
                    Text(ruleLine(item))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    if !item.isService {
                        Text(exitName(item))
                            .font(.caption2)
                            .foregroundColor(active ? Theme.accent : Color(uiColor: .tertiaryLabel))
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 8)

            Text(durationText(item, start: oldest))
                .font(.caption2)
                .monospacedDigit()
                .foregroundColor(active ? .secondary : Color(uiColor: .tertiaryLabel))
                .frame(minWidth: 52, alignment: .trailing)

            Image(systemName: "chevron.right")
                .font(.caption2)
                .foregroundColor(Color(uiColor: .tertiaryLabel))
        }
        .padding(.vertical, 4)
    }

    /// Активное — до сейчас, остановленное — до момента, когда пропало из опроса.
    private func durationText(_ item: ClashApi.Connection, start: Date? = nil) -> String {
        Self.duration(start ?? item.start, to: closedAt[item.id] ?? Date())
    }

    private func networkText(_ item: ClashApi.Connection) -> String {
        var text = item.network.isEmpty ? "—" : item.network
        if !item.process.isEmpty { text += "(\(item.process))" }
        return text
    }


    /// Сработавшее правило словами: «профиль маршрутизации (папка: атрибуты)».
    ///
    /// Ядро отдаёт сухую строку вида `rule_set [geoip-ru] => route(direct)`, по ней
    /// не понять, какая это папка в профиле. Ищем папку по имени набора.
    private func ruleLine(_ item: ClashApi.Connection) -> String {
        if item.isService { return "Служебное подключение" }
        let plan = rules.plan.name.isEmpty ? "Маршрут" : rules.plan.name
        if let (folder, _) = matchedFolder(item) {
            // Только профиль и папка: значения атрибутов в строке не нужны,
            // они занимают место и мешают главному — куда ушло соединение.
            return plan + " (" + folder.name + ")"
        }
        if item.rule.isEmpty || item.rule.lowercased() == "final"
            || item.rule.lowercased() == "match" {
            return plan + " (по умолчанию)"
        }
        return plan + " (" + item.rule + ")"
    }

    /// Папка профиля, в чьём правиле сработал этот набор/значение.
    private func matchedFolder(_ item: ClashApi.Connection) -> (RoutePlanRule, [String])? {
        var names: [String] = []
        if let parsed = parsedRule(item), parsed.attr == "rule_set" {
            names += parsed.value
                .replacingOccurrences(of: "[", with: "")
                .replacingOccurrences(of: "]", with: "")
                .split(whereSeparator: { $0 == " " || $0 == "," })
                .map(String.init)
        }
        if !item.rulePayload.isEmpty {
            names += item.rulePayload.split(separator: " ").map(String.init)
        }
        if !names.isEmpty {
            for folder in rules.plan.rules {
                for attribute in folder.attrs where attribute.attr == "rule_set" {
                    if attribute.values.contains(where: { names.contains($0) }) {
                        return (folder, names)
                    }
                }
            }
        }
        if let parsed = parsedRule(item) {
            for folder in rules.plan.rules {
                for attribute in folder.attrs
                where attribute.attr == parsed.attr && attribute.values.contains(parsed.value) {
                    return (folder, [])
                }
            }
        }
        return nil
    }

    /// Имя папки из профиля маршрутизации, чьё значение сработало:
    /// в конфиг ядра имя папки не попадает, ищем по значению правила.
    private func folderName(_ item: ClashApi.Connection) -> String {
        if item.isService { return "Служебное подключение" }
        // Ядро отдаёт правило строкой вида «domain_suffix=cloudflare.com => route(s0)»,
        // а rulePayload всегда пустой — поэтому папку ищем по разобранному правилу.
        if let parsed = parsedRule(item) {
            for folder in rules.plan.rules {
                for attribute in folder.attrs
                where attribute.attr == parsed.attr && attribute.values.contains(parsed.value) {
                    return folder.name
                }
            }
        }
        if !item.rulePayload.isEmpty {
            for folder in rules.plan.rules {
                for attribute in folder.attrs where attribute.values.contains(item.rulePayload) {
                    return folder.name
                }
            }
        }
        // Ни одна папка не совпала: сработал outbound по умолчанию.
        if item.rule.isEmpty || item.rule.lowercased() == "final"
            || item.rule.lowercased() == "match" {
            return "по умолчанию"
        }
        if let parsed = parsedRule(item) {
            return parsed.attr + " " + parsed.value
        }
        return item.rule
    }

    /// Разбор правила ядра: «domain_suffix=cloudflare.com => route(s0)» → («domain_suffix», «cloudflare.com»).
    private func parsedRule(_ item: ClashApi.Connection) -> (attr: String, value: String)? {
        let text = item.rule
        guard let arrow = text.range(of: " => ") else { return nil }
        let condition = String(text[text.startIndex..<arrow.lowerBound])
        guard let equals = condition.firstIndex(of: "=") else { return nil }
        let attr = String(condition[condition.startIndex..<equals]).trimmingCharacters(in: .whitespaces)
        let value = String(condition[condition.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
        guard !attr.isEmpty, !value.isEmpty else { return nil }
        return (attr, value)
    }

    /// Соединение из снимка расширения — тот же тип, что приходит из Clash API.
    private static func clashConnection(_ item: TunnelStats.Conn) -> ClashApi.Connection {
        ClashApi.Connection(id: item.id, host: item.host, ip: item.ip, port: item.port,
                            source: item.source, network: item.network, proto: item.proto,
                            process: item.process, rule: item.rule, rulePayload: item.rulePayload,
                            chain: item.chain, upload: item.upload, download: item.download,
                            start: item.start)
    }

    /// Выход: активный сервер — proxy, напрямую — direct, конкретный сервер — его имя.
    private func exitName(_ item: ClashApi.Connection) -> String {
        // Для замера пинга выход не показываем: строка целиком про служебное соединение.
        if item.isService { return "" }
        let tag = item.outbound
        if tag.isEmpty { return "—" }
        if tag == "direct" || tag == "reject" { return tag }
        if tag == engine.selectedTag || tag == tunnelSelectedTag { return "proxy" }
        return tunnelTagNames[tag] ?? engine.tagNames[tag] ?? tag
    }

    private func ruleText(_ item: ClashApi.Connection) -> String {
        guard !item.rulePayload.isEmpty else { return item.rule }
        return item.rule + "[" + item.rulePayload + "]"
    }

    // MARK: - Сбор статистики

    /// Правый край окна — «сейчас»; на паузе замирает на последней точке.
    private var windowEnd: Date { paused ? (sampler.samples.last?.at ?? Date()) : Date() }

    private var windowStart: Date { windowEnd.addingTimeInterval(-window.seconds) }

    private var windowSamples: [TrafficSample] {
        sampler.samples(in: window.seconds, until: windowEnd)
    }

    private var lastDown: Double { sampler.currentDown }
    private var lastUp: Double { sampler.currentUp }

    /// Весь трафик за выбранный промежуток — разница итогов ядра на его границах.
    private var windowBytes: (down: Int64, up: Int64) {
        sampler.bytes(in: window.seconds, until: windowEnd)
    }

    /// Сводка по правилам: сколько соединений и сколько байт прошло через каждое.
    private func ruleTotals(_ list: [ClashApi.Connection])
        -> [(name: String, count: Int, down: Int64, up: Int64)] {
        var totals: [String: (count: Int, down: Int64, up: Int64)] = [:]
        for item in list {
            let key = ruleText(item)
            var row = totals[key] ?? (0, 0, 0)
            row.count += 1
            row.down += Int64(item.download)
            row.up += Int64(item.upload)
            totals[key] = row
        }
        return totals.map { (name: $0.key, count: $0.value.count, down: $0.value.down, up: $0.value.up) }
            .sorted { $0.count > $1.count }
    }

    private func startPolling() {
        polling?.cancel()
        polling = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { return }
                refresh()
            }
        }
    }

    private func refresh() {
        // На паузе список не трогаем: он показывает соединения на момент нажатия.
        guard !paused else { return }
        Task {
            // Ядро выключено — опроса нет, но сэмплы продолжаем писать: график
            // должен идти по времени, а не замирать на последней точке.
            // Источник — туннель (его снимок из App Group), иначе ядро в приложении.
            let tunnelStats = tunnel.isConnected ? TunnelStats.read() : nil
            let snapshot: (list: [ClashApi.Connection], totals: ClashApi.Totals)
            if let tunnelStats {
                snapshot = (tunnelStats.connections.map(Self.clashConnection),
                            ClashApi.Totals(download: tunnelStats.downTotal, upload: tunnelStats.upTotal))
            } else if engine.running {
                snapshot = await ClashApi.snapshot()
            } else {
                snapshot = ([ClashApi.Connection](), ClashApi.Totals())
            }
            let list = snapshot.list
            await MainActor.run {
                guard !paused else { return }
                tunnelSelectedTag = tunnelStats?.selectedTag ?? ""
                tunnelTagNames = tunnelStats?.tagNames ?? [:]
                // Соединения, закрывшиеся с прошлого опроса, держим ещё пять секунд: на паузе
                // видно и то, что только что оборвалось, — иначе строка исчезает до нажатия.
                let now = Date()
                let currentIDs = Set(list.map { $0.id })
                // Соединение из списка закрытых снова в опросе — трафик возобновился.
                recentlyClosed.removeAll { currentIDs.contains($0.id) }
                for item in connections where !currentIDs.contains(item.id) {
                    if !recentlyClosed.contains(where: { $0.id == item.id }) {
                        recentlyClosed.append(item)
                        closedAt[item.id] = now
                    }
                }
                recentlyClosed.removeAll { item in
                    guard let closed = closedAt[item.id] else { return true }
                    return now.timeIntervalSince(closed) > 10
                }
                if recentlyClosed.count > 80 {
                    recentlyClosed = Array(recentlyClosed.suffix(80))
                }

                connections = list.count > 400 ? Array(list.prefix(400)) : list
                refreshed = Date()
                resolveNames(list)
                if !ruleFilter.isEmpty, !list.contains(where: { $0.rule == ruleFilter }) {
                    ruleFilter = ""
                }
                if !outboundFilter.isEmpty, !list.contains(where: { $0.outbound == outboundFilter }) {
                    outboundFilter = ""
                }
            }
        }
    }

    /// Подписать адреса без домена: спрашиваем PTR только у новых IP.
    ///
    /// Резолвер медленный и иногда молчит, поэтому имена приходят по мере
    /// готовности и просто дописываются в строки.
    private func resolveNames(_ list: [ClashApi.Connection]) {
        let ips = Set(list.filter { $0.host.isEmpty }.map(\.ip))
            .filter { !$0.isEmpty && !HostNames.shared.known($0) }
            .prefix(40)
        guard !ips.isEmpty else { return }
        Task {
            for ip in ips {
                if let name = await HostNames.shared.resolve(ip) {
                    await MainActor.run { reverseNames[ip] = name }
                }
            }
        }
    }

    /// Что показать вместо адреса: домен из ядра, иначе PTR-имя, иначе сам адрес.
    private func displayName(_ item: ClashApi.Connection) -> String {
        if !item.host.isEmpty {
            return item.port > 0 ? item.host + ":" + String(item.port) : item.host
        }
        // Самый надёжный источник — соседняя строка с тем же IP, где домен известен:
        // ядро присылает host не для всех соединений, а адрес у CDN общий.
        let sibling = connections.first { $0.ip == item.ip && !$0.host.isEmpty }?.host
        let name = sibling ?? reverseNames[item.ip] ?? HostNames.shared.cached(item.ip)
        let base = (name?.isEmpty == false ? name! : item.ip)
        guard !base.isEmpty else { return "—" }
        return item.port > 0 ? base + ":" + String(item.port) : base
    }

    /// Таблица в текст: одна строка на соединение, читается и в чате, и в файле.
    private func plainText(_ list: [ClashApi.Connection]) -> String {
        var lines: [String] = []
        lines.append("Соединения · \(Self.fileStamp.string(from: Date())) · окно \(window.rawValue) · всего \(list.count)")
        let bytes = windowBytes
        lines.append("Трафик за \(window.rawValue): ↓ \(Self.size(bytes.down)) ↑ \(Self.size(bytes.up))")
        let rulesSummary = ruleTotals(list)
        if !rulesSummary.isEmpty {
            lines.append("Правила:")
            for row in rulesSummary {
                lines.append("  " + row.name + " → " + String(row.count) + " соединений, ↓ "
                             + Self.size(row.down) + " ↑ " + Self.size(row.up))
            }
        }
        lines.append("Соединения:")
        for (index, item) in list.enumerated() {
            var parts: [String] = []
            parts.append(item.destination)
            if !item.source.isEmpty { parts.append("из " + item.source) }
            if !item.proto.isEmpty { parts.append(item.proto) }
            parts.append(networkText(item))
            parts.append("↑ " + Self.size(Int64(item.upload)) + " ↓ " + Self.size(Int64(item.download)))
            parts.append(folderName(item))
            parts.append(exitName(item))
            lines.append(String(index + 1) + ". " + parts.joined(separator: " · "))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Сводка в буфер: трафик за окно, выходы, правила и все соединения.
    private func copySummary() {
        UIPasteboard.general.string = plainText(visible)
        notice = "скопировано: " + String(visible.count) + " соединений"
    }

    private func export() {
        let text = plainText(visible)
        let name = "warden-connections-" + Self.fileStamp.string(from: Date()) + ".txt"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            activeSheet = .export(url)
        } catch {
            notice = "экспорт не удался: " + error.localizedDescription
        }
    }

    /// Размер строкой: единицу подбирает общий формат приложения.
    static func size(_ bytes: Int64) -> String {
        Format.size(bytes)
    }

    static func rate(_ value: Double) -> String {
        Format.rate(value)
    }

    static func duration(_ start: Date?) -> String {
        duration(start, to: Date())
    }

    /// Длительность до конкретного момента — для остановленных соединений это время закрытия.
    static func duration(_ start: Date?, to end: Date) -> String {
        guard let start else { return "—" }
        let seconds = max(Int(end.timeIntervalSince(start)), 0)
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let rest = seconds % 60
        if hours > 0 {
            return String(hours) + ":" + String(format: "%02d:%02d", minutes, rest)
        }
        return String(minutes) + ":" + String(format: "%02d", rest)
    }

    private static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    /// Для имени файла экспорта: дата и минута.
    private static let fileStamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return formatter
    }()
}

/// Листы экрана «Соединения»: подробности, фильтр и файл экспорта.
enum ConnectionsSheet: Identifiable {
    case detail(ClashApi.Connection)
    /// Подробности адреса, к которому открыто несколько соединений.
    case detailGroup(ConnectionGroup)
    case filter
    case insert(RouteInsertPrefill)
    case export(URL)

    var id: String {
        switch self {
        case .detail(let item): return "detail-" + item.id
        case .detailGroup(let group): return "detailGroup-" + group.id
        case .filter: return "filter"
        case .insert(let prefill): return "insert-" + prefill.id.uuidString
        case .export(let url): return "export-" + url.lastPathComponent
        }
    }
}

/// Окно фильтра соединений: адрес, сеть, правило и выходной сервер.
struct ConnectionsFilterSheet: View {
    @Environment(\.presentationMode) private var presentation

    @Binding var query: String
    @Binding var network: Int
    @Binding var rule: String
    @Binding var outbound: String

    let rules: [String]
    let outbounds: [String]

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("домен, IP или порт", text: $query)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                } header: {
                    Text("Адрес")
                }

                Section {
                    Picker("Сеть", selection: $network) {
                        Text("Все").tag(0)
                        Text("tcp").tag(1)
                        Text("udp").tag(2)
                    }
                    .pickerStyle(.segmented)
                    Picker("Правило", selection: $rule) {
                        Text("все").tag("")
                        ForEach(rules, id: \.self) { name in
                            // В списке фильтров тоже по-человечески: final → «Outbounds по умолчанию».
                            Text(RuleText.pretty(name, names: [:])).tag(name)
                        }
                    }
                    Picker("Выходной сервер", selection: $outbound) {
                        Text("все").tag("")
                        ForEach(outbounds, id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                } header: {
                    Text("Условия")
                } footer: {
                    Text("Значения берутся из живых соединений: правила и сервера, которых сейчас нет в списке, сюда не попадают.")
                }

                Section {
                    Button("Сбросить фильтр") {
                        query = ""
                        network = 0
                        rule = ""
                        outbound = ""
                    }
                }
            }
            .navigationTitle("Фильтр")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { presentation.wrappedValue.dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}

/// Подробности соединения: адрес, порт и кнопки «добавить в правило».
struct ConnectionDetailView: View {
    @Environment(\.presentationMode) private var presentation

    let connection: ClashApi.Connection
    /// Сколько соединений сведено в одну строку списка (обычно 1).
    var count: Int = 1
    /// Имя папки маршрута и человеческое имя выхода — считает список.
    let folderName: String
    let exitName: String
    let onInsert: (_ attr: String, _ value: String, _ title: String) -> Void

    /// Домен, найденный по адресу, если ядро домена не знает.
    @State private var resolved: String?

    /// Что считать доменом: значение из ядра, иначе найденное по адресу.
    private var domain: String {
        connection.host.isEmpty ? (resolved ?? "") : connection.host
    }

    var body: some View {
        NavigationView {
            List {
                Section {
                    Button {
                        insert(attr: "domain", value: domain, title: "домен → правило")
                    } label: {
                        row(title: domain.isEmpty ? "—" : domain,
                            subtitle: connection.host.isEmpty ? "домен (найден по адресу) → правило" : "домен → правило")
                    }
                    .disabled(domain.isEmpty)

                    Button {
                        insert(attr: "ip_cidr", value: connection.ip, title: "IP → правило")
                    } label: {
                        row(title: connection.ip.isEmpty ? "—" : connection.ip,
                            subtitle: "IP → правило")
                    }
                    .disabled(connection.ip.isEmpty)

                    Button {
                        insert(attr: "port", value: String(connection.port), title: "порт → правило")
                    } label: {
                        row(title: connection.port > 0 ? String(connection.port) : "—",
                            subtitle: "порт → правило")
                    }
                    .disabled(connection.port <= 0)

                    Button {
                        let proto = connection.proto.split(separator: "/").first.map(String.init) ?? ""
                        insert(attr: "protocol", value: proto, title: "протокол → правило")
                    } label: {
                        row(title: connection.proto.isEmpty ? "—" : connection.proto,
                            subtitle: "протокол → правило")
                    }
                    .disabled(connection.proto.isEmpty)
                    if count > 1 {
                        // Одна строка списка — несколько сокетов к этому адресу.
                        HStack {
                            Text("Соединений с этим адресом")
                            Spacer()
                            Text(String(count))
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                } header: {
                    Text("Перенести в правило")
                } footer: {
                    Text("Нажмите на домен — откроется выбор профиля и папки: значение ляжет в выбранную папку своим атрибутом.")
                }

                Section {
                    HStack {
                        Text("Адрес")
                        Spacer()
                        Text(connection.ip.isEmpty ? "—" : connection.ip)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    if !connection.host.isEmpty {
                        HStack {
                            Text("Домен из ядра")
                            Spacer()
                            Text(connection.host)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    } else if let resolved {
                        HStack {
                            Text("Домен по адресу")
                            Spacer()
                            Text(resolved)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                } footer: {
                    Text(connection.host.isEmpty && resolved == nil
                         ? "Домен не найден: у адреса нет обратной записи, остаётся IP."
                         : "")
                }

                Section {
                    HStack {
                        Text("Источник")
                        Spacer()
                        Text(connection.source.isEmpty ? "—" : connection.source)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("Сеть")
                        Spacer()
                        Text(connection.network.isEmpty ? "—" : connection.network)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("Протокол")
                        Spacer()
                        Text(connection.proto.isEmpty ? "—" : connection.proto)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    if !connection.process.isEmpty {
                        HStack {
                            Text("Процесс")
                            Spacer()
                            Text(connection.process)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                    HStack {
                        Text("Папка")
                        Spacer()
                        Text(folderName)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    HStack {
                        Text("Условие")
                        Spacer()
                        Text(connection.isService ? "замер пинга"
                             : RuleText.pretty(connection.rule,
                                               names: TunnelMeta.read()?.names ?? [:]))
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    if !connection.rulePayload.isEmpty {
                        HStack {
                            Text("Значение правила")
                            Spacer()
                            Text(connection.rulePayload)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                    if !connection.isService {
                        HStack {
                            Text("Выход")
                            Spacer()
                            Text(exitName)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                    HStack {
                        Text("Трафик")
                        Spacer()
                        Text("↑ " + ConnectionsView.size(Int64(connection.upload))
                             + " · ↓ " + ConnectionsView.size(Int64(connection.download)))
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("Длительность")
                        Spacer()
                        Text(ConnectionsView.duration(connection.start))
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("Соединение")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Соединение")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                // Домен ищем при открытии: в списке он уже есть, но сюда можно
                // попасть и по старой строке, где ядро домена не знало.
                guard connection.host.isEmpty else { return }
                let found = await HostNames.shared.resolve(connection.ip)
                await MainActor.run { resolved = found }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { presentation.wrappedValue.dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func row(title: String, subtitle: String) -> some View {
        HStack {
            Text(title)
                .font(.system(.footnote, design: .monospaced))
                .foregroundColor(.primary)
                .lineLimit(1)
            Spacer()
            Text(subtitle)
                .font(.caption2)
                .foregroundColor(Theme.accent)
        }
    }

    private func insert(attr: String, value: String, title: String) {
        onInsert(attr, value, title)
        presentation.wrappedValue.dismiss()
    }
}

// MARK: - Статистика трафика

/// Окно графика: кнопки «1м 2м 5м 10м» в карточке трафика.
enum TrafficWindow: String, CaseIterable, Identifiable {
    case one = "1м", two = "2м", five = "5м", ten = "10м"

    var id: String { rawValue }

    var seconds: TimeInterval {
        switch self {
        case .one: return 60
        case .two: return 120
        case .five: return 300
        case .ten: return 600
        }
    }
}

struct TrafficCounters {
    var up: Int64
    var down: Int64
}

struct TrafficRates {
    var down: Double
    var up: Double
}

/// Сэмпл трафика: скорости для графика и байты за интервал для сводки.
struct TrafficSample: Identifiable {
    let id = UUID()
    let at: Date
    let down: Double
    let up: Double
    let bytesDown: Int64
    let bytesUp: Int64
    /// Накопленный итог ядра на момент сэмпла — по нему считается окно.
    let totalDown: Int64
    let totalUp: Int64
    let byOutbound: [String: TrafficRates]
    let bytesByOutbound: [String: TrafficCounters]
}

/// График за выбранное окно: X — реальное время (четыре деления),
/// Y — максимум, середина и ноль. Входящий — акцентом, исходящий — серым.
struct TrafficGraph: View {
    let points: [(at: Date, down: Double, up: Double)]
    let start: Date
    let end: Date

    var body: some View {
        VStack(spacing: 3) {
            GeometryReader { geometry in
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(uiColor: .tertiarySystemFill))
                    grid(size: geometry.size)
                    line(incoming: true, peak: peak, size: geometry.size, color: Theme.accent)
                    line(incoming: false, peak: peak, size: geometry.size, color: .gray)
                    axisLabels(size: geometry.size)
                    if display.count < 2 {
                        Text("нет данных за это окно")
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .frame(height: 96)
            HStack(spacing: 0) {
                ForEach(0..<4, id: \.self) { index in
                    Text(tickLabel(index))
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity,
                               alignment: index == 0 ? .leading
                                   : (index == 3 ? .trailing : .center))
                }
            }
        }
    }

    /// Точки для отрисовки. Последнюю точку до «сейчас» не дотягиваем:
    /// из-за этого на правом краю появлялась ровная «полка», а сглаживание
    /// загибало кривую вверх — график и коверкался на конце.
    /// Точки позже правой границы отбрасываем, иначе они схлопываются в один x.
    private var display: [(at: Date, down: Double, up: Double)] {
        let limit = end.addingTimeInterval(0.5)
        return points.filter { $0.at <= limit }
    }

    private var peak: Double {
        let maximum = display.map { max($0.down, $0.up) }.max() ?? 0
        return maximum > 0 ? maximum : 1
    }

    /// Подпись деления по X: слева — всё окно назад, справа — «сейчас».
    private func tickLabel(_ index: Int) -> String {
        if index == 3 { return "сейчас" }
        let span = end.timeIntervalSince(start)
        return agoLabel(end.addingTimeInterval(-span * Double(3 - index) / 3))
    }

    /// Максимум, середина и ноль — по левому краю графика.
    private func axisLabels(size: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            // Верх шкалы — максимум за окно, середина — его половина.
            Text(Format.rate(peak))
                .offset(x: 4, y: 2)
            Text(Format.rate(peak / 2))
                .offset(x: 4, y: size.height / 2 - 6)
            Text("0")
                .offset(x: 4, y: size.height - 14)
        }
        .font(.system(size: 9))
        .foregroundColor(.secondary)
    }

    /// Три горизонтальные линии — четверть, половина и три четверти.
    private func grid(size: CGSize) -> some View {
        Path { path in
            for step in 1...3 {
                let y = size.height * CGFloat(step) / 4
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
            }
        }
        .stroke(Color.secondary.opacity(0.15), lineWidth: 0.5)
    }

    /// X считается по времени, а линия сглаживается квадратичными кривыми
    /// через середины отрезков — так график не выглядит «пилой».
    private func line(incoming: Bool, peak: Double, size: CGSize, color: Color) -> some View {
        let span = max(end.timeIntervalSince(start), 1)
        // Полотно чуть уже карточки: линии не упираются в скруглённую рамку.
        let inset: CGFloat = 3
        let width = max(size.width - inset * 2, 1)
        let points: [CGPoint] = display.map { point in
            let ratioX = point.at.timeIntervalSince(start) / span
            let x = inset + CGFloat(max(min(ratioX, 1), 0)) * width
            let value = incoming ? point.down : point.up
            let ratio = CGFloat(max(min(value / peak, 1), 0))
            let y = size.height - ratio * (size.height - 8) - 4
            return CGPoint(x: x, y: y)
        }
        return Path { path in
            guard let first = points.first, points.count > 1 else { return }
            path.move(to: first)
            for index in 1..<points.count {
                let current = points[index]
                if index == points.count - 1 {
                    path.addLine(to: current)
                } else {
                    let next = points[index + 1]
                    let middle = CGPoint(x: (current.x + next.x) / 2,
                                         y: (current.y + next.y) / 2)
                    path.addQuadCurve(to: middle, control: current)
                }
            }
        }
        .stroke(color, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
    }

    /// Не абсолютное время, а «сколько назад»: −2 мин, −30 с.
    private func agoLabel(_ date: Date) -> String {
        let seconds = Int(end.timeIntervalSince(date).rounded())
        if seconds <= 5 { return "сейчас" }
        if seconds < 60 { return "−" + String(seconds) + " с" }
        let minutes = seconds / 60
        if minutes < 60 { return "−" + String(minutes) + " мин" }
        return "−" + String(minutes / 60) + " ч"
    }
}



