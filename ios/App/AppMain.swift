import SwiftUI

@main
struct ThroneApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}

/// Три экрана: серверы, маршрут и настройки. Журнал и статистика живут внутри настроек —
/// так на нижней панели остаётся только то, чем пользуются каждый день.
struct RootView: View {
    @StateObject private var store = ProfileStore()
    @StateObject private var engine = DevEngine()
    @StateObject private var prefs = Prefs()
    @StateObject private var rules = RuleStore()
    @StateObject private var traffic = TrafficMonitor()
    @StateObject private var updater = UpdateChecker()
    @StateObject private var router = AppRouter()
    /// Один контроллер туннеля на всё приложение: нужен и экрану «Системный VPN»,
    /// и автоподключению при запуске.
    @StateObject private var tunnel = TunnelController()
    private let upkeep = Timer.publish(every: 1800, on: .main, in: .common).autoconnect()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if prefs.menuStyle == .side {
                SideMenuRoot()
                    .environmentObject(store)
                    .environmentObject(engine)
                    .environmentObject(prefs)
                    .environmentObject(rules)
                    .environmentObject(traffic)
                    .environmentObject(updater)
                    .environmentObject(router)
                    .environmentObject(tunnel)
                    .accentColor(Theme.accent)
                    .id(prefs.accentID)
                    .preferredColorScheme(prefs.appearance.scheme)
            } else {
                tabs
            }
        }
    }

    private var tabs: some View {
        TabView(selection: $router.tab) {
            ProfilesView()
                .tabItem { Label("Серверы", systemImage: "square.stack.3d.up.fill") }
                .tag(0)
            RoutingView()
                .tabItem { Label("Маршрут", systemImage: "arrow.triangle.branch") }
                .tag(1)
            ConnectionsView()
                .tabItem { Label("Соединения", systemImage: "arrow.left.arrow.right") }
                .tag(2)
            SettingsView()
                .tabItem { Label("Настройки", systemImage: "gearshape.fill") }
                .tag(3)
        }
        .environmentObject(store)
        .environmentObject(engine)
        .environmentObject(prefs)
        .environmentObject(rules)
        .environmentObject(traffic)
        .environmentObject(updater)
        .environmentObject(router)
        .environmentObject(tunnel)
        .task {
            // Сбор статистики трафика стартует вместе с приложением: иначе при
            // закрытой вкладке «Соединения» ничего не копилось.
            TrafficSampler.shared.attach(engine: engine)
        }
        .accentColor(Theme.accent)
        // Смена акцента перерисовывает интерфейс: цвет берётся из статического Theme,
        // и без нового `.id` открытые экраны остались бы в старом цвете.
        .id(prefs.accentID)
        .preferredColorScheme(prefs.appearance.scheme)
        .onOpenURL { url in
            // throne://import?url=<ссылка> — так профиль приходит из QR или другого приложения.
            guard url.scheme?.lowercased() == "throne" else { return }
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let value = components.queryItems?.first(where: { $0.name == "url" })?.value {
                Task { await store.importAny(value) }
            }
        }
        .onChange(of: scenePhase) { phase in
            // Вернулись в приложение, а туннель не поднят — поднимаем снова.
            guard phase == .active else { return }
            Task { await autoConnectIfNeeded() }
        }
        .onReceive(upkeep) { _ in
            Task {
                await store.autoUpdateIfNeeded()
                await rules.autoUpdateIfNeeded()
                await scheduleExpiryAlerts()
            }
        }
        .task {
            // Значок применяем при запуске: iOS хранит выбор сам, поэтому при совпадении
            // вызова не будет и системное окно не появится.
            AppIconSwitcher.apply(prefs.appIcon)
            // Автообновление подписок и наборов правил: фоновых задач iOS не даёт,
            // поэтому проверяем при запуске — и пока приложение открыто, по таймеру.
            await store.autoUpdateIfNeeded()
            await rules.autoUpdateIfNeeded()
            await updater.check()
            await scheduleExpiryAlerts()
            await autoConnectIfNeeded()
        }
    }
}

extension RootView {
    /// Автоподключение: если включено и сервер выбран, поднимаем системный туннель
    /// с реальным конфигом. В LiveContainer расширения нет — там запуск не пройдёт,
    /// это ожидаемо и в лог просто попадёт ошибка.
    private func autoConnectIfNeeded() async {
        guard prefs.autoConnect, !tunnel.isConnected, let profile = store.selected else { return }
        guard let config = tunnelConfig(for: profile) else { return }
        TunnelLog.write("autoConnect: \(profile.name)")
        await tunnel.toggle(config: config)
    }

    /// Конфиг системного туннеля: выбранный сервер плюс приоритетные — в одном ядре
    /// с селектором `proxy`. Тогда расширение сможет переключиться само, без перезапуска.
    private func tunnelConfig(for profile: Profile) -> String? {
        var pool = [profile]
        for id in PriorityStore.shared.order where pool.count < 12 {
            guard let next = store.profiles.first(where: { $0.id == id }),
                  next.id != profile.id,
                  ConfigBuilder.poolableKinds.contains(next.kind) else { continue }
            pool.append(next)
        }
        if let built = try? ConfigBuilder.tunnelConfig(profiles: pool, selected: profile,
                                                       plan: rules.plan,
                                                       quickPlan: rules.quickPlan,
                                                       ruleSetPaths: rules.ruleSetPaths(),
                                                       chainEntries: store.chainEntries()) {
            TunnelLog.write("config: пул \(pool.count) серверов, селектор \(built.selector)")
            return built.json
        }
        // Xray, Turnable или цепочка в пул не входят — собираем одиночный конфиг, как раньше.
        return try? ConfigBuilder.systemConfig(
            profile: profile,
            plan: rules.plan,
            quickPlan: rules.quickPlan,
            ruleSetPaths: rules.ruleSetPaths()
        )
    }

    /// Напоминания о конце подписки: одно уведомление на подписку, за 3 дня.
    private func scheduleExpiryAlerts() async {
        guard prefs.notifyExpiry else { return }
        _ = await SubscriptionAlerts.requestPermission()
        for subscription in store.subscriptions {
            await SubscriptionAlerts.schedule(subscription)
        }
    }
}
