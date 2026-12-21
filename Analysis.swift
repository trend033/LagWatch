import Foundation

struct ImpactWeights {
    private let cpu: Double
    private let gpu: Double
    private let memory: Double

    init(cpuLoad: Double, gpuLoad: Double?, pressure: Int32) {
        let cores = Double(ProcessInfo.processInfo.activeProcessorCount)
        let ram = Double(ProcessInfo.processInfo.physicalMemory) / 1073741824
        let cpuBusy = min(1, max(0, cpuLoad / 100))
        let gpuBusy = min(1, max(0, (gpuLoad ?? 0) / 100))
        // CPU is reported per core. GPU shares divide only the measured busy time.
        cpu = (0.15 + 0.85 * cpuBusy * cpuBusy) / cores
        gpu = gpuBusy * (0.15 + 0.85 * gpuBusy * gpuBusy)
        let memoryWeight = pressure >= 4 ? 1.0 : (pressure >= 2 ? 0.75 : 0.08)
        memory = 100 * memoryWeight / ram
    }

    func score(_ task: Task, previous: Task?) -> Double {
        let current = task.cpu * cpu + task.gpu * gpu + task.memory * memory
        guard let previous, previous.id == task.id else { return current }
        // Smooth three-second samples so sustained load outranks a short spike.
        return previous.impact * 0.6 + current * 0.4
    }
}

enum Metric: String, CaseIterable {
    case cpu = "CPU", gpu = "GPU", memory = "内存"
    func value(_ task: Task) -> Double {
        switch self {
        case .cpu: return task.cpu
        case .gpu: return task.gpu
        case .memory: return task.memory
        }
    }
    func format(_ value: Double) -> String {
        if self == .memory { return value < 1 ? String(format: "%.0f MB", value * 1024) : String(format: "%.1f GB", value) }
        return String(format: "%.0f%%", value)
    }
}

struct SimulatorDevice {
    let manager: Identity
    let udid: UUID
    let name: String

    static func resolve(_ task: Task) -> SimulatorDevice? {
        guard task.name == "launchd_sim", task.owner == getuid(), task.id.started > 0 else { return nil }
        // launchd_sim receives the device's bootstrap plist as a launch argument.
        var mib = [CTL_KERN, KERN_PROCARGS2, task.pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0 else { return nil }
        let argc = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard argc >= 2 else { return nil }
        let arguments = bytes.prefix(size).dropFirst(4).split(separator: 0).dropFirst().prefix(argc)
        let suffix = "/data/var/run/launchd_bootstrap.plist"
        guard let path = arguments.lazy.map({ String(decoding: $0, as: UTF8.self) }).first(where: { $0.hasSuffix(suffix) }) else { return nil }
        let folder = URL(fileURLWithPath: String(path.dropLast(suffix.count)))
        guard let uuid = UUID(uuidString: folder.lastPathComponent),
              let data = try? Data(contentsOf: folder.appendingPathComponent("device.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let identifier = info["UDID"] as? String, UUID(uuidString: identifier) == uuid,
              let name = info["name"] as? String else { return nil }
        return SimulatorDevice(manager: task.id, udid: uuid, name: name)
    }

    func shutdownCommand() throws -> Process {
        guard let task = Task.read(manager.pid), task.id == manager,
              Self.resolve(task)?.udid == udid else { throw StopError("模拟器已变化，请重新选择。") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["simctl", "shutdown", udid.uuidString]
        return process
    }
}

struct Program: Identifiable {
    let id: String
    let name: String
    let root: Identity?
    var device: SimulatorDevice?
    var tasks: [Task] = []
    var cpu = 0.0, gpu = 0.0, memory = 0.0, impact = 0.0
    func value(_ metric: Metric) -> Double {
        switch metric {
        case .cpu: return cpu
        case .gpu: return gpu
        case .memory: return memory
        }
    }
    mutating func add(_ task: Task) {
        tasks.append(task)
        cpu += task.cpu
        gpu += task.gpu
        memory += task.memory
        impact += task.impact
    }
}

final class Grouping {
    private var labels: [String: String] = [:]
    private var devices: [Identity: SimulatorDevice] = [:]

    private func program(_ task: Task, _ all: [pid_t: Task]) -> Program {
        var root = task
        var simulator = false
        for _ in 0..<24 {
            if root.name == "launchd_sim" { simulator = true; break }
            if root.name == "Google Chrome" || root.name == "WeChatAppEx" || root.name == "Runner" { break }
            guard let parent = all[root.parent], parent.pid > 1, parent.id.started <= root.id.started else { break }
            if root.name.hasPrefix("Google Chrome He"), parent.name == "Google Chrome" {
                root = parent
                break
            }
            if !root.path.contains(".app/") || !parent.path.contains(".app/") { break }
            if root.path.components(separatedBy: ".app/").first != parent.path.components(separatedBy: ".app/").first { break }
            root = parent
        }
        var name = root.name
        if root.name == "Google Chrome" {
            let developer = root.parent > 1
            name = all[root.parent]?.name.contains("chrome-devtools") == true ? "Chrome · 开发工具" : "Google Chrome"
            if developer {
                var cursor = root.parent
                for _ in 0..<8 {
                    guard let ancestor = all[cursor] else { break }
                    if ancestor.name.lowercased().contains("codex") { name = "Chrome · Codex"; break }
                    cursor = ancestor.parent
                }
            }
        } else if root.name == "WeChatAppEx" {
            name = "微信 · 小程序"
        } else if root.path.contains("/CoreSimulator/Devices/"), root.path.contains("/Bundle/Application/") {
            if labels[root.path] == nil {
                let app = (root.path as NSString).deletingLastPathComponent
                let plist = NSDictionary(contentsOfFile: app + "/Info.plist")
                labels[root.path] = (plist?["CFBundleDisplayName"] as? String) ?? root.name
            }
            name = (labels[root.path] ?? root.name) + " · 模拟器"
        } else if ["SimMetalHost", "SimRenderServer"].contains(root.name) {
            return Program(id: "sim.graphics", name: "iOS 模拟器 · 渲染", root: nil)
        } else if let manager = simulator ? root : all[root.parent], manager.name == "launchd_sim" {
            let device = devices[manager.id]
            let name = device.map { "\($0.name) · 模拟器" } ?? "iOS 模拟器 · 系统"
            return Program(id: "sim.\(manager.pid)-\(manager.id.started)", name: name, root: manager.id, device: device)
        } else if root.name == "ChatGPT" { name = "ChatGPT / Codex" }
        else if root.name == "WindowServer" { name = "WindowServer · 窗口合成" }
        return Program(id: "\(root.pid)-\(root.id.started)", name: name, root: root.id)
    }

    func programs(_ all: [pid_t: Task]) -> [Program] {
        devices = devices.filter { all[$0.key.pid]?.id == $0.key }
        for task in all.values where task.name == "launchd_sim" && devices[task.id] == nil {
            devices[task.id] = SimulatorDevice.resolve(task)
        }
        var groups: [String: Program] = [:]
        for task in all.values {
            let group = program(task, all)
            groups[group.id, default: group].add(task)
        }
        return Array(groups.values)
    }
}

struct Finding {
    let metric: Metric
    let name: String
    let evidence: String
    let date = Date()
}

struct Recommendation: Identifiable {
    let id: Identity
    let groupID: String
    let name: String
    let reason: String
    let impact: Double
}

struct CleanupAdvisor {
    // Keep only contributions to resources that were under pressure at sample time.
    private struct Contribution {
        var cpu = 0.0
        var gpu = 0.0
        var memory = 0.0

        init(_ group: Program, reading: Reading) {
            if reading.cpu >= 75 { cpu = group.cpu }
            if reading.measuredGPU, (reading.gpu ?? 0) >= 75 { gpu = group.gpu }
            if reading.pressure >= 2 { memory = group.memory }
        }

        func value(_ metric: Metric) -> Double {
            switch metric {
            case .cpu: return cpu
            case .gpu: return gpu
            case .memory: return memory
            }
        }
    }

    private var samples: [[Identity: Contribution]] = []
    private let cores = Double(ProcessInfo.processInfo.activeProcessorCount)
    private let ram = Double(ProcessInfo.processInfo.physicalMemory) / 1073741824
    var ready: Bool { samples.count == 5 }

    mutating func update(_ reading: Reading, groups: [Program], foreground: pid_t?) -> [Recommendation] {
        guard reading.ready else { samples.removeAll(); return [] }
        var current: [Identity: Contribution] = [:]
        let simulatorActive = foreground.flatMap { reading.tasks[$0] }?.name == "Simulator"
        for group in groups {
            guard let id = group.root, let root = reading.tasks[id.pid], root.id == id,
                  root.canStop || (group.device != nil && !simulatorActive),
                  !root.path.hasPrefix("/usr/"), !root.path.hasPrefix("/bin/"),
                  !root.path.hasPrefix("/sbin/"), !root.path.hasPrefix("/Library/Apple/"),
                  !group.tasks.contains(where: { $0.pid == foreground }) else { continue }
            let load = Contribution(group, reading: reading)
            if load.cpu > 0 || load.gpu > 0 || load.memory > 0 { current[id] = load }
        }
        samples.append(current)
        if samples.count > 5 { samples.removeFirst() }
        guard ready else { return [] }

        var result: [Recommendation] = []
        for group in groups {
            guard let id = group.root, let latest = current[id] else { continue }
            var reasons: [String] = []
            var impact = 0.0
            for metric in Metric.allCases {
                // CPU uses 100% per core. Compare shares of machine capacity across metrics.
                let capacity: Double
                let minimum: Double
                switch metric {
                case .cpu: capacity = 100 * cores; minimum = max(50, capacity * 0.05)
                case .gpu: capacity = 100; minimum = 10
                case .memory: capacity = ram; minimum = max(0.5, ram * 0.05)
                }
                guard latest.value(metric) >= minimum else { continue }
                let values = samples.map { $0[id]?.value(metric) ?? 0 }.sorted()
                // At least four of five samples must qualify, including the latest.
                guard values[1] >= minimum else { continue }
                let median = values[2]
                let label = metric == .gpu ? "GPU 时间" : metric.rawValue
                reasons.append("\(label) \(metric.format(median))")
                impact += median / capacity
            }
            if !reasons.isEmpty {
                result.append(Recommendation(id: id, groupID: group.id, name: group.name,
                                             reason: reasons.joined(separator: " · "), impact: impact))
            }
        }
        result.sort { $0.impact == $1.impact ? $0.id.pid < $1.id.pid : $0.impact > $1.impact }
        return Array(result.prefix(5))
    }
}

struct Detector {
    private var streak: [Metric: Int] = [:]
    mutating func update(_ reading: Reading, groups: [Program]) -> [Finding] {
        guard reading.ready else { streak.removeAll(); return [] }
        let order: [Metric] = reading.pressure == 4 ? [.memory, .gpu, .cpu] : [.gpu, .cpu, .memory]
        var findings: [Finding] = []
        for metric in order {
            let busy: Bool
            switch metric {
            case .gpu: busy = (reading.gpu ?? 0) >= 80
            case .cpu: busy = reading.cpu >= 80
            case .memory: busy = reading.pressure >= 2
            }
            streak[metric] = busy ? (streak[metric] ?? 0) + 1 : 0
            guard streak[metric, default: 0] >= 3 else { continue }
            let top = groups.max { $0.value(metric) < $1.value(metric) }
            guard let top, top.value(metric) > 0 else {
                findings.append(Finding(metric: metric, name: "来源待确认", evidence: "\(metric.rawValue) 持续偏高"))
                continue
            }
            let evidence: String
            switch metric {
            case .cpu: evidence = "CPU 占用 \(metric.format(top.cpu))（单核为 100%）"
            case .gpu: evidence = "占可测 GPU 时间的 \(metric.format(top.gpu))"
            case .memory: evidence = "内存压力\(reading.pressureName)，占用 \(metric.format(top.memory))"
            }
            findings.append(Finding(metric: metric, name: top.name, evidence: evidence))
        }
        return findings
    }
}

extension Task {
    var canStop: Bool {
        guard owner == getuid(), pid > 1, pid != getpid(), id.started != 0, !path.isEmpty else { return false }
        if ["WindowServer", "launchd", "launchd_sim", "loginwindow", "Finder", "Dock", "SystemUIServer", "SimMetalHost", "SimRenderServer"].contains(name) { return false }
        if path.hasPrefix("/System/") || path.hasPrefix("/usr/libexec/") || path.hasPrefix("/usr/sbin/") { return false }
        if path.contains("/CoreSimulator/") && !path.contains("/Bundle/Application/") { return false }
        return true
    }

    func isCurrent() -> Bool {
        guard let current = Task.read(pid) else { return false }
        return current.id == id && current.path == path && current.owner == owner
    }

    func forceStop() throws {
        guard canStop, isCurrent() else { throw StopError("进程已变化或受保护，请重新选择。") }
        if Darwin.kill(pid, SIGKILL) != 0 {
            throw StopError(String(cString: strerror(errno)))
        }
    }
}

struct StopError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
