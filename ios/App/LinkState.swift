import Foundation

/// Живое состояние системного туннеля для тех, кто не держит `TunnelController`:
/// ядру внутри приложения нельзя запускаться, пока трафик несёт расширение.
@MainActor
final class LinkState: ObservableObject {
    static let shared = LinkState()
    @Published var tunnelConnected = false
}
