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
                    TextField("64", text: Binding(
                        get: { prefs.probeKiB > 0 ? String(prefs.probeKiB) : "" },
                        set: { prefs.probeKiB = min(Int($0.filter { $0.isNumber }.prefix(3)) ?? 0, 512) }
                    ))
                    .keyboardType(.numberPad)
                    .font(.system(.footnote, design: .monospaced))
                    Text("Сколько скачивать через сервер, чтобы считать его работающим. Пусто — 64 КиБ. Меньше 4 КиБ смысла нет, максимум 512.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Время проверки, с").font(.caption).foregroundColor(.secondary)
                    TextField("4", text: Binding(
                        get: { prefs.probeTimeSec > 0 ? String(prefs.probeTimeSec) : "" },
                        set: { prefs.probeTimeSec = min(Int($0.filter { $0.isNumber }.prefix(2)) ?? 0, 60) }
                    ))
                    .keyboardType(.numberPad)
                    .font(.system(.footnote, design: .monospaced))
                    Text("Сколько даётся на скачивание «Объёма проверки». Пусто — 4 с: 64 КиБ за 4 с = 16 КиБ/с (128 кбит/с) — порог «сервер работает». Хендшейк эндпоинта и путь Turnable сюда не входят, они сверху.")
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
                    Text("Сколько ждать готовность транспорта Turnable — набранный пул пиров (active peers … to=10 wanted=10; страховка — 3 с после первого пира), прежде чем считать, что он не поднялся. Пусто — 30 секунд; сама проба после подъёма — таймаут проверки + 15 секунд.")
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
                Text("Таймаут одной пробы, секунды (по умолчанию 5): это окно всего ручного пинга. Одна попытка на сервер. Проба — скачать «Объём проверки» с Cloudflare speed через сервер; на скачивание даётся «Время проверки» после первого байта (по умолчанию 4 с: 64 КиБ за 4 с = 16 КиБ/с — порог один для всех серверов); запас на установку соединения идёт сверх этого: +5 с для WireGuard/AmneziaWG-эндпоинтов и +15 с для Turnable (окно Turnable-пробы = таймаут + 15), на скорость он не влияет. Пинг — отклик HEAD после загрузки по тому же соединению, время скачивания в него не входит. Для ручного пинга параллельно идёт trace 1.1.1.1 ради IP и страны, сторож его не делает. «Объём проверки» и «Время проверки» действуют и для сторожа. Для Turnable таймаут не подъём: сначала ждём событие подключения транспорта (см. выше), потом проба. Если VK отказал в TURN-аллокации (`allocate turn relay`), вместо «туннель не ответил» строка покажет «квота TURN исчерпана — подождите ~2 минуты»: лимит на IP, старые аллокации живут ~10 минут. Если транспорт потерял все пиры (0), проба один раз перезапустит его сама.")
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
