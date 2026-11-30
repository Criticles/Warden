import Foundation
import SwiftUI

/// Порядок серверов для автопереключения при обрыве.
///
/// Список ручной: пользователь сам решает, куда переключаться после отказа,
/// а не «куда получится по пингу».
@MainActor
final class PriorityStore: ObservableObject {
    static let shared = PriorityStore()

    @Published private(set) var order: [UUID] = []

    private let key = "prefs.priorityOrder"
    private let defaults = UserDefaults.standard

    init() {
        order = (defaults.stringArray(forKey: key) ?? []).compactMap { UUID(uuidString: $0) }
    }

    func contains(_ id: UUID) -> Bool { order.contains(id) }

    func add(_ id: UUID) {
        guard !order.contains(id) else { return }
        order.append(id)
        save()
    }

    func remove(_ id: UUID) {
        order.removeAll { $0 == id }
        save()
    }

    func move(from source: IndexSet, to destination: Int) {
        order.move(fromOffsets: source, toOffset: destination)
        save()
    }

    func set(_ ids: [UUID]) {
        order = ids
        save()
    }

    /// Следующий сервер после текущего: если текущего нет в списке — первый из списка.
    func next(after active: UUID?) -> UUID? {
        guard !order.isEmpty else { return nil }
        guard let active, let index = order.firstIndex(of: active) else { return order.first }
        return order[(index + 1) % order.count]
    }

    private func save() {
        defaults.set(order.map { $0.uuidString }, forKey: key)
    }
}
