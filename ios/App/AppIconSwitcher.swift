import UIKit

/// Значок приложения: чёрный — основной, белый — альтернативный.
/// Прозрачного варианта нет: iOS заливает альфу чёрным, а App Store такие иконки отклоняет.
enum AppIconSwitcher {
    static let primary = "primary"
    static let white = "AppIconWhite"

    /// Применить выбранный значок. Системное подтверждение при смене показывает iOS —
    /// убрать его нельзя, поэтому повторные вызовы без реальной смены не делаем.
    static func apply(_ id: String) {
        guard UIApplication.shared.supportsAlternateIcons else { return }
        let target: String? = id == primary ? nil : id
        guard UIApplication.shared.alternateIconName != target else { return }
        UIApplication.shared.setAlternateIconName(target) { error in
            if let error {
                TunnelLog.write("значок: не сменился — \(error.localizedDescription)")
            }
        }
    }
}
