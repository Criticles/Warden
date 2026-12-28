import SwiftUI

/// «Пинг и скорость»: параметры пробы, ожидание Turnable и адреса замеров.
struct PingSettingsView: View {
    @EnvironmentObject private var prefs: Prefs

    var body: some View {
        Form {
            probeSection
            turnableSection
            addressesSection
        }
        .navigationTitle("Пинг и скорость")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { TunnelSetup.syncFailover(prefs: prefs) }
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) { DrawerButton() }
        }
    }

    // MARK: - Проба

    private var probeSection: some View {
        Section {
            numberField(title: "Таймаут проверки, с", placeholder: "5",
                        text: Binding(
                            get: { prefs.testTimeoutSec > 0 ? String(prefs.testTimeoutSec) : "" },
                            set: { prefs.testTimeoutSec = Int($0.filter { $0.isNumber }.prefix(2)) ?? 0 }))
            Toggle("Проверка передачей", isOn: $prefs.probeTransferEnabled)
            numberField(title: "Объём проверки, КиБ", placeholder: "64",
                        text: Binding(
                            get: { prefs.probeKiB > 0 ? String(prefs.probeKiB) : "" },
                            set: { prefs.probeKiB = min(Int($0.filter { $0.isNumber }.prefix(3)) ?? 0, 512) }))
                .disabled(!prefs.probeTransferEnabled)
                .opacity(prefs.probeTransferEnabled ? 1 : 0.4)
            numberField(title: "Время проверки, с", placeholder: "4",
                        text: Binding(
                            get: { prefs.probeTimeSec > 0 ? String(prefs.probeTimeSec) : "" },
                            set: { prefs.probeTimeSec = min(Int($0.filter { $0.isNumber }.prefix(2)) ?? 0, 60) }))
                .disabled(!prefs.probeTransferEnabled)
                .opacity(prefs.probeTransferEnabled ? 1 : 0.4)
            numberField(title: "Одновременных замеров", placeholder: "все",
                        text: Binding(
                            get: { prefs.pingConcurrency > 0 ? String(prefs.pingConcurrency) : "" },
                            set: { prefs.pingConcurrency = min(Int($0.filter { $0.isNumber }.prefix(2)) ?? 0, 50) }))
        } header: {
            Text("Проба")
        } footer: {
            Text("Одна попытка на сервер; пустые поля — значения по умолчанию (5 с, 64 КиБ, 4 с, все серверы, не больше 50).\n\n«Проверка передачей» — на сотовой скачивать «Объём проверки» через сервер и считать сервер живым, только если объём пришёл целиком за «Время проверки» после первого байта (64 КиБ за 4 с = 16 КиБ/с — порог один для всех). Запас на установку соединения идёт сверх этого и на скорость не влияет: +5 с для WireGuard/AmneziaWG, +15 с для Turnable. Выключено — проба и на сотовой, и на Wi-Fi одна: ответ trace 1.1.1.1, без загрузки. Сторож проверяет тем же способом; «Объём» и «Время» действуют и для него. Пинг — отклик HEAD после загрузки по тому же соединению, время скачивания в него не входит.")
        }
    }

    // MARK: - Turnable

    private var turnableSection: some View {
        Section {
            numberField(title: "Ожидание Turnable, с", placeholder: "30",
                        text: Binding(
                            get: { prefs.turnableWaitSec > 0 ? String(prefs.turnableWaitSec) : "" },
                            set: { prefs.turnableWaitSec = Int($0.filter { $0.isNumber }.prefix(3)) ?? 0 }))
        } header: {
            Text("Turnable")
        } footer: {
            Text("Сколько ждать готовность транспорта — набранный пул пиров (active peers … to=10 wanted=10; страховка — 3 с после первого пира), прежде чем считать, что он не поднялся. Пусто — 30 с. Таймаут — не подъём: сначала ждём событие подключения, потом проба (её окно — таймаут проверки + 15 с). Если VK отказал в TURN-аллокации, вместо «туннель не ответил» строка покажет «квота TURN исчерпана — подождите ~2 минуты» (лимит на IP, старые аллокации живут ~10 минут). Если транспорт потерял все пиры (0), проба один раз перезапустит его сама.")
        }
    }

    // MARK: - Адреса

    private var addressesSection: some View {
        Section {
            urlField(title: "Адрес проверки", text: $prefs.probeURL,
                     placeholder: Probe.defaultProbeURL)
            urlField(title: "Адрес для пинга", text: $prefs.pingTarget,
                     placeholder: "https://1.1.1.1/cdn-cgi/trace")
            urlField(title: "Скачивание", text: $prefs.speedURL,
                     placeholder: "https://speed.cloudflare.com/__down")
            urlField(title: "Отправка", text: $prefs.speedUploadURL,
                     placeholder: "https://speed.cloudflare.com/__up")
            Stepper(value: $prefs.speedMegabytes, in: 3...50, step: 1) {
                HStack {
                    Text("Объём теста скорости")
                    Spacer()
                    Text(String(prefs.speedMegabytes) + " МБ").foregroundColor(.secondary)
                }
            }
        } header: {
            Text("Адреса")
        } footer: {
            Text("«Адрес проверки» — откуда скачивается «Объём проверки» куском в этот объём (заголовок Range, ответ 200 или 206). Пусто — Google CDN: dl.google.com, Chrome .deb, отдаёт ровно сколько просишь и без челленджей. Раньше был speed.cloudflare.com, но Cloudflare отдаёт его под проверкой «Just a moment…» (403) через выходы WARP — смените адрес, если новая цель начнёт так же отвечать; в адрес можно вставить {bytes} — подставится размер куска. «Адрес для пинга» — по нему меряется задержка, с него же берутся выходной IP и страна. «Скачивание» и «Отправка» — для теста скорости.")
        }
    }

    // MARK: - Поля

    /// Числовое поле с подписью сверху — как во всех остальных настройках приложения.
    private func numberField(title: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundColor(.secondary)
            TextField(placeholder, text: text)
                .keyboardType(.numberPad)
                .font(.system(.footnote, design: .monospaced))
        }
    }

    private func urlField(title: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundColor(.secondary)
            TextField(placeholder, text: text)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                .font(.system(.footnote, design: .monospaced))
        }
    }
}
