import SwiftUI

/// «Изм»: папки серверов и подписки. Здесь же переименование уже созданных папок —
/// даже если папка создана вручную и подписки в ней нет.
struct SubscriptionEditorView: View {
    @EnvironmentObject private var store: ProfileStore
    @EnvironmentObject private var router: AppRouter
    @Environment(\.presentationMode) private var presentation
    /// Открыт из бокового меню как отдельное окно: тогда слева кнопка шторки,
    /// а «галочка» возвращает к серверам, а не закрывает лист.
    var inDrawer: Bool = false

    @State private var addURL = ""
    @State private var addName = ""
    /// Куда класть серверы: новая папка или уже существующая.
    @State private var addToExisting = false
    @State private var addTargetFolder: UUID?
    @State private var choosingFolder = false
    /// Явно выбрана «Новая папка» — поле имени показываем даже без ссылки.
    @State private var customFolder = false
    /// Один лист на экран: iOS 15 держит только последний `.sheet` из цепочки.
    private enum Sheet: Identifiable {
        case add
        case settings(Folder)
        case scanner

        var id: String {
            switch self {
            case .add: return "add"
            case .settings(let folder): return "settings-\(folder.id.uuidString)"
            case .scanner: return "scanner"
            }
        }
    }

    @State private var sheet: Sheet?

    var body: some View {
        NavigationView {
            content
        }
        .navigationViewStyle(.stack)
        .sheet(item: $sheet) { item in
            switch item {
            case .add:
                addSheet
            case .settings(let folder):
                SubscriptionSettingsView(folderID: folder.id)
            case .scanner:
                NavigationView {
                    QRScannerView { code in
                        sheet = nil
                        addURL = code
                    }
                }
                .navigationViewStyle(.stack)
            }
        }
    }

    private var content: some View {
        List {
            Section {
                if store.folders.isEmpty {
                    Text("папок нет — нажмите + или добавьте подписку")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                ForEach(store.folders) { folder in
                    Button {
                        sheet = .settings(folder)
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(folder.name)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundColor(.primary)
                                Text(subtitle(for: folder))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    // Долгое нажатие — и папку можно тащить вверх или вниз.
                    .moveDisabled(false)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            store.deleteFolder(folder.id)
                        } label: {
                            Label("Удалить", systemImage: "trash")
                        }
                    }
                }
                .onMove { source, destination in
                    store.moveFolder(from: source, to: destination)
                }
            } footer: {
                Text("Нажатие — имя папки и настройки подписки. Зажать и потянуть — поменять порядок. Свайп влево — удалить папку вместе с её серверами.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text("Папки и подписки").font(.headline)
            }
            ToolbarItem(placement: .navigationBarLeading) {
                if inDrawer {
                    DrawerButton()
                } else {
                    Button {
                        presentation.wrappedValue.dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    sheet = .add
                } label: {
                    Image(systemName: "plus")
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    if inDrawer {
                        router.sidePage = nil
                    } else {
                        presentation.wrappedValue.dismiss()
                    }
                } label: {
                    Image(systemName: "checkmark")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(Theme.accent)
                }
            }
        }
    }

    private func subtitle(for folder: Folder) -> String {
        let servers = String(store.count(in: folder.id)) + " серверов"
        guard let subscription = store.subscription(in: folder.id) else {
            return servers + " · папка без подписки"
        }
        var parts = [servers, subscription.autoUpdate ? "автообновление" : "подписка"]
        if subscription.url.isEmpty { parts = [servers] }
        return parts.joined(separator: " · ")
    }

    private var addSheet: some View {
        NavigationView {
            Form {
                // 1. Ссылка.
                Section {
                    TextField("https://…/sub/<токен>", text: $addURL)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .keyboardType(.URL)
                } header: {
                    Text("Ссылка на подписку")
                }

                // 3. Куда добавить — кнопка с тем же диалогом, что «Куда направить».
                Section {
                    // Поле только для новой папки.
                    if !addToExisting {
                        TextField(defaultFolderName, text: $addName)
                    }
                    Button {
                        withAnimation(.easeOut(duration: 0.15)) { choosingFolder = true }
                    } label: {
                        HStack {
                            Text("Или выбрать существующую")
                                .foregroundColor(.primary)
                            Spacer()
                            if addToExisting {
                                Text(store.folderName(addTargetFolder))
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
                } footer: {
                    Text(addToExisting
                         ? "Серверы добавятся в выбранную папку рядом с теми, что там уже есть."
                         : "По умолчанию — новая папка с именем выше. Кнопка открывает выбор папки.")
                }

                // 4. Импорт.
                Section {
                    Button {
                        let text = (UIPasteboard.general.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty { addURL = text }
                    } label: {
                        Label("Взять из буфера обмена", systemImage: "doc.on.clipboard")
                    }
                    Button {
                        // Второй лист поверх первого iOS 15 не открывает: закрываем и ждём.
                        sheet = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { sheet = .scanner }
                    } label: {
                        Label("Сканировать QR", systemImage: "qrcode.viewfinder")
                    }
                } header: {
                    Text("Импорт")
                } footer: {
                    Text("QR подписки или сервера — то же, что ссылка в поле выше.")
                }
            }
            .navigationTitle("Новая подписка")
            .navigationBarTitleDisplayMode(.inline)
            .overlay(
                Group {
                    if choosingFolder {
                        FolderChoiceSheet(
                            title: "Куда добавить",
                            defaultTitle: "По умолчанию",
                            defaultDetail: defaultFolderName,
                            clearTitle: addToExisting ? "Отменить выбор" : nil,
                            options: store.folders.map { folder in
                                FolderChoiceSheet.Option(id: folder.id,
                                                         title: folder.name,
                                                         detail: String(store.count(in: folder.id)),
                                                         isDefault: false)
                            },
                            onDefault: {
                                addToExisting = false
                                customFolder = false
                                addName = ""
                                withAnimation(.easeOut(duration: 0.15)) { choosingFolder = false }
                            },
                            onPick: { option in
                                addToExisting = true
                                addTargetFolder = option.id
                                withAnimation(.easeOut(duration: 0.15)) { choosingFolder = false }
                            },
                            onNew: {
                                addToExisting = false
                                customFolder = true
                                addName = ""
                                withAnimation(.easeOut(duration: 0.15)) { choosingFolder = false }
                            },
                            onClear: {
                                addToExisting = false
                                customFolder = true
                                withAnimation(.easeOut(duration: 0.15)) { choosingFolder = false }
                            },
                            onCancel: { withAnimation(.easeOut(duration: 0.15)) { choosingFolder = false } }
                        )
                    }
                }
            )
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { sheet = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Добавить") {
                        let url = addURL.trimmingCharacters(in: .whitespacesAndNewlines)
                        let typed = addName.trimmingCharacters(in: .whitespacesAndNewlines)
                        // «В существующую» — кладём в выбранную папку; иначе создаём новую.
                        let target: UUID
                        if addToExisting, let chosen = addTargetFolder {
                            target = chosen
                        } else {
                            target = store.addFolder(name: typed.isEmpty ? defaultFolderName : typed).id
                        }
                        sheet = nil
                        Task { await store.importFromURL(url, folderID: target) }
                        addURL = ""
                        addName = ""
                        addToExisting = false
                    }
                    .disabled(addURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    /// Имя папки, которое подставится, если ничего не менять.
    private var defaultFolderName: String {
        ProfileStore.folderName(for: addURL)
    }
}

/// Настройки папки: имя (правится здесь), подписка внутри — автообновление, ссылка, QR, удаление.
struct SubscriptionSettingsView: View {
    @EnvironmentObject private var store: ProfileStore
    @Environment(\.presentationMode) private var presentation

    let folderID: UUID

    @State private var name = ""
    @State private var autoUpdate = true
    @State private var hours = 12
    @State private var loaded = false
    @State private var showQR = false
    /// Панель выбора общего входа (цепочки) для серверов папки.
    @State private var choosingChain = false

    private var folder: Folder? {
        store.folder(folderID)
    }

    /// Имя выбранного входа или «Без цепочки».
    private var chainTitle: String {
        guard let id = chainEntryID,
              let profile = store.profiles.first(where: { $0.id == id }) else { return "Без цепочки" }
        return profile.name
    }

    private var chainEntryID: UUID? {
        store.folders.first(where: { $0.id == folderID })?.chainEntryID
    }

    private var subscription: Subscription? {
        store.subscription(in: folderID)
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("Имя папки", text: $name)
                        .autocapitalization(.none)
                    if let subscription {
                        Toggle("Автообновление", isOn: $autoUpdate)
                        if autoUpdate {
                            Stepper("Каждые " + String(hours) + " ч", value: $hours, in: 1...72)
                        }
                        HStack {
                            Text("Серверов")
                            Spacer()
                            Text(String(store.count(in: folderID)))
                                .foregroundColor(.secondary)
                        }
                        if subscription.updated != nil {
                            HStack {
                                Text("Обновлено")
                                Spacer()
                                Text(Self.formatter.string(from: subscription.updated ?? Date()))
                                    .foregroundColor(.secondary)
                            }
                        }
                    } else {
                        Text("Папка без подписки: серверы можно добавить в неё при импорте.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("Папка")
                } footer: {
                    Text("Переименование меняет только подпись: серверы остаются в этой папке. Одинаковые имена разрешены.")
                }

                if let current = subscription {
                    Section {
                        Button {
                            UIPasteboard.general.string = current.url
                        } label: {
                            Label("Скопировать ссылку", systemImage: "doc.on.doc")
                        }
                        Button {
                            UIPasteboard.general.string = Self.deepLink(current.url)
                        } label: {
                            Label("Скопировать для Throne", systemImage: "link.badge.plus")
                        }
                        Button {
                            showQR = true
                        } label: {
                            Label("Показать QR", systemImage: "qrcode")
                        }
                        Button {
                            Task { await store.refresh(current) }
                        } label: {
                            Label("Обновить сейчас", systemImage: "arrow.clockwise")
                        }
                    } header: {
                        Text("Подписка")
                    }
                }

                Section {
                    Button {
                        withAnimation(.easeOut(duration: 0.15)) { choosingChain = true }
                    } label: {
                        HStack {
                            Text("Цепочка")
                                .foregroundColor(.primary)
                            Spacer()
                            Text(chainTitle)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } header: {
                    Text("Цепочка для всех серверов папки")
                } footer: {
                    Text(chainEntryID == nil
                         ? "Все серверы этой папки ходят напрямую. Выбери вход — и они пойдут через него."
                         : "Все серверы папки идут через выбранный вход: клиент → вход → сервер → сайт.")
                }

                Section {
                    Button(role: .destructive) {
                        if let current = subscription {
                            store.remove(current)
                        } else {
                            store.deleteFolder(folderID)
                        }
                        presentation.wrappedValue.dismiss()
                    } label: {
                        Label(subscription == nil ? "Удалить папку" : "Удалить подписку и папку",
                              systemImage: "trash")
                    }
                }
            }
            .overlay(
                Group {
                    if choosingChain {
                        PillChoiceSheet(
                            title: "Через кого идти",
                            items: [PillChoiceSheet.Item(id: "none",
                                                         title: "Без цепочки",
                                                         detail: nil,
                                                         accent: true)]
                                + store.profiles
                                    .filter { $0.kind != .chain }
                                    .map { profile in
                                        PillChoiceSheet.Item(id: profile.id.uuidString,
                                                             title: profile.name,
                                                             detail: profile.badge ?? profile.kind.title,
                                                             accent: profile.id == chainEntryID)
                                    },
                            extraTitle: nil,
                            onPick: { item in
                                if item.id == "none" {
                                    store.setChainEntry(nil, forFolder: folderID)
                                } else if let id = UUID(uuidString: item.id) {
                                    store.setChainEntry(id, forFolder: folderID)
                                }
                                withAnimation(.easeOut(duration: 0.15)) { choosingChain = false }
                            },
                            onExtra: {},
                            onCancel: { withAnimation(.easeOut(duration: 0.15)) { choosingChain = false } }
                        )
                    }
                }
            )
            .navigationTitle(folder?.name ?? "Папка")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { presentation.wrappedValue.dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        save()
                    } label: {
                        Image(systemName: "checkmark")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundColor(Theme.accent)
                    }
                }
            }
            .sheet(isPresented: $showQR) {
                if let current = subscription {
                    QRCodeSheet(title: "QR подписки", text: current.url)
                }
            }
            .onAppear {
                guard !loaded else { return }
                loaded = true
                name = folder?.name ?? ""
                autoUpdate = subscription?.autoUpdate ?? true
                hours = subscription?.intervalHours ?? 12
            }
        }
        .navigationViewStyle(.stack)
    }

    private func save() {
        store.renameFolder(folderID, to: name)
        if let current = subscription {
            store.setAutoUpdate(autoUpdate, intervalHours: hours, for: current)
        }
        presentation.wrappedValue.dismiss()
    }

    private static func deepLink(_ link: String) -> String {
        let encoded = link.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? link
        return "throne://import?url=" + encoded
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM.yyyy HH:mm"
        return formatter
    }()
}
