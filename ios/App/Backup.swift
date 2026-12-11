import Foundation
import SwiftUI

/// Резервная копия: профили, папки, подписки, маршруты и настройки одним файлом.
///
/// Копия хранится как plist внутри JSON — так переживают любые типы (Data, массивы,
/// строки), и файл остаётся текстовым, его можно переслать в мессенджере.
@MainActor
enum Backup {
    static let version = 1

    /// Ключи приложения, которые входят в копию.
    private static func isOurs(_ key: String) -> Bool {
        key.hasPrefix("dev.") || key.hasPrefix("prefs.")
    }

    static func make() -> URL? {
        let defaults = UserDefaults.standard
        var values: [String: Any] = [:]
        for (key, value) in defaults.dictionaryRepresentation() where isOurs(key) {
            // Только plist-типы: UIImage, цвета и прочее в копию не нужны.
            if value is Data || value is String || value is Bool || value is Int
                || value is Double || value is [Any] || value is [String: Any] {
                values[key] = value
            }
        }
        guard !values.isEmpty,
              let plist = try? PropertyListSerialization.data(fromPropertyList: values,
                                                              format: .binary, options: 0)
        else { return nil }

        let root: [String: Any] = [
            "app": "Warden",
            "version": version,
            "date": ISO8601DateFormatter().string(from: Date()),
            "payload": plist.base64EncodedString(),
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: root,
                                                     options: [.prettyPrinted, .sortedKeys]) else {
            return nil
        }
        let stamp = Self.fileStamp.string(from: Date())
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("warden-backup-" + stamp + ".json")
        do {
            try json.write(to: url, options: .atomic)
            return url
        } catch {
            LogStore.shared.append("резервная копия: не записать файл — " + error.localizedDescription)
            return nil
        }
    }

    /// Возвращает число восстановленных ключей.
    @discardableResult
    static func restore(from url: URL) -> Int {
        guard let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let encoded = root["payload"] as? String,
              let plist = Data(base64Encoded: encoded),
              let values = (try? PropertyListSerialization.propertyList(from: plist, options: [], format: nil))
                as? [String: Any]
        else {
            LogStore.shared.append("резервная копия: файл не разобран")
            return 0
        }
        let defaults = UserDefaults.standard
        var restored = 0
        for (key, value) in values where isOurs(key) {
            defaults.set(value, forKey: key)
            restored += 1
        }
        defaults.synchronize()
        LogStore.shared.append("резервная копия: восстановлено ключей — " + String(restored))
        NotificationCenter.default.post(name: .wardenDidRestore, object: nil)
        return restored
    }

    private static let fileStamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return formatter
    }()
}

/// Экран «Резервная копия»: экспорт в файл и импорт из файла.
struct BackupView: View {
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var store: ProfileStore
    @State private var exportItem: ExportFile?
    @State private var importing = false
    @State private var status = ""

    var body: some View {
        List {
            Section {
                Button {
                    if let url = Backup.make() {
                        exportItem = ExportFile(url: url)
                        status = "копия создана"
                    } else {
                        status = "не удалось создать копию"
                    }
                } label: {
                    Label("Экспорт в файл", systemImage: "square.and.arrow.up")
                }
                Button {
                    importing = true
                } label: {
                    Label("Импорт из файла", systemImage: "square.and.arrow.down")
                }
            } header: {
                Text("Копия")
            } footer: {
                Text("В копию входят серверы, папки, подписки, профили маршрутизации и настройки. Импорт заменяет текущие данные.")
            }
            if !status.isEmpty {
                Section {
                    Text(status).font(.footnote).foregroundColor(.secondary)
                }
            }

            Section {
                Button(role: .destructive) {
                    store.removeAll()
                    status = "все серверы удалены"
                } label: {
                    Text("Удалить все серверы")
                }
            } header: {
                Text("Данные")
            } footer: {
                Text("Удаляются серверы, папки и подписки. Профили маршрутизации и настройки остаются.")
            }
        }
        .navigationTitle("Резервная копия")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) { DrawerButton() }
        }
        .sheet(item: $exportItem) { item in
            ShareSheet(items: [item.url])
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json, .data]) { result in
            switch result {
            case .success(let url):
                let needsAccess = url.startAccessingSecurityScopedResource()
                defer { if needsAccess { url.stopAccessingSecurityScopedResource() } }
                let count = Backup.restore(from: url)
                status = count > 0 ? "восстановлено ключей: " + String(count) : "файл не подошёл"
            case .failure(let error):
                status = "импорт не удался: " + error.localizedDescription
            }
        }
    }
}

/// Экран «Приоритет серверов»: порядок переключения при обрыве.
struct PriorityView: View {
    @EnvironmentObject private var store: ProfileStore
    @EnvironmentObject private var prefs: Prefs
    @ObservedObject private var priority = PriorityStore.shared
    @State private var showPicker = false

    private var ordered: [Profile] {
        priority.order.compactMap { id in store.profiles.first { $0.id == id } }
    }

    /// Серверы, которых ещё нет в приоритете.
    private var candidates: [Profile] {
        store.profiles.filter { !priority.contains($0.id) }
    }

    var body: some View {
        List {
            Section {
                if ordered.isEmpty {
                    Text("список пуст — добавьте серверы, по которым переключаться")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                ForEach(ordered) { profile in
                    HStack {
                        Text(profile.name).font(.subheadline)
                        Spacer()
                        Text(profile.kind.title).font(.caption2).foregroundColor(.secondary)
                    }
                }
                .onMove { priority.move(from: $0, to: $1) }
                .onDelete { indexes in
                    for index in indexes { priority.remove(ordered[index].id) }
                }
                Button {
                    showPicker = true
                } label: {
                    Label("Добавить сервер", systemImage: "plus.circle")
                }
                .disabled(candidates.isEmpty)
            } header: {
                Text("Порядок переключения")
            } footer: {
                Text("Зажать и потянуть — поменять порядок. Свайп влево — убрать.")
            }

            Section {
                Stepper(value: $prefs.failoverProbes, in: 3...10) {
                    HStack {
                        Text("Проб сервера за цикл")
                        Spacer()
                        Text(String(prefs.failoverProbes)).foregroundColor(.secondary)
                    }
                }
                Stepper(value: $prefs.failoverInterval, in: 10...300, step: 10) {
                    HStack {
                        Text("Ритм полного цикла")
                        Spacer()
                        Text(String(prefs.failoverInterval) + " с").foregroundColor(.secondary)
                    }
                }
                Stepper(value: $prefs.failoverRecheck, in: 1...60) {
                    HStack {
                        Text("Перепроверять упавшие")
                        Spacer()
                        Text(String(prefs.failoverRecheck) + " мин").foregroundColor(.secondary)
                    }
                }
                Stepper(value: $prefs.failoverNetCheck, in: 1...60) {
                    HStack {
                        Text("Проверять сеть")
                        Spacer()
                        Text(String(prefs.failoverNetCheck) + " мин").foregroundColor(.secondary)
                    }
                }
                Stepper(value: $prefs.offlineBannerMinutes, in: 0...60) {
                    HStack {
                        Text("Сообщать «нет интернета» через")
                        Spacer()
                        Text(prefs.offlineBannerMinutes == 0 ? "никогда" : String(prefs.offlineBannerMinutes) + " мин")
                            .foregroundColor(.secondary)
                    }
                }
            } header: {
                Text("Условия")
            } footer: {
                Text("Раз в цикл: зарубежный доступ, российский, активный сервер. Сервер жив, если ответил хотя бы дважды из проб; мёртв — перебор «Приоритета». Упавшие перепроверяются отдельно: ожил — предложим вернуться, сами не переключаем. Не отвечает ничего — «нет интернета»: молчим, а если пропажа дольше порога (по умолчанию 5 мин; лифт и тоннель не в счёт) — один баннер, затем один при возвращении.")
            }
        }
        .listStyle(.insetGrouped)
        .onChange(of: prefs.failoverProbes) { _ in TunnelSetup.syncFailover(prefs: prefs) }
        .onChange(of: prefs.failoverInterval) { _ in TunnelSetup.syncFailover(prefs: prefs) }
        .onChange(of: prefs.failoverRecheck) { _ in TunnelSetup.syncFailover(prefs: prefs) }
        .onChange(of: prefs.failoverNetCheck) { _ in TunnelSetup.syncFailover(prefs: prefs) }
        .onChange(of: prefs.offlineBannerMinutes) { _ in TunnelSetup.syncFailover(prefs: prefs) }
        .onChange(of: priority.order) { order in TunnelSetup.syncPriority(order: order) }
        .onAppear {
            // Призраки удалённых подписок: на появлении экрана вычищаем их
            // из хранилища, чтобы счётчик «N шт.» и перебор были честными.
            priority.prune(to: Set(store.profiles.map(\.id)))
        }
        .navigationTitle("Приоритет серверов")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) { DrawerButton() }
        }
        .sheet(isPresented: $showPicker) {
            NavigationView {
                List(candidates) { profile in
                    Button {
                        priority.add(profile.id)
                        showPicker = false
                    } label: {
                        HStack {
                            Text(profile.name)
                            Spacer()
                            Text(profile.kind.title).font(.caption2).foregroundColor(.secondary)
                        }
                    }
                }
                .navigationTitle("Добавить в приоритет")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Закрыть") { showPicker = false }
                    }
                }
            }
            .navigationViewStyle(.stack)
        }
    }
}
