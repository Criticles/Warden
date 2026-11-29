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
            StatsView()
                .tabItem { Label("Статистика", systemImage: "chart.bar.fill") }
                .tag(3)
            SettingsView()
                .tabItem { Label("Настройки", systemImage: "gearshape.fill") }
                .tag(4)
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
        guard let config = try? ConfigBuilder.systemConfig(
            profile: profile,
            plan: rules.plan,
            quickPlan: rules.quickPlan,
            ruleSetPaths: rules.ruleSetPaths()
        ) else { return }
        TunnelLog.write("autoConnect: \(profile.name)")
        await tunnel.toggle(config: config)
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

/// Системный VPN через Network Extension. Открывается из настроек, поэтому своего
/// NavigationView не держит — иначе внутри стека получился бы второй.
struct ContentView: View {
    @EnvironmentObject private var store: ProfileStore
    @EnvironmentObject private var rules: RuleStore
    @EnvironmentObject private var tunnel: TunnelController
    @State private var log = ""
    @State private var configError = ""
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        List {
            Section {
                HStack {
                    Text(tunnel.statusText).font(.headline)
                    Spacer()
                    Circle()
                        .fill(tunnel.isConnected ? Color.green : Color.secondary.opacity(0.4))
                        .frame(width: 10, height: 10)
                }
                Text("ядро: \(tunnel.coreVersion)")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                Button {
                    Task { await startTunnel() }
                } label: {
                    Text(tunnel.isConnected ? "Отключить" : "Подключить")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(tunnel.busy)
                if !configError.isEmpty {
                    Text(configError)
                        .font(.footnote)
                        .foregroundColor(Theme.accent)
                }
            }

            Section("Лог расширения") {
                Text(log.isEmpty ? "пусто" : log)
                    .font(.system(.caption2, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Системный VPN")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { Task { await tunnel.reload() } }
        .onReceive(timer) { _ in log = TunnelLog.read() }
    }
    /// Туннель поднимаем с настоящим конфигом профиля: TUN + его сервер + маршрут.
    /// P0-заглушка осталась только как запасной вариант, если профиль не выбран.
    private func startTunnel() async {
        guard let profile = store.selected else {
            configError = "Сначала выбери сервер на вкладке «Серверы»."
            return
        }
        do {
            let config = try ConfigBuilder.systemConfig(
                profile: profile,
                plan: rules.plan,
                quickPlan: rules.quickPlan,
                ruleSetPaths: rules.ruleSetPaths())
            configError = ""
            TunnelLog.write("systemConfig: \(profile.name), \(config.count) байт")
            await tunnel.toggle(config: config)
        } catch {
            configError = "Не собрать конфиг: \(error.localizedDescription)"
        }
    }

}
