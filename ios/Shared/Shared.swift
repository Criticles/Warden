import Foundation

/// Общие константы приложения и расширения.
/// При смене bundle id меняйте здесь, в ios/project.yml и в docs/apple-setup.md.
enum Shared {
    static let appGroup = "group.com.criticles.warden"
    static let tunnelBundleID = "com.criticles.warden.tunnel"
    static let logFileName = "tunnel.log"
    static let configFileName = "p0-config.json"

    /// Ключ в `providerConfiguration`, куда приложение кладёт конфиг sing-box.
    static let configKey = "configContent"
    /// Какое ядро поднимает расширение: `singbox` (по умолчанию) или `xray`.
    static let coreKey = "coreKind"
    /// Ссылка Xray-профиля: из неё расширение собирает конфиг с TUN-инбаундом.
    static let xrayLinkKey = "xrayLink"
    /// Уровень журнала ядра: `warn` по умолчанию, `debug` при включённом подробном журнале.
    static let logLevelKey = "logLevel"

    /// Общий контейнер приложения и расширения. При бесплатной подписи App Group
    /// не выдаётся, и группа недоступна — тогда работаем в своём каталоге: журнал
    /// и конфиг останутся живыми, а туннель в этом случае всё равно не запустится.
    static var containerURL: URL? {
        #if !CONTAINER
        if let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) {
            return group
        }
        #endif
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        if let dir {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static var logURL: URL? {
        containerURL?.appendingPathComponent(logFileName)
    }

    static var configURL: URL? {
        containerURL?.appendingPathComponent(configFileName)
    }
}
