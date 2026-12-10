import SwiftUI
import UserNotifications

@main
struct WardenApp: App {
    // Делегат нужен ради кнопки «Вернуться» в баннере сторожа.
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate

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
    /// Изменения маршрута есть, но туннель их ещё не получил.
    @State private var configPending = false
    /// Запрос из баннера «Вернуться на свой сервер».
    @ObservedObject private var notifications = NotificationRouter.shared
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
        // Правила и маршрут меняются на любой вкладке: следим в корне, а не в «Серверах».
        // Но НЕ перезапускаем туннель на каждое изменение: раньше переключатели
        // в настройках пересобирали конфиг десяток раз подряд. Теперь копим и
        // применяем один раз — при выходе из настроек, при сворачивании приложения
        // или сразу при смене режима.
        .onReceive(NotificationCenter.default.publisher(for: .wardenConfigDirty)) { _ in
            configPending = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .wardenApplyConfig)) { _ in
            Task { await applyPendingConfig(reason: "вышли из настроек") }
        }
        .onChange(of: prefs.routingMode) { _ in
            // Режим меняет смысл всего конфига — применяем сразу, не дожидаясь выхода.
            Task {
                try? await Task.sleep(nanoseconds: 900_000_000)
                configPending = true
                await applyPendingConfig(reason: "сменился режим")
            }
        }
    }

    /// Применить отложенные изменения маршрута — один перезапуск на пачку правок.
    private func applyPendingConfig(reason: String) async {
        guard configPending, tunnel.isActive, let profile = store.selected else { return }
        guard let config = TunnelSetup.prepare(selected: profile, store: store,
                                               rules: rules, prefs: prefs) else { return }
        configPending = false
        TunnelLog.write("настройки: применяю изменения (\(reason))")
        // Свёрнутое приложение система усыпляет через секунды: без фоновой задачи
        // перезапуск мог оборваться между остановкой и стартом, и VPN оставался выключенным.
        let background = BackgroundTaskBox()
        background.begin()
        await tunnel.restart(with: config)
        background.end()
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
                .tabItem { Label("Статистика", systemImage: "chart.bar.xaxis") }
                .tag(2)
            SettingsView()
                .tabItem { Label("Настройки", systemImage: "gearshape.fill") }
                .tag(3)
        }
        // Мигающее подчёркивание под «Настройками», когда есть обновление.
        .overlay(alignment: .bottom) {
            if updater.newBuild != nil {
                UpdateUnderline()
            }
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
            // Обновления: проверяем при старте, чтобы точка на «Настройках»
            // появилась сразу, а не после визита в сами настройки.
            await updater.checkBuild()
            // Сбор статистики трафика стартует вместе с приложением: иначе при
            // закрытой вкладке «Статистика» ничего не копилось.
            TrafficSampler.shared.attach(engine: engine, tunnel: tunnel, store: store)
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
            guard phase != .active else {
                // Вернулись в приложение, а туннель не поднят — поднимаем снова.
                Task { await autoConnectIfNeeded() }
                // Сеть теперь точно есть — перепроверяем обновления: при старте
                // запрос мог не пройти, пока туннель поднимался.
                Task { await updater.checkBuild() }
                return
            }
            // Свернули приложение — накопленные правки маршрута НЕ применяем:
            // перезапуск туннеля теперь только по явным событиям — выход из
            // «Маршрутизации», тумблеры локальной сети/рекламы, смена режима.
        }
        // Смена вкладки (ушёл из «Маршрута»/«Настроек») — применяем накопленное
        // одним перезапуском; внутри вкладки правки копятся без рестартов.
        .onChange(of: router.tab) { _ in
            guard configPending else { return }
            Task { await applyPendingConfig(reason: "вышел из настроек маршрута") }
        }
        // Тумблеры настроек маршрутизации применяются сразу после переключения.
        .onChange(of: prefs.blockAds) { _ in
            Task {
                try? await Task.sleep(nanoseconds: 900_000_000)
                configPending = true
                await applyPendingConfig(reason: "сменился тумблер рекламы")
            }
        }
        .onChange(of: prefs.bypassLocalNetwork) { _ in
            Task {
                try? await Task.sleep(nanoseconds: 900_000_000)
                configPending = true
                await applyPendingConfig(reason: "сменился тумблер локальной сети")
            }
        }
        .onChange(of: notifications.pendingTag) { tag in
            guard let tag, !tag.isEmpty else { return }
            notifications.pendingTag = nil
            Task {
                // Возврат по кнопке из баннера: тот же селектор, что и при тапе по серверу.
                if await tunnel.switchServer(tag: tag) {
                    LogStore.shared.append("сторож: вернулся на сервер по кнопке из уведомления")
                } else {
                    LogStore.shared.append("сторож: переключение по кнопке не удалось")
                }
            }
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
            // Сторож и монитор связи уведомляют из расширения — разрешение нужно заранее,
            // независимо от того, включён ли автопереход между серверами.
            _ = await SubscriptionAlerts.requestPermission()
            // События расширения: баннер из расширения система может не показать,
            // поэтому дописываем их в журнал и чистим очередь.
            for event in TunnelEventsStore.read() {
                LogStore.shared.append("туннель: " + event.title + " — " + event.body)
            }
            TunnelEventsStore.clear()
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

/// Фоновая задача на время перезапуска туннеля: держит приложение живым, пока
/// не пройдут и остановка, и повторный старт.
@MainActor
private final class BackgroundTaskBox {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    func begin() {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "warden.restart") { [weak self] in
            self?.end()
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

extension RootView {
    /// Автоподключение: если включено и сервер выбран, поднимаем системный туннель
    /// с реальным конфигом. В LiveContainer расширения нет — там запуск не пройдёт,
    /// это ожидаемо и в лог просто попадёт ошибка.
    private func autoConnectIfNeeded() async {
        // Сначала спрашиваем систему: локальный флаг устаревает, пока приложение
        // не работало, и автоподключение поднимало второй туннель поверх живого.
        await tunnel.reload()
        // Выключенный вручную VPN автоподключение не трогает — до следующего явного включения.
        guard prefs.autoConnect, !TunnelController.userDisabled,
              !tunnel.isConnected, !tunnel.isConnecting,
              let profile = store.selected else { return }
        guard let config = TunnelSetup.prepare(selected: profile, store: store, rules: rules, prefs: prefs) else { return }
        TunnelLog.write("autoConnect: \(profile.name)")
        await tunnel.toggle(config: config)
    }

    /// Напоминания о конце подписки: одно уведомление на подписку, за 3 дня.
    private func scheduleExpiryAlerts() async {
        guard prefs.notifyExpiry else { return }
        _ = await SubscriptionAlerts.requestPermission()
        let center = UNUserNotificationCenter.current()
        for subscription in store.subscriptions {
            await SubscriptionAlerts.schedule(subscription)
        }
        // Призраки удалённых подписок: запланированные напоминания, у которых
        // запись уже стёрта, иначе они выстрелят в Центр уведомлений как «aristasia».
        let pending = await center.pendingNotificationRequests()
        let valid = Set(store.subscriptions.map { SubscriptionAlerts.identifierPrefix + $0.id.uuidString })
        let stale = pending.map(\.identifier).filter {
            $0.hasPrefix(SubscriptionAlerts.identifierPrefix) && !valid.contains($0)
        }
        if !stale.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: stale)
            LogStore.shared.append("подписки: сняты напоминания удалённых — " + String(stale.count))
        }
    }
}

/// Мигающее подчёркивание под вкладкой «Настройки», когда в TestFlight
/// лежит сборка новее установленной. Рисуется поверх системной панели:
/// штатный badge у TabView кастомизировать нельзя, а красная точка выглядит чужо.
private struct UpdateUnderline: View {
    /// 4 вкладки: «Настройки» — четвёртая, её центр на 3,5 слота.
    private let tabIndex: CGFloat = 3
    private let tabCount: CGFloat = 4
    @State private var bright = false

    var body: some View {
        GeometryReader { geo in
            let slot = geo.size.width / tabCount
            // Надпись вкладки сидит у нижней кромки панели; полоска — сразу
            // под словом. Без ignoresSafeArea: отсчёт от края панели,
            // а не от края экрана (иначе полоска уезжала в домашний индикатор).
            let y = geo.size.height - 10
            Capsule()
                .fill(Theme.accent)
                .frame(width: 30, height: 3)
                .position(x: slot * (tabIndex + 0.5), y: y)
                .opacity(bright ? 1 : 0.1)
                .onAppear {
                    withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
                        bright = true
                    }
                }
        }
        .allowsHitTesting(false)
    }
}
