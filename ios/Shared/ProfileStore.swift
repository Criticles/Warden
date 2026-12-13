import Foundation

/// Профили в dev-режиме: импорт из текста/по URL, выбор активного, сохранение между запусками.
///
/// Хранятся в UserDefaults приложения. Внутри — ключи и пароли из подписки,
/// поэтому по умолчанию это только локальное хранилище на устройстве.
@MainActor
final class ProfileStore: ObservableObject {
    @Published private(set) var profiles: [Profile] = []
    @Published private(set) var selectedID: UUID?
    @Published private(set) var status: String = ""
    @Published private(set) var loading = false
    /// Полный журнал импорта: запрос → ответ панели → что распознали → что приняли/отбросили.
    @Published private(set) var importLog: String = ""
    /// Подписки — источник серверов: каждая помнит свою папку.
    @Published private(set) var subscriptions: [Subscription] = []
    /// Ключи серверов, которые пришли в текущем импорте: по ним в конце обновления
    /// удаляются серверы, которых панель больше не отдаёт.
    private var importedKeys: Set<String> = []
    private var importingFolder: UUID?
    private var pruningSubscription = false
    private var markingSubscription = false
    /// Папки серверов. Имена могут повторяться — различаем по `id`.
    @Published private(set) var folders: [Folder] = []

    private let profilesKey = "dev.profiles"
    private let selectedKey = "dev.selectedProfile"
    private let subscriptionsKey = "dev.subscriptions"
    private let foldersKey = "dev.folders"
    private let kindsKey = "dev.allowedKinds"

    /// Профили, добавленные ссылкой из буфера, живут в этой папке.
    static let manualFolder = "Вручную"

    /// Какие протоколы принимать при импорте. Настройка пользователя: по умолчанию все.
    @Published var allowedKinds: Set<ProfileKind> {
        didSet { defaults.set(allowedKinds.map { $0.rawValue }, forKey: kindsKey) }
    }
    private let defaults = UserDefaults.standard

    init() {
        let stored = UserDefaults.standard.stringArray(forKey: "dev.allowedKinds") ?? []
        let kinds = stored.compactMap { ProfileKind(rawValue: $0) }
        // Список уже сохранён у тех, кто когда-то трогал настройку: без объединения
        // новые протоколы (VMess/Trojan/SS/TUIC) у них молча не импортировались бы.
        // Обрезаем по импортируемым: цепочек и Turnable из подписки не бывает, а в счётчике
        // настроек они давали «15 из 12» вместо двенадцати протоколов.
        allowedKinds = kinds.isEmpty
            ? Set(ProfileKind.importable)
            : Set(kinds).union([.vmess, .trojan, .shadowsocks, .tuic, .masterdns])
                .intersection(Set(ProfileKind.importable))
        load()
        // Импорт резервной копии подменяет данные в UserDefaults — перечитываем их.
        NotificationCenter.default.addObserver(forName: .wardenDidRestore, object: nil,
                                               queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reloadFromBackup() }
        }
    }

    var selected: Profile? {
        guard let selectedID else { return nil }
        return profiles.first { $0.id == selectedID }
    }

    /// Папка для ручных серверов: одна на всё приложение.
    ///
    /// Больше такой папки не создаём: при добавлении серверов пользователь сам выбирает —
    /// новая папка (по имени подписки) или существующая. Геттер оставлен для старых данных.

    /// Куда класть при импорте, если пользователь ничего не выбрал: последняя использованная
    /// папка, иначе первая. Не «Вручную» — такой папки в списке быть не должно.
    var lastFolderID: UUID? {
        if let raw = defaults.string(forKey: "dev.lastFolder"),
           let id = UUID(uuidString: raw),
           folders.contains(where: { $0.id == id }) {
            return id
        }
        return folders.first?.id
    }

    func rememberFolder(_ id: UUID) {
        defaults.set(id.uuidString, forKey: "dev.lastFolder")
    }

    func folder(_ id: UUID?) -> Folder? {
        guard let id else { return nil }
        return folders.first { $0.id == id }
    }

    func folderName(_ id: UUID?) -> String {
        folder(id)?.name ?? "Все"
    }

    /// Подпись папки подписки: имя папки, иначе — старое имя подписки.
    func folderName(for subscription: Subscription) -> String {
        folder(subscription.folderID)?.name ?? subscription.name
    }

    /// Новая папка. Имя не обязано быть уникальным: две папки «criticles» — это норма.
    func addFolder(name: String) -> Folder {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = Folder(name: trimmed.isEmpty ? "Папка" : trimmed)
        folders.append(folder)
        saveFolders()
        return folder
    }

    /// Переименование папки: серверы и подписка остаются на месте, меняется подпись.
    /// Порядок папок: его держит не только «Изм.», но и экран серверов — папки
    /// показываются в этом же порядке.
    func moveFolder(from source: IndexSet, to destination: Int) {
        folders.move(fromOffsets: source, toOffset: destination)
        saveFolders()
    }

    func renameFolder(_ id: UUID, to newName: String) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = folders.firstIndex(where: { $0.id == id }),
              folders[index].name != name
        else { return }
        folders[index].name = name
        saveFolders()
        status = "папка переименована: " + name
    }

    /// Удаление папки вместе с её серверами и подпиской.
    func deleteFolder(_ id: UUID) {
        profiles.removeAll { $0.folderID == id }
        for subscription in subscriptions where subscription.folderID == id {
            SubscriptionAlerts.cancel(subscription)
        }
        subscriptions.removeAll { $0.folderID == id }
        folders.removeAll { $0.id == id }
        if let selectedID, !profiles.contains(where: { $0.id == selectedID }) {
            self.selectedID = profiles.first?.id
        }
        save()
        status = "папка удалена"
    }

    func count(in folderID: UUID?) -> Int {
        profiles(in: folderID).count
    }

    func profiles(in folderID: UUID?) -> [Profile] {
        guard let folderID else { return profiles }
        return profiles.filter { $0.folderID == folderID }
    }

    func subscription(in folderID: UUID) -> Subscription? {
        subscriptions.first { $0.folderID == folderID }
    }

    func toggleFavorite(_ profile: Profile) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        profiles[index].favorite.toggle()
        save()
    }

    /// Своё имя сервера: панель при обновлении подписки его не перезапишет,
    /// потому что при импорте совпадение ищется по ссылке, а не по названию.
    func setTitle(_ title: String, for profile: Profile) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        profiles[index].name = trimmed
        save()
    }

    func setNote(_ text: String, for profile: Profile) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        profiles[index].userNote = trimmed.isEmpty ? nil : trimmed
        save()
    }

    /// Перенос сервера в другую папку.
    func move(_ profile: Profile, to folderID: UUID) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        profiles[index].folderID = folderID
        save()
    }

    /// Автообновление подписок: по таймеру из настроек подписки.
    /// Вызывается при запуске и пока приложение открыто — фоновых задач iOS не даёт.
    func autoUpdateIfNeeded() async {
        guard !loading else { return }
        let now = Date()
        for subscription in subscriptions where subscription.autoUpdate {
            if let updated = subscription.updated {
                let interval = TimeInterval(max(subscription.intervalHours, 1) * 3600)
                if now.timeIntervalSince(updated) < interval { continue }
            }
            await refresh(subscription)
        }
    }

    func setAutoUpdate(_ enabled: Bool, intervalHours: Int, for subscription: Subscription) {
        guard let index = subscriptions.firstIndex(where: { $0.id == subscription.id }) else { return }
        subscriptions[index].autoUpdate = enabled
        subscriptions[index].intervalHours = max(1, intervalHours)
        save()
    }

    /// Переименовать подписку — это же имя папки, куда пришли её серверы.
    func rename(_ subscription: Subscription, to newName: String) {
        if let folderID = subscription.folderID {
            renameFolder(folderID, to: newName)
            return
        }
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty,
              let index = subscriptions.firstIndex(where: { $0.id == subscription.id })
        else { return }
        subscriptions[index].name = name
        save()
    }

    func delete(_ profile: Profile) {
        profiles.removeAll { $0.id == profile.id }
        if selectedID == profile.id { selectedID = profiles.first?.id }
        save()
        status = "удалён: \(profile.name)"
    }

    /// Обновить одну подписку по её ссылке — в ту же папку.
    func refresh(_ subscription: Subscription) async {
        // Папку могли удалить, а запись подписки осталась: обновление иначе создаст папку
        // заново и «вернёт» подписку, которую пользователь удалили.
        guard let folderID = subscription.folderID, folder(folderID) != nil else {
            // Напоминание об окончании тоже снимаем — иначе призрак удалённой
            // подписки выстрелит в Центр уведомлений через несколько дней.
            SubscriptionAlerts.cancel(subscription)
            subscriptions.removeAll { $0.id == subscription.id }
            save()
            status = "подписка без папки убрана"
            return
        }
        await importFromURL(subscription.url, folderID: folderID,
                            prune: true, fromSubscription: true)
    }

    /// Цепочка: сохраняем список звеньев и кладём результат в папку.
    /// Если папки нет — создаём её с тем же именем, что у цепочки.
    @discardableResult
    func addChain(name: String, links: [[String: String]], folderID: UUID?) -> Profile? {
        guard links.count >= 2 else {
            status = "в цепочке нужно хотя бы два звена"
            return nil
        }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let payloadRoot: [String: Any] = ["links": links]
        guard let data = try? JSONSerialization.data(withJSONObject: payloadRoot, options: [.sortedKeys]),
              let payload = String(data: data, encoding: .utf8)
        else { return nil }

        var target = folderID
        if target == nil { target = addFolder(name: title.isEmpty ? "Цепочка" : title).id }
        guard let folderID = target else { return nil }

        var profile = Profile(name: title.isEmpty ? "Цепочка" : title,
                              kind: .chain,
                              payload: payload,
                              note: nil,
                              badge: "Цепочка · " + String(links.count))
        profile.folderID = folderID
        profiles.append(profile)
        if selectedID == nil { selectedID = profile.id }
        save()
        status = "цепочка создана: " + profile.name
        return profile
    }

    /// Общая цепочка папки: вход для всех её серверов. `nil` — без цепочки.
    func setChainEntry(_ entryID: UUID?, forFolder folderID: UUID) {
        guard let index = folders.firstIndex(where: { $0.id == folderID }) else { return }
        folders[index].chainEntryID = entryID
        save()
        status = entryID == nil ? "цепочка папки убрана" : "цепочка папки: " + folderNameForEntry(entryID)
    }

    private func folderNameForEntry(_ id: UUID?) -> String {
        guard let id, let profile = profiles.first(where: { $0.id == id }) else { return "—" }
        return profile.name
    }

    /// Карта «сервер → вход» для сборки конфига: у каждого профиля из папки
    /// с цепочкой появляется detour на выбранный вход.
    func chainEntries() -> [UUID: UUID] {
        var map: [UUID: UUID] = [:]
        for folder in folders {
            guard let entry = folder.chainEntryID else { continue }
            for profile in profiles where profile.folderID == folder.id && profile.id != entry {
                map[profile.id] = entry
            }
        }
        return map
    }

    /// Папка по имени: существующая, а если её нет — новая. Чтобы «WARP» и «Цепочка»
    /// не появлялись в списке по два раза при каждом создании.
    func folder(named name: String) -> UUID {
        if let existing = folders.first(where: { $0.name == name }) { return existing.id }
        return addFolder(name: name).id
    }

    /// Копия сервера в другой папке: payload тот же, запись своя — можно задать
    /// ей другие атрибуты в маршрутизации.
    @discardableResult
    func copy(_ profile: Profile, to folderID: UUID) -> Profile {
        var copy = Profile(name: profile.name,
                           kind: profile.kind,
                           payload: profile.payload,
                           note: profile.note,
                           badge: profile.badge)
        copy.folderID = folderID
        profiles.append(copy)
        save()
        status = "скопировано в «" + folderName(folderID) + "»"
        return copy
    }

    /// WARP как обычный профиль AmneziaWG: его видно в списке, можно выбрать и пинговать.
    @discardableResult
    func addWARP(payload: String, endpoint: String, folderID: UUID?, folderName: String? = nil) -> Profile {
        var target = folderID
        if target == nil, let folderName { target = folder(named: folderName) }
        var profile = Profile(name: "WARP · Cloudflare",
                              kind: .amneziawg,
                              payload: payload,
                              note: "эндпоинт " + endpoint,
                              badge: "WARP")
        profile.folderID = target
        profiles.append(profile)
        selectedID = profile.id
        save()
        status = "WARP готов: " + endpoint
        return profile
    }

    /// Смена эндпоинта у существующего WARP-профиля.
    func updateWARP(profile: Profile, payload: String, endpoint: String) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        profiles[index].payload = payload
        profiles[index].note = "эндпоинт " + endpoint
        save()
        status = "эндпоинт WARP: " + endpoint
    }

    /// Удалить подписку вместе с её папкой и серверами.
    func remove(_ subscription: Subscription) {
        SubscriptionAlerts.cancel(subscription)
        if let folderID = subscription.folderID {
            profiles.removeAll { $0.folderID == folderID }
            folders.removeAll { $0.id == folderID }
        } else {
            profiles.removeAll { $0.group == subscription.name }
        }
        subscriptions.removeAll { $0.id == subscription.id }
        if let selectedID, !profiles.contains(where: { $0.id == selectedID }) {
            self.selectedID = profiles.first?.id
        }
        save()
        status = "подписка удалена: \(subscription.name)"
    }

    /// Имя подписки из ответа панели: заголовок `profile-title` (иногда с префиксом `base64:`),
    /// иначе `Content-Disposition: filename*=UTF-8''…`.
    static func profileTitle(from response: HTTPURLResponse?) -> String? {
        guard let response else { return nil }
        var candidates: [String] = []
        if let title = response.value(forHTTPHeaderField: "profile-title") { candidates.append(title) }
        if let disposition = response.value(forHTTPHeaderField: "Content-Disposition"),
           let range = disposition.range(of: "filename=") {
            candidates.append(String(disposition[range.upperBound...]))
        }
        for raw in candidates {
            var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            text = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if text.lowercased().hasPrefix("base64:") {
                let encoded = String(text.dropFirst("base64:".count))
                if let data = Data(base64Encoded: encoded),
                   let decoded = String(data: data, encoding: .utf8) {
                    text = decoded
                }
            }
            if let decoded = text.removingPercentEncoding { text = decoded }
            // `UTF-8''имя` из filename*= — префикс кодировки служебный.
            if text.hasPrefix("UTF-8''") { text = String(text.dropFirst("UTF-8''".count)) }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        }
        return nil
    }

    /// Имя папки по ссылке подписки: первый сегмент хоста — так же, как зовёт её панель.
    ///
    /// Ссылка из буфера часто приходит с переводом строки или пробелом, и `URL(string:)`
    /// на такой строке возвращает nil — тогда папка называлась просто «Подписка».
    static func folderName(for url: String) -> String {
        let line = url.split(whereSeparator: { $0.isNewline }).first.map(String.init) ?? url
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        var host = URL(string: trimmed)?.host ?? ""
        if host.isEmpty, let range = trimmed.range(of: "://") {
            let rest = trimmed[range.upperBound...]
            let authority = rest.split(whereSeparator: { $0 == "/" || $0 == "?" || $0 == "#" })
                .first.map(String.init) ?? ""
            host = authority.split(separator: "@").last.map(String.init) ?? authority
            if let colon = host.firstIndex(of: ":") { host = String(host[host.startIndex..<colon]) }
        }
        host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return "Подписка" }
        let first = host.split(separator: ".").first.map(String.init) ?? host
        return first.isEmpty ? host : first
    }

    func select(_ id: UUID) {
        selectedID = id
        defaults.set(id.uuidString, forKey: selectedKey)
    }

    @discardableResult
    func importFromText(_ text: String, folderID: UUID? = nil) -> Int {
        let parsed = ProfileParser.parse(text: text)
        guard !parsed.isEmpty else {
            status = "в тексте не нашлось поддерживаемых профилей"
            return 0
        }
        // Папку больше не создаём сами: её выбирает пользователь при добавлении.
        // Без выбора кладём в текущую, а если папок нет вовсе — создаём одну под этот импорт.
        let target = folderID ?? lastFolderID ?? addFolder(name: "Серверы").id
        let added = merge(parsed, folderID: target)
        status = "добавлено профилей: \(added) (всего \(profiles.count))"
        return added
    }

    /// Одно поле ввода на всё: http(s) — подписка, иначе — одна или несколько share-ссылок.
    func importAny(_ input: String, folderID: UUID? = nil) async {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            await importFromURL(trimmed, folderID: folderID)
        } else {
            importFromText(trimmed, folderID: folderID)
        }
    }

    /// Импорт подписки. `folderID` — куда положить серверы; nil — создать папку по имени хоста.
    /// `prune` — удалить серверы, которых панель больше не отдаёт (обновление подписки).
    /// `fromSubscription` — пометить принятые серверы как пришедшие из подписки.
    func importFromURL(_ raw: String, folderID: UUID?, prune: Bool = false,
                       fromSubscription: Bool = true) async {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme,
              scheme == "http" || scheme == "https"
        else {
            status = "нужен http(s)-адрес подписки"
            return
        }
        loading = true
        defer { loading = false }

        importLog = ""
        importedKeys = []
        importingFolder = folderID
        pruningSubscription = prune
        markingSubscription = fromSubscription
        var userinfo: String?
        var folderTitle: String?
        let target = self.folder(folderID) ?? addFolder(name: Self.folderName(for: trimmed))
        log("импорт подписки: \(trimmed)")
        log("    папка: \(target.name)")

        var added = 0
        var problems: [String] = []

        do {
            // Один запрос с основным UA. Повтор клиентом v2rayNG убран: лишний
            // round-trip в редком случае, а HTML-ответ видно в журнале сразу.
            let first = try await fetch(url, userAgent: Self.primaryUserAgent)
            let list = first.text
            userinfo = first.response?.value(forHTTPHeaderField: "subscription-userinfo")
            // Панель сама называет подписку заголовком `profile-title` — это настоящее имя,
            // а не «первый сегмент хоста».
            folderTitle = Self.profileTitle(from: first.response)
            if list.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") {
                problems.append("вместо подписки пришёл HTML")
            } else {
                log("  формат: \(ProfileParser.describe(list))")
                added += importParsed(ProfileParser.parse(text: list), folderID: target.id)
            }
        } catch {
            problems.append("список: \(Self.describe(error))")
        }

        // Пользовательский User-Agent из настроек; пусто — как настольный Throne.
        // Некоторые панели отдают разный набор серверов в зависимости от клиента.

        // Панель ориентируется на User-Agent. Десктопный Throne шлёт «Throne/<версия>»,
        // поэтому пробуем его UA первым: с ним выдача совпадает с тем, что видно в Throne на ПК
        // (в частности, там появляется Mieru).
        for userAgent in Self.userAgents {
            do {
                let configText = try await fetch(url, userAgent: userAgent).text
                guard configText.contains("\"outbounds\"") else { continue }
                log("  формат: \(ProfileParser.describe(configText))")
                added += importParsed(ProfileParser.parse(text: configText), folderID: target.id)
                break
            } catch {
                problems.append("конфиг (\(userAgent)): \(Self.describe(error))")
            }
        }


        // Дополнительные User-Agent: иногда панель отдаёт «своему» клиенту лишние
        // серверы (например, AmneziaWG — только клиенту WireTurn). Каждый UA — ещё один запрос.
        for userAgent in Self.extraUserAgents {
            do {
                let extra = try await fetch(url, userAgent: userAgent).text
                if extra.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") { continue }
                log("  формат (" + userAgent + "): " + ProfileParser.describe(extra))
                added += importParsed(ProfileParser.parse(text: extra), folderID: target.id)
            } catch {
                problems.append(userAgent + ": " + Self.describe(error))
            }
        }

        // Всё, кроме транспорта, берём с UA Throne — как настольный клиент.
        // Отдельный запрос клиента WireTurn остался только для Turnable/WireTurn:
        // там панель отдаёт формат, которого больше никому не даёт.

        log("  -- Turnable: сначала wireturn (с WARP-обвязкой), затем turnable как дополнение")

        // Turnable-узлы есть ТОЛЬКО в отдельных форматах: ни в xray-списке, ни в Clash,
        // ни в sing-box их не бывает (проверено: 2 / 4 / 4 узла против 6 здесь).
        // `wireturn` — профили Throne с WARP-обвязкой, `turnable` — их «сырые» конфиги;
        // без WARP-аккаунта панель отвечает на wireturn 422, тогда берём второй формат.
        // Движка Turnable в сборке нет, но ключи обязаны быть в списке — с пометкой.
        // Запрос делаем только если протокол включён в настройках: выключенный
        // тумблер = не искать вообще, а не «найти и выбросить фильтром».
        if allowedKinds.contains(.wireturn) || allowedKinds.contains(.turnable) {
        for format in ["wireturn"] {
            guard let turnableURL = Self.withQuery(url, [("format", format)]) else { continue }
            do {
                // Формат Turnable панель отдаёт клиенту WireTurn — тем же UA, что шлёт
                // приложение WireTurn для Android: `WireTurn/<версия>`.
                let text = try await fetch(turnableURL, userAgent: Self.turnableUserAgent).text
                if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") { continue }
                log("  формат (\(Self.turnableUserAgent)): \(ProfileParser.describe(text))")
                added += importParsed(ProfileParser.parse(text: text), folderID: target.id)
            } catch {
                if (error as NSError).code != 422 {
                    // 422 = у этого пользователя нет узлов в этом формате, это не ошибка.
                    problems.append("\(format): \(Self.describe(error))")
                }
            }
            }
        }

        // Папку могли удалить, пока шёл импорт: тогда ни серверы, ни запись подписки
        // сохранять нельзя, иначе удалённая подписка «вернётся» следующим запуском.
        guard folders.contains(where: { $0.id == target.id }) else {
            log("  папку удалили во время импорта — ничего не сохраняем")
            status = "импорт отменён: папка удалена"
            return
        }
        // Имя папки остаётся по хосту (его видно в «Серверах»), а имя подписки из панели
        // пишем в запись подписки — оно показывается второй строкой в заголовке.
        // Панель убрала серверы — убираем и у себя. Только те, что пришли из подписки:
        // добавленные руками, цепочки и WARP в этой папке остаются.
        if pruningSubscription, !importedKeys.isEmpty {
            let removed = profiles.filter { profile in
                profile.folderID == target.id
                    && profile.fromSubscription == true
                    && !importedKeys.contains(dedupeKey(profile))
            }
            if !removed.isEmpty {
                let ids = Set(removed.map { $0.id })
                profiles.removeAll { ids.contains($0.id) }
                if let selectedID, ids.contains(selectedID) { self.selectedID = nil }
                save()
                log("  → убрано из папки: \(removed.count) — панель их больше не отдаёт")
            }
        }
        importedKeys = []
        importingFolder = nil
        pruningSubscription = false
        markingSubscription = false

        let subscriptionName = folderTitle ?? target.name
        recordSubscription(url: trimmed, name: subscriptionName, folderID: target.id, userinfo: userinfo)
        if added > 0 {
            status = "добавлено профилей: \(added) (всего \(profiles.count))"
        } else {
            status = problems.isEmpty
                ? "в подписке не нашлось поддерживаемых профилей"
                : problems.joined(separator: " · ")
        }
    }

    func removeAll() {
        profiles = []
        subscriptions = []
        folders = []
        selectedID = nil
        defaults.removeObject(forKey: profilesKey)
        defaults.removeObject(forKey: selectedKey)
        defaults.removeObject(forKey: subscriptionsKey)
        defaults.removeObject(forKey: foldersKey)
        status = "список очищен"
    }

    // MARK: - Внутреннее

    private func log(_ line: String) {
        importLog += line + "\n"
        // Импорт и логи ядра теперь в одном потоке — не нужно прыгать между двумя блоками.
        LogStore.shared.append("импорт: \(line)", stamp: false)
    }

    private func fetch(_ url: URL, userAgent: String) async throws -> (text: String, response: HTTPURLResponse?) {
        // В адресе подписки лежит секретный токен, а журнал люди выгружают и
        // пересылают. Пишем только хост и признак скрытого пути.
        let hidden = (url.path.count > 1 || url.query != nil) ? "/…" : ""
        log("GET \(url.scheme ?? "https")://\(url.host ?? "?")\(hidden)")
        log("    User-Agent: \(userAgent)")

        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        // Лимит: подписка — килобайты и мегабайты; сотни мегабайт — поломанный сервер.
        let (data, response) = try await DownloadLimit.data(for: request, limit: 25_000_000)
        let http = response as? HTTPURLResponse
        let code = http?.statusCode ?? -1
        let type = http?.value(forHTTPHeaderField: "Content-Type") ?? "?"
        log("    → HTTP \(code) · \(type) · \(data.count) Б")
        guard code == 200 else {
            throw NSError(domain: "orbita.subscription", code: code,
                          userInfo: [NSLocalizedDescriptionKey: "HTTP \(code)"])
        }
        guard let text = String(data: data, encoding: .utf8) else {
            log("    → ответ не в UTF-8")
            throw NSError(domain: "orbita.subscription", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "ответ не в UTF-8"])
        }
        return (text, http)
    }

    @discardableResult
    private func importParsed(_ parsed: [Profile], folderID: UUID?) -> Int {
        guard !parsed.isEmpty else {
            log("  → профилей не найдено")
            return 0
        }
        let names = parsed.map { "\($0.kind.title): \($0.name)" }.joined(separator: " | ")
        log("  → разобрано \(parsed.count): \(names)")

        // Пользователь может выключить ненужные протоколы в настройках — тогда они
        // не попадают в список, а не просто прячутся в интерфейсе.
        let allowed = parsed.filter {
            allowedKinds.contains($0.kind) && ProfileKind.importable.contains($0.kind)
        }
        if allowed.count != parsed.count {
            log("  → отфильтровано по настройкам протоколов: \(parsed.count - allowed.count)")
        }
        guard !allowed.isEmpty else { return 0 }
        return merge(allowed, folderID: folderID)
    }

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.localizedDescription) [\(ns.domain) \(ns.code)]"
    }

    /// Копия URL подписки с подменёнными параметрами запроса: панель выбирает формат по `?format=`.
    /// Восстановлена при возврате Turnable: ревизия рудиментов посчитала её мёртвой,
    /// когда движка Turnable в сборке не было.
    private static func withQuery(_ url: URL, _ pairs: [(String, String)]) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var items = components.queryItems ?? []
        for (name, value) in pairs {
            items.removeAll { $0.name == name }
            items.append(URLQueryItem(name: name, value: value))
        }
        components.queryItems = items
        return components.url
    }

    /// `?format=turnable` и `?format=wireturn` отдают одни и те же серверы в двух обёртках —
    /// поэтому Turnable-профили сравниваем по имени, иначе список удваивается.
    ///
    /// Остальные — по «личности сервера» (протокол + хост + порт): панель присылает один и тот же
    /// сервер дважды, ссылкой в base64-списке и куском JSON-конфига, и без этого в списке
    /// оказывались два одинаковых VLESS и две одинаковые Hysteria2.
    ///
    /// Папка входит в ключ: одну и ту же подписку можно добавить второй раз в другую папку
    /// (даже с тем же названием), и серверы там будут свои.
    /// Свой User-Agent из настроек; пусто — как настольный Throne.
    static var primaryUserAgent: String {
        let custom = UserDefaults.standard.string(forKey: "prefs.subscriptionUA") ?? ""
        let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Throne/1.3.2" : trimmed
    }

    /// Формат Turnable/WireTurn панель отдаёт «своему» клиенту — тем же UA, что шлёт
    /// приложение WireTurn для Android (`User-Agent: WireTurn/<версия>`), версия — текущий релиз.
    static var turnableUserAgent: String { "WireTurn/9.15.4" }

    /// Дополнительные UA из настроек: каждый — отдельный запрос при импорте.
    static var extraUserAgents: [String] {
        (UserDefaults.standard.stringArray(forKey: "prefs.extraUAs") ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Первым идёт User-Agent из настроек, дальше — запасные, без повторов.
    static var userAgents: [String] {
        var seen: Set<String> = []
        return [primaryUserAgent, "Throne/1.3.2"].filter { seen.insert($0).inserted }
    }

    private func dedupeKey(_ profile: Profile) -> String {
        let folder = profile.folderID?.uuidString ?? "-"
        switch profile.kind {
        case .turnable, .wireturn:
            // Это не дубли: wireturn несёт WG-обвязку, turnable — «сырой» конфиг.
            // Пользователь сам увидит, какой путь рабочий, поэтому держим оба.
            return "\(folder)|\(profile.kind.rawValue)|\(profile.name)"
        default:
            if let identity = Self.serverIdentity(profile.payload) {
                return "\(folder)|\(identity)"
            }
            return "\(folder)|\(profile.kind.rawValue)|\(profile.name)|\(profile.payload)"
        }
    }

    /// Один сервер из payload профиля: либо share-ссылка, либо мини-конфиг с единственным выходом.
    private static func serverIdentity(_ payload: String) -> String? {
        fromMiniConfig(payload) ?? fromLink(payload)
    }

    private static func fromMiniConfig(_ payload: String) -> String? {
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let config = object as? [String: Any]
        else { return nil }

        // Профиль «конфиг панели целиком» содержит urltest/selector и несколько выходов —
        // это не один сервер, у него своей личности быть не должно.
        let outbounds = (config["outbounds"] as? [[String: Any]] ?? []).filter { $0["server"] != nil }
        let endpoints = config["endpoints"] as? [[String: Any]] ?? []
        guard outbounds.count + endpoints.count == 1 else { return nil }

        if let outbound = outbounds.first,
           let type = outbound["type"] as? String,
           let server = outbound["server"] as? String,
           let port = (outbound["server_port"] ?? outbound["port"]) as? Int {
            return "\(family(type))|\(server)|\(port)"
        }
        if let endpoint = endpoints.first,
           let type = endpoint["type"] as? String,
           let peers = endpoint["peers"] as? [[String: Any]],
           let peer = peers.first,
           let server = peer["address"] as? String,
           let port = peer["port"] as? Int {
            return "\(family(type))|\(server)|\(port)"
        }
        return nil
    }

    private static func fromLink(_ payload: String) -> String? {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let schemeEnd = trimmed.range(of: "://") else { return nil }
        let scheme = String(trimmed[..<schemeEnd.lowerBound]).lowercased()
        var rest = String(trimmed[schemeEnd.upperBound...])
        // `amneziawg://<base64 от wg-quick>`: узла в authority нет, host и port лежат внутри INI.
        if scheme == "amneziawg", let config = WireGuardConfig.parse(trimmed) {
            return "wireguard|\(config.host)|\(config.port)"
        }
        // У этих протоколов узел спрятан внутри base64, поэтому authority не разобрать.
        if scheme == "ss", let link = ShadowsocksLink.parse(trimmed) {
            return "shadowsocks|\(link.host)|\(link.port)"
        }
        if scheme == "vmess", let link = VMessLink.parse(trimmed) {
            return "vmess|\(link.host)|\(link.port)"
        }
        if let hash = rest.firstIndex(of: "#") { rest = String(rest[..<hash]) }
        if let query = rest.firstIndex(of: "?") { rest = String(rest[..<query]) }
        // Хвостовой слэш (`hy2://user:pass@host:39518/`) иначе попадает в «порт»: 39518/ ≠ 39518.
        if let slash = rest.firstIndex(of: "/") { rest = String(rest[..<slash]) }
        guard let at = rest.lastIndex(of: "@") else { return nil }

        let authority = String(rest[rest.index(after: at)...])
        let parts = authority.split(separator: ":")
        guard parts.count >= 2 else { return nil }
        let port = parts[1].split(separator: "-").first.map(String.init) ?? ""
        return "\(family(scheme))|\(String(parts[0]))|\(port)"
    }

    /// Имена протоколов в ссылке и в JSON не совпадают (`mierus` против `mieru`, `wg` против `wireguard`).
    private static func family(_ raw: String) -> String {
        switch raw.lowercased() {
        case "vless": return "vless"
        case "hysteria2", "hy2": return "hysteria2"
        case "mieru", "mierus": return "mieru"
        case "wg", "wireguard": return "wireguard"
        case "amneziawg": return "amneziawg"
        case "trojan": return "trojan"
        case "shadowsocks", "ss": return "shadowsocks"
        default: return raw.lowercased()
        }
    }

    @discardableResult
    private func merge(_ incoming: [Profile], folderID: UUID?) -> Int {
        // Папки уже нет (её удалили во время импорта) — не плодим сирот.
        if let folderID, !folders.contains(where: { $0.id == folderID }) { return 0 }
        var added = 0
        var duplicates = 0
        for candidate in incoming {
            var profile = candidate
            // Папка — свойство импорта, а не сервера: при обновлении той же подписки
            // профиль остаётся один, но переезжает в актуальную папку.
            if let folderID { profile.folderID = folderID }
            let key = dedupeKey(profile)
            importedKeys.insert(key)
            if let index = profiles.firstIndex(where: { dedupeKey($0) == key }) {
                // Тип и бейдж обновляем: старые профили могли приехать как «JSON подписки»,
                // а теперь у них настоящий протокол (Mieru, TUIC, AmneziaWG отдельно от WG).
                // Имя не трогаем — пользователь мог переименовать сервер сам.
                if profiles[index].kind != profile.kind || profiles[index].badge != profile.badge {
                    profiles[index].kind = profile.kind
                    profiles[index].badge = profile.badge
                    save()
                }
                if markingSubscription, profiles[index].fromSubscription != true {
                    profiles[index].fromSubscription = true
                    save()
                }
                if let folderID, profiles[index].folderID != folderID {
                    profiles[index].folderID = folderID
                    save()
                }
                // По строке на каждый дубль не пишем: при обновлении подписки их
                // два десятка, и они вытесняют из журнала всё остальное.
                duplicates += 1
                continue
            }
            if markingSubscription { profile.fromSubscription = true }
            profiles.append(profile)
            added += 1
        }
        if added > 0 { log("    новых: \(added)") }
        if duplicates > 0 { log("    без изменений (уже были): \(duplicates)") }
        if selectedID == nil {
            selectedID = profiles.first?.id
            defaults.set(selectedID?.uuidString, forKey: selectedKey)
        }
        if added > 0 {
            save()
        }
        return added
    }

    /// Одна подписка на папку: повторный импорт в ту же папку обновляет дату и счётчик,
    /// а импорт в другую папку — отдельная подписка со своими серверами
    /// (так одну и ту же ссылку можно положить в несколько папок, даже с одним названием).
    private func recordSubscription(url: String, name: String, folderID: UUID?, userinfo: String? = nil) {
        let inFolder = folderID.map { id in profiles.filter { $0.folderID == id }.count } ?? 0
        let limits = Self.parseUserinfo(userinfo)
        if let folderID,
           let index = subscriptions.firstIndex(where: { $0.url == url && $0.folderID == folderID }) {
            subscriptions[index].name = name
            subscriptions[index].updated = Date()
            subscriptions[index].count = inFolder
            if let limits {
                subscriptions[index].upload = limits.upload
                subscriptions[index].download = limits.download
                subscriptions[index].total = limits.total
                subscriptions[index].expire = limits.expire
            }
        } else {
            var subscription = Subscription(name: name, url: url, updated: Date(), count: inFolder)
            subscription.folderID = folderID
            if let limits {
                subscription.upload = limits.upload
                subscription.download = limits.download
                subscription.total = limits.total
                subscription.expire = limits.expire
            }
            subscriptions.append(subscription)
        }
        if let data = try? JSONEncoder().encode(subscriptions) {
            defaults.set(data, forKey: subscriptionsKey)
        }
    }

    /// `subscription-userinfo: upload=1; download=2; total=3; expire=1760000000`
    static func parseUserinfo(_ raw: String?) -> (upload: Int64, download: Int64, total: Int64, expire: Date?)? {
        guard let raw, !raw.isEmpty else { return nil }
        var upload: Int64 = 0
        var download: Int64 = 0
        var total: Int64 = 0
        var expire: Date?
        for chunk in raw.split(separator: ";") {
            let pair = chunk.split(separator: "=")
            guard pair.count == 2 else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespaces).lowercased()
            let value = pair[1].trimmingCharacters(in: .whitespaces)
            switch key {
            case "upload": upload = Int64(value) ?? 0
            case "download": download = Int64(value) ?? 0
            case "total": total = Int64(value) ?? 0
            case "expire":
                if let stamp = Double(value), stamp > 0 {
                    expire = Date(timeIntervalSince1970: stamp)
                }
            default: break
            }
        }
        return (upload, download, total, expire)
    }

    private func saveFolders() {
        if let data = try? JSONEncoder().encode(folders) {
            defaults.set(data, forKey: foldersKey)
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        defaults.set(data, forKey: profilesKey)
        saveFolders()
        // Счётчики в «Подписках» берём из фактического состава папок. Пишем ВСЕГДА, даже
        // пустой массив: иначе удалённая последняя подписка оставалась в хранилище и
        // «возвращалась» после перезапуска приложения.
        for index in subscriptions.indices {
            if let folderID = subscriptions[index].folderID {
                subscriptions[index].count = profiles.filter { $0.folderID == folderID }.count
            } else {
                subscriptions[index].count = profiles.filter { $0.group == subscriptions[index].name }.count
            }
        }
        if let data = try? JSONEncoder().encode(subscriptions) {
            defaults.set(data, forKey: subscriptionsKey)
        }
    }

    /// Копия восстановлена — перечитываем профили, папки и подписки.
    func reloadFromBackup() {
        load()
        selectedID = defaults.string(forKey: selectedKey).flatMap { UUID(uuidString: $0) }
        allowedKinds = Set((defaults.stringArray(forKey: kindsKey) ?? [])
            .compactMap { ProfileKind(rawValue: $0) })
    }

    private func load() {
        if let data = defaults.data(forKey: profilesKey),
           let stored = try? JSONDecoder().decode([Profile].self, from: data) {
            // Turnable-профили убраны: панель отдаёт в них только транспорт без ключей WG,
            // туннель не собрать. Оставляем WireTurn (тот же транспорт + wgConfig).
            let cleaned = stored.filter { $0.kind != .turnable }
            profiles = cleaned
            if cleaned.count != stored.count {
                save()
                LogStore.shared.append("импорт: удалены Turnable-профили без ключей (\(stored.count - cleaned.count))", stamp: false)
            }
        }
        if let raw = defaults.string(forKey: selectedKey), let id = UUID(uuidString: raw) {
            selectedID = id
        }
        if let data = defaults.data(forKey: subscriptionsKey),
           let stored = try? JSONDecoder().decode([Subscription].self, from: data) {
            subscriptions = stored
        }
        if let data = defaults.data(forKey: foldersKey),
           let stored = try? JSONDecoder().decode([Folder].self, from: data) {
            folders = stored
        }
        migrateFolders()
        saveFolders()
    }

    /// Переход со старой схемы «папка = имя подписки» на папки с идентификаторами.
    private func migrateFolders() {
        if folders.isEmpty {
            var names: [String] = []
            for subscription in subscriptions where !names.contains(subscription.name) {
                names.append(subscription.name)
            }
            for profile in profiles {
                let name = profile.group ?? Self.manualFolder
                if !names.contains(name) { names.append(name) }
            }
            folders = names.map { Folder(name: $0.isEmpty ? "Подписка" : $0) }
        }
        // «Вручную» нужна только как дом для СТАРЫХ профилей без папки. Если таких нет —
        // папку не создаём: пользователь теперь выбирает папку сам при добавлении.
        let needsManual = profiles.contains { $0.folderID == nil && $0.group == nil }
        if needsManual, !folders.contains(where: { $0.name == Self.manualFolder }) {
            folders.append(Folder(name: Self.manualFolder))
        }
        let manual = folders.first { $0.name == Self.manualFolder }?.id

        // Профили: папка по прежнему имени группы.
        for index in profiles.indices where profiles[index].folderID == nil {
            let name = profiles[index].group ?? Self.manualFolder
            profiles[index].folderID = folders.first { $0.name == name }?.id ?? manual
        }

        // Подписки: каждой своя папка. Совпадение имён допустимо — берём свободную,
        // а если свободной нет, создаём ещё одну с тем же названием.
        var claimed = Set<UUID>(subscriptions.compactMap { $0.folderID })
        for index in subscriptions.indices where subscriptions[index].folderID == nil {
            let name = subscriptions[index].name.isEmpty ? "Подписка" : subscriptions[index].name
            if let match = folders.first(where: { $0.name == name && !claimed.contains($0.id) }) {
                subscriptions[index].folderID = match.id
                claimed.insert(match.id)
            } else {
                let folder = Folder(name: name)
                folders.append(folder)
                subscriptions[index].folderID = folder.id
                claimed.insert(folder.id)
            }
        }

        // Пустая папка с подпиской — значит серверы этой подписки ушли в другую папку
        // с тем же именем (старая схема их не различала). Сбрасываем дату обновления,
        // чтобы импорт повторился при запуске и папка наполнилась.
        for index in subscriptions.indices {
            guard let folderID = subscriptions[index].folderID else { continue }
            if !profiles.contains(where: { $0.folderID == folderID }) {
                subscriptions[index].updated = nil
            }
        }
    }
}
