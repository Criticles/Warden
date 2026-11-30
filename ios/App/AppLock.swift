import Foundation
import LocalAuthentication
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

/// Замок приложения: Face ID / Touch ID / код-пароль.
///
/// Подключиться можно без разблокировки — а вот настройки, сведения о сервере
/// и «поделиться» требуют подтверждения. Разблокировка живёт пять минут.
@MainActor
final class AppLock: ObservableObject {
    static let shared = AppLock()

    @Published private(set) var unlocked = false
    @Published private(set) var message = ""

    private var unlockedAt: Date?
    private let window: TimeInterval = 300

    private var enabled: Bool {
        UserDefaults.standard.object(forKey: "prefs.lockEnabled") as? Bool ?? false
    }

    /// Нужно ли показать экран разблокировки прямо сейчас.
    var isLocked: Bool {
        guard enabled else { return false }
        if unlocked, let at = unlockedAt, Date().timeIntervalSince(at) < window { return false }
        return true
    }

    func unlock() {
        guard enabled else { unlocked = true; return }
        let context = LAContext()
        context.localizedCancelTitle = "Отмена"
        var error: NSError?
        let policy: LAPolicy = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
            ? .deviceOwnerAuthentication : .deviceOwnerAuthenticationWithBiometrics
        context.evaluatePolicy(policy, localizedReason: "Открыть настройки Throne") { [weak self] ok, failure in
            Task { @MainActor in
                guard let self else { return }
                if ok {
                    self.unlocked = true
                    self.unlockedAt = Date()
                    self.message = ""
                } else {
                    self.message = failure?.localizedDescription ?? "не удалось подтвердить"
                }
            }
        }
    }

    func lock() {
        unlocked = false
        unlockedAt = nil
    }
}

/// Экран замка: поверх любого содержимого, пока личность не подтверждена.
struct LockScreen: View {
    @ObservedObject private var lock = AppLock.shared

    var body: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "lock.fill")
                .font(.system(size: 34, weight: .semibold))
                .foregroundColor(Theme.accent)
            Text("Настройки под замком")
                .font(.headline)
            Text("Подтвердите личность, чтобы увидеть серверы, выходной IP и подписки.")
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 30)
            if !lock.message.isEmpty {
                Text(lock.message)
                    .font(.caption2)
                    .foregroundColor(Theme.accent)
            }
            Button {
                lock.unlock()
            } label: {
                Text("Разблокировать")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 11)
                    .background(Capsule().fill(Theme.accent))
            }
            .buttonStyle(.plain)
            .padding(.top, 6)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .onAppear { lock.unlock() }
    }
}

/// Показывает замок поверх экрана, если он включён в настройках.
private struct LockModifier: ViewModifier {
    @ObservedObject private var lock = AppLock.shared

    func body(content: Content) -> some View {
        content
            .fullScreenCover(isPresented: .constant(lock.isLocked)) {
                LockScreen()
            }
    }
}

extension View {
    /// Экран требует разблокировки (настройки, сведения о сервере, «поделиться»).
    func lockedIfNeeded() -> some View {
        modifier(LockModifier())
    }
}

/// Экран-замок: показывается поверх содержимого, пока пользователь не подтвердит личность.
struct LockGate<Content: View>: View {
    @ObservedObject private var lock = AppLock.shared
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ZStack {
            content
            if lock.isLocked {
                Color(uiColor: .systemBackground).ignoresSafeArea()
                VStack(spacing: 14) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 34, weight: .semibold))
                        .foregroundColor(Theme.accent)
                    Text("Настройки под замком")
                        .font(.headline)
                    Text("Подтвердите личность, чтобы увидеть серверы и подписки.")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 30)
                    if !lock.message.isEmpty {
                        Text(lock.message)
                            .font(.caption2)
                            .foregroundColor(Theme.accent)
                    }
                    Button {
                        lock.unlock()
                    } label: {
                        Text("Разблокировать")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 11)
                            .background(Capsule().fill(Theme.accent))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 6)
                }
                .onAppear { lock.unlock() }
            }
        }
    }
}
