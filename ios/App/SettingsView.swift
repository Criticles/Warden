import Libbox
import SwiftUI

/// Настройки: что крутит приложение, что импортировать, подписки, журнал и статистика.
struct SettingsView: View {
    @EnvironmentObject private var store: ProfileStore
    @EnvironmentObject private var engine: DevEngine
    @EnvironmentObject private var prefs: Prefs
    @EnvironmentObject private var updater: UpdateChecker
    /// Порядок переключения: показываем, сколько серверов в приоритете.
    @ObservedObject private var priority = PriorityStore.shared
    @State private var showProtocols = false
    /// Журнал, открытый из бокового меню: приходит уведомлением, а не переходом.
    @State private var showLog = false
    /// Тест живёт вне экрана: показываем его ход в строке «Диагностики».

    var body: some View {
        NavigationView {
            List {
                appearanceSection
                vpnSection
                serversSection
                failoverSection
                dataSection
                protocolsSection
                subscriptionsSection
                networkSection
                coreSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Настройки")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    DrawerButton()
                }
            }
            .background(
                NavigationLink(destination: LogsView(channel: .core), isActive: $showLog) {
                    EmptyView()
                }
                .hidden()
            )
            .onReceive(NotificationCenter.default.publisher(for: .throneOpenLog)) { _ in
                showLog = true
            }
        }
        .navigationViewStyle(.stack)
        .lockedIfNeeded()
        // Лист висит на корне: у `.sheet`, приклеенного к Section внутри List, первый показ
        // закрывается сам — Section пересоздаётся вместе с модификатором.
        .overlay(Group { if showProtocols { protocolsSheet } })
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
                HStack(spacing: 14) {
                    ForEach(Theme.accents) { item in
                        Button {
                            prefs.accentID = item.id
                        } label: {
                            ZStack {
                                Circle().fill(item.color).frame(width: 30, height: 30)
                                if prefs.accentID == item.id {
                                    Circle()
                                        .stroke(Color.primary.opacity(0.55), lineWidth: 2)
                                        .frame(width: 38, height: 38)
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundColor(.white)
                                }
                            }
                            .frame(width: 40, height: 40)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(item.title)
                    }
                    // Свой цвет: любой, не только из палитры.
                    ColorPicker("", selection: Binding(
                        get: { Theme.color(hex: prefs.customAccentHex) },
                        set: { prefs.customAccentHex = Theme.hex(from: $0); prefs.accentID = "custom" }
                    ), supportsOpacity: false)
                    .labelsHidden()
                    .frame(width: 40, height: 40)
                    .overlay(
                        Circle()
                            .stroke(Color.primary.opacity(prefs.accentID == "custom" ? 0.55 : 0.15),
                                    lineWidth: prefs.accentID == "custom" ? 2 : 1)
                            .frame(width: 38, height: 38)
                            .allowsHitTesting(false)
                    )
                }
            }
            Toggle("Запирать настройки", isOn: $prefs.lockEnabled)
        } header: {
            Text("Оформление")
        } footer: {
            Text("Акцент красит кнопки, плашки пинга и выбранные пункты. Тема применяется сразу. При включённом замке подключиться можно сразу, а настройки, выходной IP и «поделиться» требуют Face ID.")
        }
    }

    // MARK: - Новые разделы

    private var serversSection: some View {
        Section {
            NavigationLink {
                PingSettingsView()
            } label: {
                HStack {
                    Label("Пинг и скорость", systemImage: "waveform.path.ecg")
                    Spacer()
                    Text(pingSummary).font(.caption).foregroundColor(.secondary)
                }
            }
            Toggle("Автовыбор быстрейшего", isOn: $prefs.autoFastest)
        } header: {
            Text("Серверы и замеры")
        } footer: {
            Text("Автовыбор подключает сервер с лучшим пингом после серии проверок.")
        }
    }

    private var pingSummary: String {
        let seconds = prefs.testTimeoutSec > 0 ? prefs.testTimeoutSec : 5
        let parallel = prefs.pingConcurrency > 0 ? String(prefs.pingConcurrency) : "все"
        return String(seconds) + " с · " + parallel
    }

    private var failoverSection: some View {
        Section {
            Toggle("Переключаться при обрыве", isOn: $prefs.autoFailover)
            NavigationLink {
                PriorityView()
            } label: {
                HStack {
                    Label("Приоритет серверов", systemImage: "list.number")
                    Spacer()
                    Text(String(priority.order.count) + " шт.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        } header: {
            Text("Отказоустойчивость")
        } footer: {
            Text("Если активный сервер несколько раз подряд не ответил, приложение переключится на следующий из списка приоритета.")
        }
    }

    private var dataSection: some View {
        Section {
            NavigationLink {
                BackupView()
            } label: {
                Label("Резервная копия", systemImage: "externaldrive")
            }
            Button(role: .destructive) {
                store.removeAll()
            } label: {
                Text("Удалить все серверы")
            }
        } header: {
            Text("Данные")
        } footer: {
            Text("Копия — один файл: серверы, папки, подписки, маршруты и настройки.")
        }
    }

    // MARK: - Ядро

    private var coreSection: some View {
        Section {
            ForEach(CoreInfo.lines) { item in
                HStack(alignment: .top) {
                    Text(item.title).font(.subheadline)
                    Spacer()
                    Text(item.value)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }
            HStack {
                Text("Состояние")
                Spacer()
                Text(engine.running ? "подключено · " + engine.activeCoreName : "выключено")
                    .font(.caption)
                    .foregroundColor(engine.running ? .green : .secondary)
                    .multilineTextAlignment(.trailing)
            }
            NavigationLink {
                LogsView(channel: .core)
            } label: {
                Label("Журнал", systemImage: "text.alignleft")
            }
            if engine.running {
                Button(role: .destructive) {
                    engine.stop()
                } label: {
                    Text("Отключить ядро")
                }
            }
        } header: {
            Text("Ядра")
        }
    }

    // MARK: - Протоколы при импорте

    private var protocolsSection: some View {
        Section {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { showProtocols = true }
            } label: {
                HStack {
                    Text("Протоколы при импорте")
                    Spacer()
                    Text(protocolsSummary)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
        } footer: {
            Text("Открывается список всех протоколов, которые умеет приложение. Выключенные не попадают в список при импорте и обновлении подписки.")
        }
    }

    /// Подписка с самым близким сроком окончания.
    private var nearestExpiring: Subscription? {
        var best: Subscription?
        for subscription in store.subscriptions {
            guard let expire = subscription.expire else { continue }
            if let current = best?.expire {
                if expire < current { best = subscription }
            } else {
                best = subscription
            }
        }
        return best
    }

    private var protocolsSummary: String {
        let total = ProfileKind.filterable.count
        let allowed = store.allowedKinds.count
        return allowed == total ? "Все" : String(allowed) + " из " + String(total)
    }

    /// Протоколы: панель снизу со списком и галочками. Ничего не закрывается по тапу —
    /// можно отметить несколько, внизу «Готово».
    private var protocolsSheet: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.45)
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

    // MARK: - Подписки

    private var subscriptionsSection: some View {
        Section {
            if store.subscriptions.isEmpty {
                Text("подписок нет — добавьте ссылку на экране «Серверы»")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            ForEach(store.subscriptions) { subscription in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(subscription.name).font(.subheadline.weight(.medium))
                        Spacer()
                        Text("\(subscription.count)").font(.caption).foregroundColor(.secondary)
                    }
                    Text(Self.shortURL(subscription.url))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    if let updated = subscription.updated {
                        Text("обновлено \(Self.dateFormatter.string(from: updated))")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Text(subscription.trafficText)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    if subscription.expire != nil {
                        Text(Self.expiryText(subscription))
                            .font(.caption2)
                            .foregroundColor(Self.expiryColor(subscription))
                    }
                }
                .padding(.vertical, 2)
                .contextMenu {
                    Button {
                        Task { await store.refresh(subscription) }
                    } label: {
                        Label("Обновить", systemImage: "arrow.clockwise")
                    }
                    Button(role: .destructive) {
                        store.remove(subscription)
                    } label: {
                        Label("Удалить подписку", systemImage: "trash")
                    }
                }
                .swipeActions {
                    Button(role: .destructive) {
                        store.remove(subscription)
                    } label: {
                        Label("Удалить", systemImage: "trash")
                    }
                }
            }
        } header: {
            Text("Подписки")
        } footer: {
            Text("Долгое нажатие — обновить или удалить. Удаление подписки убирает и её серверы.")
        }
    }

    // MARK: - Сеть

    private var networkSection: some View {
        Section {
            Picker("DNS", selection: $prefs.dnsMode) {
                ForEach(Prefs.DNSMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            if prefs.dnsMode != .system {
                TextField("https://1.1.1.1/dns-query", text: $prefs.dnsServer)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .font(.system(.footnote, design: .monospaced))
            }
            Text(prefs.dnsMode.hint)
                .font(.caption2)
                .foregroundColor(.secondary)

            Picker("Стек TUN", selection: $prefs.tunStack) {
                ForEach(Prefs.TUNStack.allCases) { stack in
                    Text(stack.title).tag(stack)
                }
            }
            .pickerStyle(.segmented)

            Stepper(value: $prefs.tunMTU, in: 1280...9000, step: 20) {
                HStack {
                    Text("MTU туннеля")
                    Spacer()
                    Text("\(prefs.tunMTU)")
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundColor(.secondary)
                }
            }
            Toggle("IPv6 в туннеле", isOn: $prefs.ipv6)
        } header: {
            Text("DNS и туннель")
        } footer: {
            Text("DNS применяется сразу. Стек, MTU и IPv6 включаются в конфиг сборки через Network Extension — в dev-режиме TUN не поднимается.")
        }
    }

    // MARK: - Пинг и скорость

    private var measurementSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("Таймаут проверки, с").font(.caption).foregroundColor(.secondary)
                TextField("5", text: Binding(
                    get: { prefs.testTimeoutSec > 0 ? String(prefs.testTimeoutSec) : "" },
                    set: { prefs.testTimeoutSec = Int($0.filter { $0.isNumber }.prefix(2)) ?? 0 }
                ))
                .keyboardType(.numberPad)
                .font(.system(.footnote, design: .monospaced))
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Адрес для пинга").font(.caption).foregroundColor(.secondary)
                TextField("https://1.1.1.1/cdn-cgi/trace", text: $prefs.pingTarget)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .font(.system(.footnote, design: .monospaced))
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Скачивание").font(.caption).foregroundColor(.secondary)
                TextField("https://speed.cloudflare.com/__down", text: $prefs.speedURL)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .font(.system(.footnote, design: .monospaced))
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Отдача").font(.caption).foregroundColor(.secondary)
                TextField("https://speed.cloudflare.com/__up", text: $prefs.speedUploadURL)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .font(.system(.footnote, design: .monospaced))
            }
            Picker("Объём теста", selection: $prefs.speedMegabytes) {
                Text("5 МБ").tag(5)
                Text("10 МБ").tag(10)
                Text("25 МБ").tag(25)
            }
        } header: {
            Text("Пинг и скорость")
        } footer: {
            Text("Пинг меряется по этому адресу через Clash API. Скорость — скачивание и отдача файла указанного объёма через выбранный сервер.")
        }
    }

    // MARK: - Уведомления

    private var alertsSection: some View {
        Section {
            Toggle("Напомнить за 3 дня до конца подписки", isOn: $prefs.notifyExpiry)
            if let nearest = nearestExpiring {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Ближайшее окончание").font(.subheadline)
                    Text(nearest.name + " · " + Self.dateFormatter.string(from: nearest.expire ?? Date()))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        } header: {
            Text("Уведомления")
        } footer: {
            Text("Уведомление ставит система: оно придёт, даже если приложение закрыто. Нужно разрешение на уведомления — iOS спросит при первом запуске.")
        }
    }

    // MARK: - Журнал и статистика

    private var journalSection: some View {
        Section {
            NavigationLink {
                LogsView(channel: .core)
            } label: {
                Label("Журнал", systemImage: "text.alignleft")
            }
        } footer: {
            Text("Журнал открывается на вкладке «Ядра»: соединения и рукопожатия. Вкладка «Debug» — что делает само приложение: импорт, маршрут, замеры. Экспорт в txt есть в обоих.")
        }
    }

    // MARK: - Системный VPN

    private var vpnSection: some View {
        Section {
            Toggle("Подключаться при запуске", isOn: $prefs.autoConnect)
            Toggle("Всегда держать подключение", isOn: $prefs.keepConnected)
            Toggle("Уведомлять о падении туннеля", isOn: $prefs.notifyTunnelDrop)
        } header: {
            Text("Системный VPN")
        } footer: {
            Text("«Подключаться при запуске» поднимает туннель, когда открываешь приложение (в том числе после выгрузки из памяти), если выбран сервер. «Всегда держать подключение» включает режим «по требованию»: iOS сама поднимает туннель при появлении сети и восстанавливает после падения расширения. Выключить VPN можно только из приложения. В LiveContainer без entitlement расширение не запускается — там работает dev-режим на экране «Серверы».")
        }
    }

    // MARK: - О приложении

    private var aboutSection: some View {
        Section {
            HStack {
                Text("Версия")
                Spacer()
                Text(Self.appVersion).foregroundColor(.secondary)
            }
            // Метка сборки: без неё по присланному логу нельзя понять, какая версия на телефоне,
            // и одинаковые симптомы в старой и новой сборке выглядят как «не исправили».
            HStack {
                Text("Сборка")
                Spacer()
                Text(Self.buildStamp).foregroundColor(.secondary)
            }
            HStack {
                Text("Обновление")
                Spacer()
                Text(updater.status.isEmpty ? "не проверялось" : updater.status)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.trailing)
            }
            Button {
                Task { await updater.check() }
            } label: {
                Label(updater.checking ? "Проверяю…" : "Проверить обновление", systemImage: "arrow.down.circle")
            }
            .disabled(updater.checking)
            if let release = updater.available {
                Link(destination: release.url) {
                    Label("Скачать " + release.version, systemImage: "square.and.arrow.down")
                }
            }
            Link(destination: URL(string: "https://github.com/Criticles/throne")!) {
                Label("Исходники на GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
            }
        } header: {
            Text("О приложении")
        }
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM.yyyy HH:mm"
        return formatter
    }()

    private static func expiryText(_ subscription: Subscription) -> String {
        guard let expire = subscription.expire else { return "" }
        let left = SubscriptionAlerts.daysLeft(subscription) ?? 0
        let date = dateFormatter.string(from: expire)
        if left < 0 { return "истекла " + date }
        return "до " + date + " · осталось " + String(left) + " дн."
    }

    private static func expiryColor(_ subscription: Subscription) -> Color {
        let left = SubscriptionAlerts.daysLeft(subscription) ?? 0
        if left < 0 { return .red }
        if left <= 3 { return .orange }
        return .secondary
    }

    private static func shortURL(_ raw: String) -> String {
        guard let url = URL(string: raw) else { return raw }
        let host = url.host ?? raw
        let tail = url.lastPathComponent
        return host + "/…/" + String(tail.prefix(4)) + "…"
    }

    private static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return short + " (" + build + ")"
    }

    /// Коммит, из которого собрано приложение (CI пишет его в Info.plist).
    private static var buildStamp: String {
        (Bundle.main.infoDictionary?["ThroneBuild"] as? String) ?? "локальная"
    }
}
