import Foundation
import Darwin
import MachO

/// Нагрузка процесса: память и ЦП.
///
/// Работает и в приложении, и в расширении туннеля — поэтому лежит в общем таргете.
/// Нужна, чтобы отвечать на вопрос «сколько телефон тратит на VPN» цифрами,
/// а не догадками: расширение живёт в своём лимите памяти, и его легко превысить.
enum Usage {
    /// Резидентная память процесса (`phys_footprint`) в байтах.
    static func memoryBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size
                                           / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// Свободная память устройства в байтах (free + inactive страницы).
    static func deviceFreeBytes() -> UInt64? {
        var pageSize: vm_size_t = 0
        guard host_page_size(mach_host_self(), &pageSize) == KERN_SUCCESS else { return nil }
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size
                                           / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let pages = UInt64(stats.free_count) + UInt64(stats.inactive_count)
        return pages * UInt64(pageSize)
    }

    /// Всего памяти у устройства.
    static var deviceTotalBytes: UInt64 { ProcessInfo.processInfo.physicalMemory }
}

/// Загрузка ЦП процессом: нужен предыдущий замер, поэтому это класс, а не функция.
final class LoadSampler {
    private var previous: (cpu: Double, at: Date)?

    /// Проценты, где 100 — одно ядро целиком. Первый вызов всегда 0.
    func cpuPercent() -> Double {
        var info = task_basic_info_64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_basic_info_64_data_t>.size
                                           / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_BASIC_INFO_64), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        let cpu = Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1_000_000
            + Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1_000_000
        let now = Date()
        defer { previous = (cpu, now) }
        guard let previous else { return 0 }
        let interval = now.timeIntervalSince(previous.at)
        guard interval > 0.05 else { return 0 }
        return max(0, (cpu - previous.cpu) / interval * 100)
    }
}
