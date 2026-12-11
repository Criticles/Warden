import SwiftUI

/// Создание WARP: регистрация аккаунта Cloudflare и профиль AmneziaWG с junk-параметрами.
/// Эндпоинт можно сменить — на этой сети отдельные адреса периодически перестают отвечать.
struct WARPSheet: View {
    @EnvironmentObject private var store: ProfileStore
    @EnvironmentObject private var prefs: Prefs
    @EnvironmentObject private var engine: DevEngine
    @EnvironmentObject private var tunnel: TunnelController
    @EnvironmentObject private var rules: RuleStore
    @Environment(\.presentationMode) private var presentation

    /// Подбор эндпоинта требует остановки системного туннеля: в расширении нельзя
    /// держать два ядра разом (OOM). Запоминаем, на чём был пользователь, чтобы
    /// вернуть его туннель сразу после подбора.
    @State private var wasConnected = false
    @State private var resumeProfile: Profile?

    @State private var busy = false
    @State private var status = "WARP регистрируется в Cloudflare и подключается через AmneziaWG"
    @State private var error = ""
    @State private var endpointIndex = 0
    /// Черновик профиля: аккаунт создан, эндпоинт подобран, но в хранилище
    /// попадает только по «Сохранить» — до этого живёт только в памяти шита.
    @State private var draft: Profile?
    @State private var draftEndpoint = ""
    /// Профиль создан, но рабочий эндпоинт подобрать не удалось: показываем
    /// «Повторить создание» (старый профиль удалим, чтобы не плодить копии).
    @State private var endpointSearchFailed = false
    /// Куда положить профиль: своя папка с именем или существующая.
    /// Имя новой папки — нужно только если пользователь выбрал «Новая папка».
    /// Пустое поле = «По умолчанию»: папка получит имя «WARP».
    @State private var folderName = ""
    @State private var targetFolder: UUID?
    /// Создавать новую папку (иначе профиль ляжет в «Все» или в выбранную).
    @State private var createsFolder = true
    @State private var choosingFolder = false

    private var endpoint: String { WARPCreator.endpoints[endpointIndex] }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "circle.grid.cross")
                            .foregroundColor(Theme.accent)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(draft == nil ? "WARP не создан"
                                 : (endpointSearchFailed ? "WARP не готов" : "WARP готов"))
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

                // Повторное создание — только когда попытка не удалась: кнопка
                // на удачном экране плодила лишние серверы.
                if endpointSearchFailed {
                    Section {
                        Button {
                            Task {
                                draft = nil
                                await create(assignFolder: false)
                            }
                        } label: {
                            HStack {
                                Text("Повторить создание")
                                Spacer()
                                if busy { ProgressView() }
                            }
                        }
                        .disabled(busy)
                    } footer: {
                        Text("Создадим новый аккаунт Cloudflare и заново поищем рабочий адрес.")
                    }
                }
                if draft == nil {
                    Section {
                        // Создаёт черновик аккаунта и сразу ищет рабочий эндпоинт.
                        // В хранилище профиль ляжет только по «Сохранить».
                        Button {
                            Task { await create(assignFolder: false) }
                        } label: {
                            HStack {
                                Text("Создать WARP")
                                Spacer()
                                if busy { ProgressView() }
                            }
                        }
                        .disabled(busy)
                    }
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
                    Button("Отмена") {
                        // Черновик в хранилище не попадал — ядро с ним гасим,
                        // чтобы не остался работать WARP-профиль вне списка.
                        if draft != nil { engine.stop() }
                        presentation.wrappedValue.dismiss()
                    }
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

    /// Профиль появляется в списке только здесь: черновик с рабочим эндпоинтом
    /// кладём в выбранную папку и делаем активным.
    private func save() async {
        if let draft {
            let folder = targetFolderForSave()
            store.addWARP(payload: draft.payload,
                          endpoint: draftEndpoint,
                          folderID: folder)
            engine.stop()
            presentation.wrappedValue.dismiss()
            return
        }
        await create(assignFolder: false)
        // После удачного создания сразу сохраняем: пользователь уже нажал «Сохранить».
        if draft != nil { await save() }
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
        endpointSearchFailed = false
        // Останавливаем системный туннель на время подбора и запоминаем, на чём
        // был пользователь: после подбора вернём его на тот же сервер.
        wasConnected = tunnel.isConnected
        resumeProfile = store.selected
        if wasConnected {
            status = "гашу активный туннель на время подбора…"
            await tunnel.stopForProbe()
        }
        status = "регистрирую аккаунт…"
        do {
            let account = try await WARPCreator.register()
            let startIndex = endpointIndex
            var workingEndpoint: String?
            var probeProfile: Profile?

            // Перебираем весь список адресов: раньше брали только 4 из 8,
            // и живой адрес в «хвосте» списка оставался непроверенным.
            for step in 0..<WARPCreator.endpoints.count {
                let candidate = WARPCreator.endpoints[(startIndex + step) % WARPCreator.endpoints.count]
                status = "проверяю эндпоинт " + candidate + "…"
                let payload = WARPCreator.payload(account: account, endpoint: candidate)
                var candidateProfile = Profile(name: "WARP · Cloudflare",
                                               kind: .amneziawg,
                                               payload: payload,
                                               note: "эндпоинт " + candidate,
                                               badge: "WARP")
                engine.start(profile: candidateProfile, pool: store.profiles,
                             plan: nil, quickPlan: nil, ruleSetPaths: [:])
                guard engine.running else { continue }
                await engine.probeActive(profile: candidateProfile)
                let ok = engine.bulk.first(where: { $0.id == candidateProfile.id })?.result?.ok ?? false
                if ok {
                    workingEndpoint = candidate
                    probeProfile = candidateProfile
                    break
                }
            }

            if let workingEndpoint, let probeProfile {
                draft = probeProfile
                draftEndpoint = workingEndpoint
                endpointSearchFailed = false
                // Эндпоинт в статусе: при разборах журнала сразу видно, какой
                // адрес проверять. Не секрет — адрес и так лежит в профиле.
                status = "профиль создан · эндпоинт " + workingEndpoint
            } else {
                endpointSearchFailed = true
                status = "аккаунт создан, рабочий эндпоинт не найден"
            }
            _ = assignFolder
        } catch {
            self.error = error.localizedDescription
            status = "не получилось"
        }
        await restoreTunnel()
        busy = false
    }

    /// Возвращает VPN на сервер, который был активен до подбора эндпоинта.
    private func restoreTunnel() async {
        guard wasConnected, let resumeProfile else { return }
        wasConnected = false
        guard let config = TunnelSetup.prepare(selected: resumeProfile, store: store,
                                               rules: rules, prefs: prefs) else { return }
        status = "возвращаю VPN на «" + resumeProfile.name + "»…"
        await tunnel.toggle(config: config)
    }
}
