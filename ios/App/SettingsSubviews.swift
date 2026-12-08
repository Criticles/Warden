import SwiftUI

/// Строка-переход в настройках: подпись слева, короткое значение и шеврон справа.
struct SettingsValueRow: View {
    let icon: String
    let title: String
    let value: String

    var body: some View {
        HStack(spacing: 10) {
            Label(title, systemImage: icon)
            Spacer(minLength: 8)
            Text(value)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
    }
}

/// «Локальный прокси»: порт, случайный порт и авторизация — как в Throne на ПК.
struct ProxySettingsView: View {
    @EnvironmentObject private var prefs: Prefs

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("Адрес")
                    Spacer()
                    Text("127.0.0.1").foregroundColor(.secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Порт").font(.caption).foregroundColor(.secondary)
                    TextField("7891", text: Binding(
                        get: { prefs.proxyPort > 0 ? String(prefs.proxyPort) : "" },
                        set: { prefs.proxyPort = min(Int($0.filter { $0.isNumber }.prefix(5)) ?? 0, 65535) }
                    ))
                    .keyboardType(.numberPad)
                    .font(.system(.footnote, design: .monospaced))
                }
                Toggle("Случайный порт", isOn: $prefs.proxyRandomPort)
            } header: {
                Text("Порт")
            } footer: {
                Text("Порт выбирается заново при каждом подключении; указанный выше тогда не используется.")
            }

            Section {
                Toggle("Включить авторизацию", isOn: $prefs.proxyAuth)
                if prefs.proxyAuth {
                    TextField("Логин", text: $prefs.proxyLogin)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .font(.system(.footnote, design: .monospaced))
                    SecureField("Пароль", text: $prefs.proxyPassword)
                        .font(.system(.footnote, design: .monospaced))
                }
            } header: {
                Text("Авторизация")
            } footer: {
                Text("Без логина и пароля локальный порт может использовать любое приложение на устройстве. Изменения применятся после переподключения.")
            }
        }
        .navigationTitle("Локальный прокси")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) { DrawerButton() }
        }
    }
}

/// «DNS и туннель»: режим DNS, сервер, стек TUN, MTU и IPv6.
struct NetworkSettingsView: View {
    @EnvironmentObject private var prefs: Prefs

    var body: some View {
        Form {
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
            } header: {
                Text("DNS")
            } footer: {
                Text("DNS применяется сразу, без перезапуска подключения.")
            }

            Section {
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
                Text("Туннель")
            } footer: {
                Text("Стек, MTU и IPv6 применяются при следующем подключении.")
            }
        }
        .navigationTitle("DNS и туннель")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) { DrawerButton() }
        }
    }
}

/// «Ядра»: версии, состояние и журнал. Раньше это лежало прямо в настройках, вместе с кнопкой стопа.
struct CoreSettingsView: View {
    @EnvironmentObject private var engine: DevEngine
    @EnvironmentObject private var tunnel: TunnelController

    /// Что показывать в «Состоянии»: ядро в системном туннеле живёт в расширении,
    /// а не в процессе приложения — DevEngine при этом выключен, и раньше экран
    /// показывал «выключено», хотя VPN работал.
    private var stateText: String {
        if tunnel.isActive { return "туннель · sing-box в расширении" }
        if engine.running { return "подключено · " + engine.activeCoreName }
        return "выключено"
    }

    private var stateColor: Color {
        (tunnel.isActive || engine.running) ? .green : .secondary
    }

    var body: some View {
        Form {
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
                    Text(stateText)
                        .font(.caption)
                        .foregroundColor(stateColor)
                        .multilineTextAlignment(.trailing)
                }
            } header: {
                Text("Версии")
            } footer: {
                Text("Ядра входят в приложение и обновляются вместе с ним.")
            }

            Section {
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
                Text("Работа")
            }
        }
        .navigationTitle("Ядра")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) { DrawerButton() }
        }
    }
}

/// «Список подписок»: сроки, трафик, обновление и удаление — одним экраном.
struct SubscriptionsListView: View {
    @EnvironmentObject private var store: ProfileStore
    @EnvironmentObject private var prefs: Prefs

    var body: some View {
        List {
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
                Text("Напоминания")
            } footer: {
                Text("Уведомление ставит система: оно придёт, даже если приложение закрыто.")
            }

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
                            Text(String(subscription.count)).font(.caption).foregroundColor(.secondary)
                        }
                        Text(Self.shortURL(subscription.url))
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        if let updated = subscription.updated {
                            Text("обновлено " + Self.dateFormatter.string(from: updated))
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
        .listStyle(.insetGrouped)
        .navigationTitle("Подписки")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) { DrawerButton() }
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

    /// Дата без времени: в списке подписок важна именно дата обновления.
    static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    /// «до 14.12.2026» — срок подписки для строки в списке.
    static func expiryText(_ subscription: Subscription) -> String {
        guard let expire = subscription.expire else { return "" }
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM.yyyy"
        return "до " + formatter.string(from: expire)
    }

    /// Цвет срока: просрочено — красный, меньше трёх дней — оранжевый.
    static func expiryColor(_ subscription: Subscription) -> Color {
        guard let expire = subscription.expire else { return .secondary }
        let days = Calendar.current.dateComponents([.day], from: Date(), to: expire).day ?? 0
        if days < 0 { return .red }
        if days <= 3 { return .orange }
        return .secondary
    }

    /// Короткая подпись ссылки: хост и хвост пути, чтобы не растягивать строку.
    static func shortURL(_ raw: String) -> String {
        guard let url = URL(string: raw), let host = url.host else { return raw }
        let tail = url.path
        guard !tail.isEmpty else { return host }
        return host + "/…" + String(tail.suffix(6))
    }
}
