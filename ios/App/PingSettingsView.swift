import SwiftUI

/// «Пинг и скорость»: таймаут пробы, сколько серверов проверять разом, адреса замеров.
struct PingSettingsView: View {
    @EnvironmentObject private var prefs: Prefs

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Таймаут проверки, с").font(.caption).foregroundColor(.secondary)
                    TextField("5", text: Binding(
                        get: { prefs.testTimeoutSec > 0 ? String(prefs.testTimeoutSec) : "" },
                        set: { prefs.testTimeoutSec = Int($0.filter { $0.isNumber }.prefix(2)) ?? 0 }
                    ))
                    .keyboardType(.numberPad)
                    .font(.system(.footnote, design: .monospaced))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Объём проверки, КиБ").font(.caption).foregroundColor(.secondary)
                    TextField("32", text: Binding(
                        get: { prefs.probeKiB > 0 ? String(prefs.probeKiB) : "" },
                        set: { prefs.probeKiB = min(Int($0.filter { $0.isNumber }.prefix(3)) ?? 0, 512) }
                    ))
                    .keyboardType(.numberPad)
                    .font(.system(.footnote, design: .monospaced))
                    Text("Сколько скачивать через сервер, чтобы считать его работающим. Пусто — 32 КиБ. Пинг — отклик HEAD после загрузки, время скачивания в него не входит.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Ожидание Turnable, с").font(.caption).foregroundColor(.secondary)
                    TextField("30", text: Binding(
                        get: { prefs.turnableWaitSec > 0 ? String(prefs.turnableWaitSec) : "" },
                        set: { prefs.turnableWaitSec = Int($0.filter { $0.isNumber }.prefix(3)) ?? 0 }
                    ))
                    .keyboardType(.numberPad)
                    .font(.system(.footnote, design: .monospaced))
                    Text("Сколько ждать готовность транспорта Turnable — набранный пул пиров (active peers … to=10 wanted=10; страховка — 3 с после первого пира), прежде чем считать, что он не поднялся. Пусто — 30 секунд; сама проба после подъёма — 5 секунд.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Одновременных замеров").font(.caption).foregroundColor(.secondary)
                    TextField("все", text: Binding(
                        get: { prefs.pingConcurrency > 0 ? String(prefs.pingConcurrency) : "" },
                        set: { prefs.pingConcurrency = min(Int($0.filter { $0.isNumber }.prefix(2)) ?? 0, 50) }
                    ))
                    .keyboardType(.numberPad)
                    .font(.system(.footnote, design: .monospaced))
                    Text("Пусто — все серверы сразу. Максимум 50.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            } header: {
                Text("Замер")
            } footer: {
                Text("Таймаут одной пробы, секунды (по умолчанию 5). Одна попытка на сервер. Проба — скачать «Объём проверки» с Cloudflare speed через сервер; пинг — отклик HEAD по тому же соединению после загрузки. Для ручного пинга параллельно идёт trace 1.1.1.1 ради IP и страны, сторож его не делает. Для WireGuard/AmneziaWG-эндпоинтов первый запрос — плюс 5 секунд на хендшейк. Для Turnable это время не подъём: сначала ждём событие подключения транспорта (см. выше), потом проба 5 секунд.")
            }

            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Адрес для пинга").font(.caption).foregroundColor(.secondary)
                    TextField("https://1.1.1.1/cdn-cgi/trace", text: $prefs.pingTarget)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .font(.system(.footnote, design: .monospaced))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Скачивание").font(.caption).foregroundColor(.secondary)
                    TextField("https://speed.cloudflare.com/__down", text: $prefs.speedURL)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .font(.system(.footnote, design: .monospaced))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Отправка").font(.caption).foregroundColor(.secondary)
                    TextField("https://speed.cloudflare.com/__up", text: $prefs.speedUploadURL)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .font(.system(.footnote, design: .monospaced))
                }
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
                Text("Адрес, по которому меряется задержка; с него же берётся выходной IP и страна.")
            }
        }
        .navigationTitle("Пинг и скорость")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { TunnelSetup.syncFailover(prefs: prefs) }
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) { DrawerButton() }
        }
    }
}
