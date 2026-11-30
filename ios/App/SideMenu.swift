import SwiftUI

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
    @State private var about = false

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

            if !isOpen {
                handle
            }
        }
        .sheet(isPresented: $about) {
            AboutSheet()
        }
    }

    private var progress: CGFloat {
        min(max(drag, 0), 1)
    }

    @ViewBuilder
    private var content: some View {
        switch router.tab {
        case 1: RoutingView()
        case 2: ConnectionsView()
        case 3: SettingsView()
        default: ProfilesView()
        }
    }

    /// Язычок на кромке: по нему видно, что меню вообще есть.
    private var handle: some View {
        VStack {
            Spacer()
            HStack {
                Button { openPanel() } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 18, height: 54)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Theme.accent.opacity(0.85))
                        )
                }
                .buttonStyle(.plain)
                .padding(.leading, 2)
                Spacer()
            }
            Spacer()
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Throne")
                .font(.system(size: 20, weight: .bold))
                .padding(.horizontal, 16)
                .padding(.top, 18)
                .padding(.bottom, 10)

            item(0, "square.stack.3d.up.fill", "Серверы")
            item(nil, "square.grid.2x2", "Группы") {
                // Группы — это лист внутри «Серверов», поэтому переключаем вкладку и просим открыть.
                router.tab = 0
                NotificationCenter.default.post(name: .throneOpenGroups, object: nil)
            }
            item(1, "arrow.triangle.branch", "Маршруты")
            item(2, "arrow.left.arrow.right", "Соединения")

            Divider().background(Color.secondary.opacity(0.25)).padding(.vertical, 8)

            item(nil, "text.alignleft", "Журнал") {
                // Журнал живёт внутри настроек отдельной строкой, но отсюда открывается сразу.
                router.tab = 3
                NotificationCenter.default.post(name: .throneOpenLog, object: nil)
            }
            item(3, "gearshape.fill", "Настройки")
            item(nil, "info.circle", "О приложении") {
                about = true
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

    private func item(_ tab: Int?, _ symbol: String, _ title: String,
                      action: (() -> Void)? = nil) -> some View {
        Button {
            if let tab { router.tab = tab }
            action?()
            closePanel()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 22)
                Text(title).font(.system(size: 15.5, weight: .semibold))
                Spacer()
            }
            .foregroundColor(tab != nil && router.tab == tab ? Theme.accent : .primary)
            .padding(.vertical, 11)
            .padding(.horizontal, 14)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(tab != nil && router.tab == tab ? Theme.accent.opacity(0.16) : .clear)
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
        withAnimation(.easeOut(duration: 0.2)) { isOpen = true; drag = 1 }
    }

    private func closePanel() {
        withAnimation(.easeOut(duration: 0.18)) { isOpen = false; drag = 0 }
    }
}

/// «О приложении» из бокового меню: версия, сборка и версии ядер.
struct AboutSheet: View {
    @Environment(\.presentationMode) private var presentation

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
                        Text(Bundle.main.infoDictionary?["ThroneBuild"] as? String ?? "—")
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("Приложение")
                } footer: {
                    Text("Throne для iOS. Ядро — sing-box (форк throneproj) и Turnable как транспорт.")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("О приложении")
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

extension Notification.Name {
    /// Просьба открыть журнал: боковое меню шлёт его в «Настройки».
    static let throneOpenLog = Notification.Name("throne.openLog")
    /// Просьба открыть «Группы»: лист живёт в «Серверах».
    static let throneOpenGroups = Notification.Name("throne.openGroups")
}
