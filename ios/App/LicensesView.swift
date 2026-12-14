import SwiftUI

/// «Лицензии и исходники»: что внутри приложения и под какими условиями распространяется.
///
/// Зачем экран в интерфейсе: приложение целиком под GPL-3.0 (ядро libbox линкуется
/// статически), а GPL требует, чтобы получатель бинарника знал об источнике и лицензии.
/// Текст здесь короткий, полные версии — в репозитории (LICENSE, NOTICE.md).
struct LicensesView: View {
    private let repo = "https://github.com/Criticles/warden"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                block(title: "Приложение",
                      body: """
                      Warden for iOS — клиент для iPhone на ядре ThroneCore.
                      © 2026 Egor Komarov.
                      Лицензия: GNU GPL v3.0 или более поздняя версия.
                      """)

                block(title: "Что внутри",
                      body: """
                      • sing-box (форк throneproj) — GPL-3.0-or-later
                      • Xray-core (форк throneproj) — MPL-2.0
                      • Turnable v0.10.10 — GPL-2.0
                      • Throne (настольный клиент): иконка и значения конфигурации — GPL-3.0
                      """)

                block(title: "Исходный код",
                      body: "Полные исходники, текст лицензии и атрибуция сторонних компонентов — в репозитории проекта.")

                Link(destination: URL(string: repo)!) {
                    HStack {
                        Image(systemName: "chevron.left.forwardslash.chevron.right")
                        Text("Открыть репозиторий")
                    }
                    .font(.subheadline.weight(.medium))
                }

                block(title: "Отношение к проектам-основам",
                      body: """
                      Приложение не одобрено и не аффилировано с sing-box, Xray-core и Throne: оно лишь использует их код на условиях их лицензий. Название «Warden» выбрано независимо, чтобы клиент нельзя было спутать с приложениями проекта Throne.
                      """)

                block(title: "Без гарантий",
                      body: "Программа распространяется «как есть», без каких-либо гарантий, в том числе гарантий пригодности для конкретной цели.")
            }
            .padding(18)
        }
        .navigationTitle("Лицензии")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func block(title: String, body: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Text(body)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
