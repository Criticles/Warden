import Libbox
import SwiftUI

/// Настройки: шесть групп вместо десяти. Всё, что требует полей и списков
/// (прокси, DNS, User-Agent, ядра), живёт на своих экранах.
struct SettingsView: View {
    @EnvironmentObject private var store: ProfileStore
    @EnvironmentObject private var engine: DevEngine
    @EnvironmentObject private var tunnel: TunnelController
    @EnvironmentObject private var prefs: Prefs
    @Environment(\.openURL) private var openURL
    // Один чекер на всё приложение (бинжектится из RootView): баннер в настройках
    // и точка на вкладке — это один и тот же результат, а не два разных запроса.
    @EnvironmentObject private var updates: UpdateChecker
    /// Порядок переключения: показываем, сколько серверов в приоритете.
    @ObservedObject private var priority = PriorityStore.shared
    @State private var showProtocols = false
    /// Журнал, открытый из бокового меню: приходит уведомлением, а не переходом.
    @State private var showLog = false
    @EnvironmentObject private var router: AppRouter

    var body: some View {
        NavigationView {
            List {
                updateSection
                connectionSection
                serversSection
                checksSection
                subscriptionsSection
                appearanceSection
                coreDataSection
                // При нижней панели шторки нет — «О приложении» открывается отсюда.
                if prefs.menuStyle == .tabs {
                    Section {
                        NavigationLink {
                            AboutView()
                        } label: {
                            Label("О приложении", systemImage: "info.circle")
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Настройки")
            // Номер свежей сборки приходит из ветки meta: у TestFlight своего API нет.
            .task { await updates.checkBuild() }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    DrawerButton()
                }
            }
            .background(
                NavigationLink(destination: LogsView(), isActive: $showLog) {
                    EmptyView()
                }
                .hidden()
            )
            .onChange(of: showLog) { open in
                // Открылся журнал (из меню или из настроек) — подсветка меню на «Журнале».
                router.journalOpen = open
            }
            .onReceive(NotificationCenter.default.publisher(for: .throneOpenLog)) { _ in
                router.journalOpen = true
                showLog = true
            }
            .onChange(of: prefs.autoFailover) { _ in
                TunnelSetup.syncFailover(prefs: prefs)
            }
            .onChange(of: prefs.preferHigherPriority) { _ in
                TunnelSetup.syncFailover(prefs: prefs)
            }
        }
        .navigationViewStyle(.stack)
        // Ушли с экрана настроек — самое время применить накопленные правки.
        .onDisappear { NotificationCenter.default.post(name: .wardenApplyConfig, object: nil) }
        // Лист висит на корне: у `.sheet`, приклеенного к Section внутри List, первый показ
        // закрывается сам — Section пересоздаётся вместе с модификатором.
        .overlay(Group { if showProtocols { protocolsSheet } })
    }

    // MARK: - Обновление

    /// Кнопка сверху настроек: показывается только когда в TestFlight лежит сборка новее.
    @ViewBuilder
    private var updateSection: some View {
        if let build = updates.newBuild {
            Section {
                Button {
                    if let url = URL(string: "itms-beta://") { openURL(url) }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.title3)
                            .foregroundColor(Theme.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Доступно обновление · сборка \(build)")
                                .font(.subheadline.weight(.semibold))
                            Text("Открыть TestFlight и обновить")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer(minLength: 6)
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    // MARK: - Подключение

    private var connectionSection: some View {
        Section {
            Toggle("Подключаться при запуске", isOn: $prefs.autoConnect)
            Toggle("Всегда держать подключение", isOn: $prefs.keepConnected)
            Toggle("Сообщать о падении туннеля", isOn: $prefs.notifyTunnelDrop)
            NavigationLink {
                ProxySettingsView()
            } label: {
                SettingsValueRow(icon: "arrow.left.arrow.right",
                                 title: "Локальный прокси",
                                 value: proxySummary)
            }
            NavigationLink {
                NetworkSettingsView()
            } label: {
                SettingsValueRow(icon: "network", title: "DNS и туннель", value: networkSummary)
            }
        } header: {
            Text("Подключение")
        } footer: {
            Text("«Подключаться при запуске» поднимает VPN, когда открываешь приложение, если выбран сервер. «Всегда держать подключение» включает режим «по требованию»: iOS сама поднимает туннель при появлении сети и после падения. Выключить VPN можно только из приложения.")
        }
    }

    private var proxySummary: String {
        guard !prefs.proxyRandomPort else { return "случайный порт" }
        let port = prefs.proxyPort > 0 ? String(prefs.proxyPort) : "7891"
        return ":" + port + (prefs.proxyAuth ? " · по паролю" : "")
    }

    private var networkSummary: String {
        prefs.dnsMode.title + " · " + prefs.tunStack.title
    }

    // MARK: - Серверы

    private var serversSection: some View {
        Section {
            Toggle("Автовыбор быстрейшего", isOn: $prefs.autoFastest)
            Button {
                withAnimation(.easeOut(duration: 0.15)) { showProtocols = true }
            } label: {
                HStack(spacing: 10) {
                    Label("Протоколы при импорте", systemImage: "checkmark.circle")
                    Spacer(minLength: 8)
                    Text(protocolsSummary)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            NavigationLink {
                PriorityView()
            } label: {
                // Считаем только существующие серверы: после удаления подписки
                // в списке остаются «призраки», и счётчик врал («2 шт.» при пустом списке).
                let alive = priority.order.filter { id in
                    store.profiles.contains(where: { $0.id == id })
                }
                SettingsValueRow(icon: "list.number",
                                 title: "Приоритет серверов",
                                 value: "\(alive.count) шт.")
            }
        } header: {
            Text("Серверы")
        } footer: {
            Text("«Автовыбор» подключает сервер с лучшим пингом после серии проверок. В «Протоколах» отмечается, что принимать из подписки: выключенное не импортируется. «Приоритет серверов» — порядок, по которому сторож переключается при обрыве.")
        }
    }

    private var pingSummary: String {
        let seconds = prefs.testTimeoutSec > 0 ? prefs.testTimeoutSec : 5
        let parallel = prefs.pingConcurrency > 0 ? String(prefs.pingConcurrency) : "все"
        return String(seconds) + " с · " + parallel
    }

    private var channelSummary: String {
        let stored = DevEngine.parseChannelPlan(prefs.channelPlan)
        let rungs = stored.isEmpty ? DevEngine.parseChannelPlan(DevEngine.defaultChannelPlan) : stored
        guard let first = rungs.first?.kib, let last = rungs.last?.kib else { return "—" }
        return rungs.count == 1 ? String(first) + " КиБ" : String(first) + "–" + String(last) + " КиБ"
    }

    /// Считаем только протоколы из списка: `custom` — внутренняя обёртка, а цепочки
    /// и Turnable из подписки не приходят. Из-за них счётчик раньше читался как «15 из 12».
    private var protocolsSummary: String {
        let total = ProfileKind.filterable.count
        let allowed = store.allowedKinds.filter { ProfileKind.filterable.contains($0) }.count
        return allowed >= total ? "все " + String(total) : String(allowed) + " из " + String(total)
    }

    // MARK: - Проверки и сторож

    private var checksSection: some View {
        Section {
            NavigationLink {
                PingSettingsView()
            } label: {
                SettingsValueRow(icon: "waveform.path.ecg",
                                 title: "Пинг и скорость",
                                 value: pingSummary)
            }
            NavigationLink {
                ChannelTestView()
            } label: {
                SettingsValueRow(icon: "chart.xyaxis.line",
                                 title: "Замер канала",
                                 value: channelSummary)
            }
            Toggle("Переключаться при обрыве", isOn: $prefs.autoFailover)
            Toggle("Возвращаться на сервер выше по приоритету", isOn: $prefs.preferHigherPriority)
        } header: {
            Text("Проверки и сторож")
        } footer: {
            Text("«Пинг и скорость» — таймаут, объём и время пробы, проверка передачей, ожидание Turnable и адреса замеров. «Переключаться при обрыве»: если данные уходят через сервер, а обратно не возвращаются, сторож проверяет сервер и уходит на следующий из «Приоритета серверов» — только из него, остальные серверы подписки не трогает; пустой приоритет — переключения не будет. Выключено — сторож не проверяет и не переключает. «Возвращаться на сервер выше по приоритету»: если работаешь на сервере из 2-го, 3-го и т.д., сторож раз в ~10 минут смотрит серверы выше — начиная с первого — и переезжает на первый, который реально передаёт данные; выключи, если хочешь остаться на выбранном вручную.")
        }
    }

    // MARK: - Подписки

    private var subscriptionsSection: some View {
        Section {
            NavigationLink {
                UASettingsView()
            } label: {
                SettingsValueRow(icon: "person.crop.circle", title: "User-Agent", value: uaSummary)
            }
            NavigationLink {
                SubscriptionsListView()
            } label: {
                SettingsValueRow(icon: "square.stack.3d.up",
                                 title: "Список подписок",
                                 value: String(store.subscriptions.count))
            }
        } header: {
            Text("Подписки")
        } footer: {
            Text("«User-Agent» подставляется в запросы подписки: от него зависит, какие серверы пришлёт панель. «Список подписок» — обновление, срок и удаление.")
        }
    }

    private var uaSummary: String {
        let base = prefs.subscriptionUA.isEmpty ? "Throne/1.3.2" : prefs.subscriptionUA
        guard !prefs.extraUAs.isEmpty else { return base }
        return base + " +" + String(prefs.extraUAs.count)
    }

    // MARK: - Оформление

    private var appearanceSection: some View {
        Section {
            Picker("Меню", selection: $prefs.menuStyle) {
                ForEach(Prefs.MenuStyle.allCases) { style in
                    Text(style.title).tag(style)
                }
            }
            .pickerStyle(.segmented)
            Picker("Тема", selection: $prefs.appearance) {
                ForEach(Prefs.Appearance.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            VStack(alignment: .leading, spacing: 10) {
                Text("Акцент").font(.caption).foregroundColor(.secondary)
                // Шесть готовых цветов и свой — одной сеткой: в строку семь кружков
                // уже не помещаются на узких экранах, а переносить их по одному некрасиво.
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 7),
                          spacing: 10) {
                    ForEach(Theme.accents) { item in
                        Button {
                            prefs.accentID = item.id
                        } label: {
                            ZStack {
                                Circle().fill(item.color).frame(width: 28, height: 28)
                                if prefs.accentID == item.id {
                                    Circle()
                                        .stroke(Color.primary.opacity(0.55), lineWidth: 2)
                                        .frame(width: 34, height: 34)
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundColor(.white)
                                }
                            }
                            .frame(width: 36, height: 36)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(item.title)
                    }
                    // Свой цвет: тот же кружок, но с «+», пока цвет не выбран вручную.
                    ColorPicker("", selection: Binding(
                        get: { Theme.color(hex: prefs.customAccentHex) },
                        set: { prefs.customAccentHex = Theme.hex(from: $0); prefs.accentID = "custom" }
                    ), supportsOpacity: false)
                    .labelsHidden()
                    .frame(width: 36, height: 36)
                    .overlay(
                        ZStack {
                            Circle()
                                .stroke(Color.primary.opacity(prefs.accentID == "custom" ? 0.55 : 0.2),
                                        lineWidth: prefs.accentID == "custom" ? 2 : 1)
                                .frame(width: 34, height: 34)
                            if prefs.accentID != "custom" {
                                Image(systemName: "plus")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundColor(.primary.opacity(0.55))
                            }
                        }
                        .allowsHitTesting(false)
                    )
                    .accessibilityLabel("Свой цвет")
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("Значок").font(.caption).foregroundColor(.secondary)
                HStack(spacing: 18) {
                    iconChoice(AppIconSwitcher.primary, image: "IconPreviewWhite", title: "Светлый")
                    iconChoice(AppIconSwitcher.white, image: "IconPreviewBlack", title: "Тёмный")
                }
            }
        } header: {
            Text("Оформление")
        } footer: {
            Text("Тема и акцент применяются сразу, значок — без перезапуска (iOS покажет своё подтверждение).")
        }
    }

    /// Один вариант значка: картинка, подпись и акцентная рамка у выбранного.
    private func iconChoice(_ id: String, image: String, title: String) -> some View {
        Button {
            prefs.appIcon = id
            AppIconSwitcher.apply(id)
        } label: {
            VStack(spacing: 6) {
                Image(image)
                    .resizable()
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                Text(title)
                    .font(.caption2)
                    .foregroundColor(prefs.appIcon == id ? Theme.accent : .secondary)
            }
            .padding(5)
            .overlay(
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .stroke(prefs.appIcon == id ? Theme.accent : Color.clear, lineWidth: 2)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Ядро и данные

    private var coreDataSection: some View {
        Section {
            NavigationLink {
                CoreSettingsView()
            } label: {
                SettingsValueRow(icon: "cpu",
                                 title: "Ядра",
                                 value: tunnel.isActive ? "туннель активен"
                                        : (engine.running ? "подключено" : "выключено"))
            }
            NavigationLink {
                LogsView()
            } label: {
                Label("Журнал", systemImage: "text.alignleft")
            }
            NavigationLink {
                BackupView()
            } label: {
                Label("Резервная копия", systemImage: "externaldrive")
            }
            NavigationLink {
                LicensesView()
            } label: {
                Label("Лицензии и исходники", systemImage: "doc.text")
            }
            Toggle(isOn: $prefs.coreDebug) {
                Label("Подробные логи", systemImage: "ladybug")
            }
        } header: {
            Text("Ядро и данные")
        } footer: {
            Text("Выключено — журнал показывает только полезное: работу сторожа, переключения, пинги с результатом и ошибкой, подъём Turnable. Включено — «Подробные логи»: всё, включая info/debug ядра (нужен для разбора проблем; строк много, они вытесняют полезные). Резервная копия содержит серверы, папки, подписки, маршруты и настройки.")
        }
    }

    // MARK: - Протоколы при импорте

    /// Протоколы: панель снизу со списком и галочками. Ничего не закрывается по тапу —
    /// можно отметить несколько, внизу «Готово».
    private var protocolsSheet: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.22)
                .ignoresSafeArea()
                .onTapGesture { closeProtocols() }

            VStack(spacing: 0) {
                Text("Протоколы при импорте")
                    .font(.headline)
                    .padding(.top, 14)
                    .padding(.bottom, 10)

                ScrollView {
                    VStack(spacing: 7) {
                        ForEach(ProfileKind.filterable, id: \.self) { kind in
                            Button {
                                toggle(kind)
                            } label: {
                                HStack(spacing: 10) {
                                    Text(kind.title)
                                        .font(.subheadline)
                                        .foregroundColor(store.allowedKinds.contains(kind) ? .primary : .secondary)
                                    Spacer(minLength: 6)
                                    if store.allowedKinds.contains(kind) {
                                        Text("✓")
                                            .font(.subheadline.weight(.bold))
                                            .foregroundColor(Theme.accent)
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 13)
                                .frame(maxWidth: .infinity)
                                .background(store.allowedKinds.contains(kind)
                                            ? Theme.accent.opacity(0.14)
                                            : Color(uiColor: .tertiarySystemFill))
                                .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 6)
                }
                .frame(maxHeight: 320)

                Button("Готово") { closeProtocols() }
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.secondary)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
            }
            .background(
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            )
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
        .transition(.opacity)
    }

    private func toggle(_ kind: ProfileKind) {
        if store.allowedKinds.contains(kind) {
            store.allowedKinds.remove(kind)
        } else {
            store.allowedKinds.insert(kind)
        }
    }

    private func closeProtocols() {
        withAnimation(.easeOut(duration: 0.15)) { showProtocols = false }
    }
}
