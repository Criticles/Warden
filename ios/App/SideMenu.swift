import SwiftUI

/// Кнопка «открыть шторку» для тулбара: показывается только в режиме бокового меню.
struct DrawerButton: View {
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var prefs: Prefs

    var body: some View {
        if prefs.menuStyle == .side {
            Button {
                router.drawerOpen = true
            } label: {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 15, weight: .semibold))
            }
            .accessibilityLabel("Меню")
        }
    }
}

/// Боковое меню вместо нижней панели: те же четыре раздела плюс журнал и настройки,
/// но панель выезжает слева — как в настольном Throne.
///
/// Открывается свайпом от левого края или тапом по язычку на кромке; закрывается
/// тапом по затемнению, свайпом влево или выбором раздела.
struct SideMenuRoot: View {
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var prefs: Prefs
    @State private var isOpen = false
    /// Сдвиг панели во время жеста: 0 — закрыта, 1 — открыта.
    @State private var drag: CGFloat = 0

    private static let panelWidth: CGFloat = 268

    var body: some View {
        ZStack(alignment: .leading) {
            content
                .contentShape(Rectangle())
                .gesture(edgeDrag)

            if isOpen || drag > 0 {
                Color.black.opacity(0.4 * progress)
                    .ignoresSafeArea()
                    .onTapGesture { closePanel() }
                panel
                    .offset(x: -Self.panelWidth * (1 - progress))
            }

        }
        .onChange(of: router.drawerOpen) { wants in
            if wants { openPanel() }
        }
        .onChange(of: router.sidePage) { page in
            if page != nil, isOpen { closePanel() }
        }
    }

    private var progress: CGFloat {
        min(max(drag, 0), 1)
    }

    @ViewBuilder
    private var content: some View {
        if let page = router.sidePage {
            switch page {
            case .groups:
                SubscriptionEditorView(inDrawer: true)
            case .about:
                AboutView()
            }
        } else {
            tabs
        }
    }

    @ViewBuilder
    private var tabs: some View {
        switch router.tab {
        case 1: RoutingView()
        case 2: ConnectionsView()
        case 3: SettingsView()
        default: ProfilesView()
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Warden")
                .font(.system(size: 20, weight: .bold))
                .padding(.horizontal, 16)
                .padding(.top, 18)
                .padding(.bottom, 10)

            item(0, "square.stack.3d.up.fill", "Серверы")
            item(nil, "square.grid.2x2", "Группы", page: .groups) {
                router.sidePage = .groups
            }
            item(1, "arrow.triangle.branch", "Маршруты")
            item(2, "chart.bar.xaxis", "Статистика")

            Divider().background(Color.secondary.opacity(0.25)).padding(.vertical, 8)

            // Журнал живёт внутри настроек отдельной строкой, но отсюда открывается
            // сразу. Пока журнал открыт — подсвечивается «Журнал», а не «Настройки».
            item(nil, "text.alignleft", "Журнал", journal: true) {
                NotificationCenter.default.post(name: .throneOpenLog, object: nil)
            }
            item(3, "gearshape.fill", "Настройки")
            item(nil, "info.circle", "О приложении", page: .about) {
                router.sidePage = .about
            }

            Spacer()
            HStack {
                Text(Prefs.currentAppVersion)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
        }
        .frame(width: Self.panelWidth)
        .frame(maxHeight: .infinity)
        .background(
            ZStack {
                Color(uiColor: .secondarySystemGroupedBackground)
                LinearGradient(colors: [Theme.accent.opacity(0.16), .clear],
                               startPoint: .top, endPoint: .center)
            }
            .ignoresSafeArea()
        )
        .gesture(
            DragGesture()
                .onChanged { value in
                    drag = max(0, 1 + value.translation.width / Self.panelWidth)
                }
                .onEnded { value in
                    if value.translation.width < -60 { closePanel() } else { drag = 0 }
                }
        )
    }

    /// Активен ли пункт: открытая боковая страница светит своим пунктом («Группы»,
    /// «О приложении»), открытый журнал — пунктом «Журнал», иначе — текущая вкладка.
    /// Раньше «Группы» подсвечивала «Серверы», потому что страница живёт поверх вкладки 0.
    private func isItemActive(_ tab: Int?, page: AppRouter.SidePage?, journal: Bool) -> Bool {
        if journal { return router.journalOpen }
        if let page { return router.sidePage == page }
        if tab == 3 { return router.sidePage == nil && router.tab == 3 && !router.journalOpen }
        return tab != nil && router.sidePage == nil && router.tab == tab
    }

    private func item(_ tab: Int?, _ symbol: String, _ title: String,
                      page: AppRouter.SidePage? = nil, journal: Bool = false,
                      action: (() -> Void)? = nil) -> some View {
        Button {
            closePanel()
            // Контент под панелью меняем после того, как она уехала: тяжёлая
            // перерисовка нового экрана на главном потоке съедала кадры анимации
            // закрытия, и панель выглядела закрывшейся мгновенно.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.27) {
                if let tab {
                    router.sidePage = nil
                    router.tab = tab
                }
                action?()
            }
        } label: {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 22)
                Text(title).font(.system(size: 15.5, weight: .semibold))
                Spacer()
            }
            .foregroundColor(isItemActive(tab, page: page, journal: journal) ? Theme.accent : .primary)
            .padding(.vertical, 11)
            .padding(.horizontal, 14)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(isItemActive(tab, page: page, journal: journal) ? Theme.accent.opacity(0.16) : .clear)
            )
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
    }

    private var edgeDrag: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                guard !isOpen else { return }
                // Тянем от левого края: считаем прогресс по горизонтали.
                drag = max(0, min(1, value.translation.width / Self.panelWidth))
            }
            .onEnded { value in
                guard !isOpen else { return }
                if value.translation.width > 70 { openPanel() } else { drag = 0 }
            }
    }

    private func openPanel() {
        withAnimation(.easeInOut(duration: 0.25)) { isOpen = true; drag = 1 }
    }

    private func closePanel() {
        router.drawerOpen = false
        withAnimation(.easeInOut(duration: 0.25)) { isOpen = false; drag = 0 }
    }
}

/// «О приложении» из бокового меню: версия, сборка и версии ядер.
struct AboutView: View {
    var body: some View {
        NavigationView {
            List {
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
                } header: {
                    Text("Ядра")
                }
                Section {
                    HStack {
                        Text("Версия")
                        Spacer()
                        Text(Prefs.currentAppVersion).foregroundColor(.secondary)
                    }
                    HStack {
                        Text("Сборка")
                        Spacer()
                        Text(Bundle.main.infoDictionary?["WardenBuild"] as? String ?? "—")
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("Приложение")
                } footer: {
                    Text("Warden для iOS. Ядро — sing-core на базе sing-box (форк throneproj) и Turnable как транспорт.")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("О приложении")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    DrawerButton()
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}

extension Notification.Name {
    /// Просьба открыть журнал: боковое меню шлёт его в «Настройки».
    static let throneOpenLog = Notification.Name("warden.openLog")
    /// Просьба открыть «Группы»: лист живёт в «Серверах».
    static let throneOpenGroups = Notification.Name("warden.openGroups")
}
