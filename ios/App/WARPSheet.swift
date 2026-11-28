import SwiftUI

/// Создание WARP: регистрация аккаунта Cloudflare и профиль AmneziaWG с junk-параметрами.
/// Эндпоинт можно сменить — на этой сети отдельные адреса периодически перестают отвечать.
struct WARPSheet: View {
    @EnvironmentObject private var store: ProfileStore
    @EnvironmentObject private var prefs: Prefs
    @EnvironmentObject private var engine: DevEngine
    @Environment(\.presentationMode) private var presentation

    @State private var busy = false
    @State private var status = "WARP регистрируется в Cloudflare и подключается через AmneziaWG"
    @State private var error = ""
    @State private var endpointIndex = 0
    @State private var created: Profile?
    /// Куда положить профиль: своя папка с именем или существующая.
    /// Имя новой папки — нужно только если пользователь выбрал «Новая папка».
    /// Пустое поле = «По умолчанию»: папка получит имя «WARP».
    @State private var folderName = ""
    @State private var targetFolder: UUID?
    /// Создавать новую папку (иначе профиль ляжет в «Все» или в выбранную).
    @State private var createsFolder = true
    @State private var choosingFolder = false
    /// Узел Cloudflare, на который посадили туннель: NRT, HKG, DME…
    @State private var nodeText = "—"

    private var endpoint: String { WARPCreator.endpoints[endpointIndex] }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "circle.grid.cross")
                            .foregroundColor(Theme.accent)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(created == nil ? "WARP не создан" : "WARP готов")
                                .font(.subheadline.weight(.semibold))
                            Text(status)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer(minLength: 6)
                        if busy { ProgressView() }
                    }
                } header: {
                    Text("Состояние")
                }

                Section {
                    Toggle("Искать эндпоинт автоматически", isOn: $prefs.autoEndpoint)
                } footer: {
                    Text("Пока WARP включён, приложение проверяет связь каждые 45 секунд. Три неудачи подряд — переход на следующий адрес из списка.")
                }

                Section {
                    // Создаёт профиль сразу, но в «Все»: папку назначает «Сохранить».
                    Button {
                        Task { await create(assignFolder: false) }
                    } label: {
                        HStack {
                            Text(created == nil ? "Создать WARP" : "Создать ещё один WARP")
                            Spacer()
                            if busy { ProgressView() }
                        }
                    }
                    .disabled(busy)
                }

                Section {
                    // Поле имени — только когда создаём новую папку.
                    if createsFolder {
                        TextField("WARP", text: $folderName)
                    }
                    Button {
                        withAnimation(.easeOut(duration: 0.15)) { choosingFolder = true }
                    } label: {
                        HStack {
                            Text("Или выбрать существующую")
                                .foregroundColor(.primary)
                            Spacer()
                            if let targetFolder, !createsFolder {
                                Text(store.folderName(targetFolder))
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
                }

                Section {

                    if let created {
                        Button {
                            Task { await rotate(created) }
                        } label: {
                            Label("Сменить эндпоинт у этого WARP", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(busy)
                    }
                }

                if !error.isEmpty {
                    Section {
                        Text(error).font(.caption).foregroundColor(Theme.accent)
                    }
                }
            }
            .navigationTitle("WARP")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { presentation.wrappedValue.dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") { Task { await save() } }
                        .disabled(busy)
                }
            }
        }
        .navigationViewStyle(.stack)
        .overlay(
            Group {
                if choosingFolder {
                    FolderChoiceSheet(
                        title: "Куда добавить",
                        defaultTitle: "Без папки",
                        defaultDetail: "все серверы",
                        clearTitle: createsFolder ? nil : "Отменить выбор",
                        options: store.folders.map { folder in
                            FolderChoiceSheet.Option(id: folder.id,
                                                     title: folder.name,
                                                     detail: String(store.count(in: folder.id)),
                                                     isDefault: false)
                        },
                        onDefault: {
                            targetFolder = nil
                            createsFolder = false
                            withAnimation(.easeOut(duration: 0.15)) { choosingFolder = false }
                        },
                        onPick: { option in
                            targetFolder = option.id
                            createsFolder = false
                            withAnimation(.easeOut(duration: 0.15)) { choosingFolder = false }
                        },
                        onNew: {
                            targetFolder = nil
                            createsFolder = true
                            withAnimation(.easeOut(duration: 0.15)) { choosingFolder = false }
                        },
                        onClear: {
                            targetFolder = nil
                            createsFolder = true
                            withAnimation(.easeOut(duration: 0.15)) { choosingFolder = false }
                        },
                        onCancel: { withAnimation(.easeOut(duration: 0.15)) { choosingFolder = false } }
                    )
                }
            }
        )
    }

    /// Поднимает туннель на созданном профиле и читает узел выхода.
    private func checkNode() async {
        guard let profile = created ?? store.profiles.first(where: { WARPCreator.isWARP($0) }) else {
            nodeText = "сначала создай WARP"
            return
        }
        busy = true
        nodeText = "проверяю…"
        if !engine.running {
            engine.start(profile: profile, pool: store.profiles)
        }
        let node = await WARPNode.fetch(port: engine.proxyPort)
        nodeText = node.map { "\($0.colo) · " + WARPNode.city($0.colo) } ?? "нет ответа"
        busy = false
    }

    /// Назначает папку уже созданному профилю. Если профиля нет — создаёт с папкой.
    private func save() async {
        if let created {
            let folder = targetFolderForSave()
            if let folder { store.move(created, to: folder) }
            presentation.wrappedValue.dismiss()
            return
        }
        await create(assignFolder: true)
    }

    /// Папка, которую выбрал пользователь: существующая или новая по имени.
    private func targetFolderForSave() -> UUID? {
        if let targetFolder, !createsFolder { return targetFolder }
        guard createsFolder else { return nil }
        let typed = folderName.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.folder(named: typed.isEmpty ? "WARP" : typed)
    }

    private func create(assignFolder: Bool) async {
        busy = true
        error = ""
        status = "регистрирую аккаунт…"
        do {
            let account = try await WARPCreator.register()
            let payload = WARPCreator.payload(account: account, endpoint: endpoint)
            let profile = store.addWARP(payload: payload,
                                        endpoint: endpoint,
                                        folderID: assignFolder ? targetFolderForSave() : nil)
            created = profile
            store.select(profile.id)
            status = "профиль создан · эндпоинт " + endpoint

            // Автоподбор: поднимаем туннель и, если он не работает или узел
            // не тот, что нужен, перебираем следующие адреса.
            status = "проверяю эндпоинт…"
            engine.start(profile: profile, pool: store.profiles,
                         plan: nil, quickPlan: nil, ruleSetPaths: [:])
            await engine.probeActive(profile: profile)
            var ok = engine.bulk.first(where: { $0.id == profile.id })?.result?.ok ?? false
            var node = await WARPNode.fetch(port: engine.proxyPort)
            if ok, let current = node, !WARPNode.isUsable(current.colo) {
                ok = false
            }
            if ok {
                status = "профиль создан · узел "
                    + (node.map { "\($0.colo) · " + WARPNode.city($0.colo) } ?? "—")
                nodeText = node.map { "\($0.colo) · " + WARPNode.city($0.colo) } ?? "—"
            } else {
                if let working = await WARPRotator.shared.findWorking(profile: profile,
                                                                     store: store,
                                                                     engine: engine,
                                                                     plan: nil,
                                                                     quickPlan: nil,
                                                                     ruleSetPaths: [:]) {
                    created = working
                    node = await WARPNode.fetch(port: engine.proxyPort)
                    status = "профиль создан · подобрано " + (working.note ?? "")
                    nodeText = node.map { "\($0.colo) · " + WARPNode.city($0.colo) } ?? "—"
                } else {
                    status = "профиль создан, рабочий эндпоинт не найден"
                }
            }
        } catch {
            self.error = error.localizedDescription
            status = "не получилось"
        }
        busy = false
    }

    private func rotate(_ profile: Profile) async {
        busy = true
        error = ""
        // Ключи берём из текущего профиля: аккаунт уже зарегистрирован, менять его не нужно.
        guard let account = WARPCreator.account(from: profile.payload) else {
            error = "не удалось прочитать ключи профиля"
            busy = false
            return
        }
        endpointIndex = (endpointIndex + 1) % WARPCreator.endpoints.count
        let payload = WARPCreator.payload(account: account, endpoint: endpoint)
        store.updateWARP(profile: profile, payload: payload, endpoint: endpoint)
        status = "эндпоинт сменён на " + endpoint
        busy = false
    }
}
