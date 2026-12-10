import Darwin
import Foundation
import IOKit
import Metal
import Observation

@MainActor
@Observable
public final class SystemPerformanceMonitor {
    public static let shared = SystemPerformanceMonitor()

    public var cpuPercent: Double = 0.0
    public var gpuPercent: Double = 0.0
    public var npuPercent: Double = 0.0
    public var memoryMB: Double = 0.0
    public var gpuAllocatedMB: Double = 0.0
    public var gpuName: String = "Apple Silicon GPU"
    public var lastRenderMs: Double = 0.0
    public var npuStatus: String = "閒置 (待機)"
    public var lastNpuMs: Double = 0.0
    public var npuActive: Bool = false

    private var timerTask: Task<Void, Never>?
    private var lastNpuActiveDate: Date = .distantPast

    private init() {
        if let dev = ImagePipeline.shared.metalDevice {
            self.gpuName = dev.name
        }
    }

    public func markNpuInference(durationMs: Double) {
        lastNpuMs = durationMs
        lastNpuActiveDate = Date()
        npuPercent = 100.0
    }

    public func startMonitoring() {
        guard timerTask == nil else { return }
        timerTask = Task {
            while !Task.isCancelled {
                sample()
                try? await Task.sleep(for: .milliseconds(800))
            }
        }
    }

    public func stopMonitoring() {
        timerTask?.cancel()
        timerTask = nil
    }

    public func sample() {
        cpuPercent = Self.processCPUUsagePercent()
        gpuPercent = Self.appleSiliconGPUUtilizationPercent()
        memoryMB = Self.processMemoryFootprintMB()
        if let dev = ImagePipeline.shared.metalDevice {
            gpuAllocatedMB = Double(dev.currentAllocatedSize) / (1024.0 * 1024.0)
        }

        if npuActive {
            npuPercent = 100.0
        } else {
            let elapsed = Date().timeIntervalSince(lastNpuActiveDate)
            if elapsed < 2.5 {
                npuPercent = max(0, (1.0 - elapsed / 2.5) * 100.0)
            } else {
                npuPercent = 0.0
            }
        }
    }

    private static func appleSiliconGPUUtilizationPercent() -> Double {
        let matching = IOServiceMatching("IOAccelerator")
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return 0
        }
        defer { IOObjectRelease(iterator) }

        var entry = IOIteratorNext(iterator)
        while entry != 0 {
            defer { IOObjectRelease(entry); entry = IOIteratorNext(iterator) }
            var propsRef: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(entry, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let dict = propsRef?.takeRetainedValue() as? [String: Any],
               let stats = dict["PerformanceStatistics"] as? [String: Any] {
                if let util = stats["Device Utilization %"] as? Double {
                    return util
                }
                if let util = stats["Device Utilization %"] as? Int {
                    return Double(util)
                }
                if let util = stats["Renderer Utilization %"] as? Int {
                    return Double(util)
                }
            }
        }
        return 0
    }

    private static func processMemoryFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    private static func processCPUUsagePercent() -> Double {
        var threadList: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threadList, &threadCount) == KERN_SUCCESS,
              let threads = threadList else {
            return 0
        }
        defer {
            let size = vm_size_t(Int(threadCount) * MemoryLayout<thread_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: threads), size)
        }

        var totalCPU: Double = 0
        for i in 0..<Int(threadCount) {
            var info = thread_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    thread_info(threads[i], thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
                }
            }
            if kr == KERN_SUCCESS && (info.flags & TH_FLAGS_IDLE) == 0 {
                totalCPU += Double(info.cpu_usage) / Double(TH_USAGE_SCALE) * 100.0
            }
        }
        return totalCPU
    }
}
