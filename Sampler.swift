import Foundation
import IOKit

struct Identity: Hashable {
    let pid: pid_t
    let started: UInt64
}

struct Task: Identifiable {
    let id: Identity
    let parent: pid_t
    let owner: uid_t
    let path: String
    let name: String
    let total: UInt64
    let memory: Double
    var cpu = 0.0
    var gpu = 0.0
    var impact = 0.0
    var pid: pid_t { id.pid }

    static func read(_ pid: pid_t, previous: Task? = nil) -> Task? {
        var info = ProcessReading()
        guard pid > 0, readProcess(pid, &info) else { return nil }
        let key = Identity(pid: pid, started: info.started)
        let path: String
        let name: String
        if let previous, previous.id == key {
            path = previous.path
            name = previous.name
        } else {
            var buf = [CChar](repeating: 0, count: 4096)
            if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 {
                path = String(cString: buf)
                let executable = (path as NSString).lastPathComponent
                if executable == "node", proc_name(pid, &buf, UInt32(buf.count)) > 0 {
                    name = String(cString: buf)
                } else { name = executable }
            } else {
                path = ""
                name = proc_name(pid, &buf, UInt32(buf.count)) > 0 ? String(cString: buf) : "PID \(pid)"
            }
        }
        return Task(id: key, parent: info.parent, owner: info.owner, path: path,
                    name: name, total: info.cpu, memory: Double(info.bytes) / 1073741824)
    }
}

private struct Graphics {
    var load: Double?
    var names: [pid_t: String] = [:]
    var times: [UInt64: (pid: pid_t, time: UInt64)] = [:]

    init() {
        let device = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"))
        guard device != 0 else { return }
        defer { IOObjectRelease(device) }
        let stats = IORegistryEntryCreateCFProperty(device, "PerformanceStatistics" as CFString, nil, 0)?.takeRetainedValue() as? [String: Any]
        load = (stats?["Device Utilization %"] as? NSNumber)?.doubleValue
        var children: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(device, kIOServicePlane, &children) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(children) }
        while true {
            let client = IOIteratorNext(children)
            if client == 0 { break }
            defer { IOObjectRelease(client) }
            var properties: Unmanaged<CFMutableDictionary>?
            var key: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(client, &key) == KERN_SUCCESS,
                  IORegistryEntryCreateCFProperties(client, &properties, nil, 0) == KERN_SUCCESS,
                  let values = properties?.takeRetainedValue() as? [String: Any],
                  let creator = values["IOUserClientCreator"] as? String,
                  let token = creator.split(separator: ",").first,
                  let pid = pid_t(token.dropFirst(4)),
                  let queues = values["AppUsage"] as? [[String: Any]] else { continue }
            names[pid] = String(creator.dropFirst(token.count + 2))
            let time = queues.reduce(UInt64(0)) { $0 + (($1["accumulatedGPUTime"] as? NSNumber)?.uint64Value ?? 0) }
            times[key] = (pid, time)
        }
    }

    func shares(since previous: Graphics) -> [pid_t: Double] {
        var deltas: [pid_t: Double] = [:]
        for (key, item) in times {
            guard let old = previous.times[key], item.pid == old.pid, item.time > old.time else { continue }
            deltas[item.pid, default: 0] += Double(item.time - old.time)
        }
        let total = deltas.values.reduce(0, +)
        return deltas.mapValues { $0 / total * 100 }
    }
}

struct Reading {
    var cpu = 0.0
    var gpu: Double?
    var used = 0.0
    var swap = 0.0
    var diskAvailableBytes: Int?
    var diskTotalBytes: Int?
    var pressure: Int32 = -1
    var measuredGPU = false
    var tasks: [pid_t: Task] = [:]
    var ready = false
    var pressureName: String {
        switch pressure {
        case 1: return "正常"
        case 2: return "偏高"
        case 4: return "严重"
        default: return "未知"
        }
    }
}

final class Sampler {
    private let tickNS: Double = {
        var scale = mach_timebase_info_data_t()
        mach_timebase_info(&scale)
        return Double(scale.numer) / Double(scale.denom)
    }()
    private var oldSystem = SystemReading()
    private var oldGPU: Graphics?
    private var oldTasks: [pid_t: Task] = [:]
    private var timestamp = 0.0

    func sample() -> Reading {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - timestamp
        let sys = readSystem()
        let startupVolume = URL(fileURLWithPath: "/")
        let disk = try? startupVolume.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey])
        let graphics = Graphics()
        let ready = oldGPU != nil && elapsed > 0 && elapsed < 15
        let shares = ready ? graphics.shares(since: oldGPU!) : [:]
        let active = Double(sys.user &- oldSystem.user) + Double(sys.system &- oldSystem.system) + Double(sys.nice &- oldSystem.nice)
        let ticks = active + Double(sys.idle &- oldSystem.idle)
        let cpu = ready && ticks > 0 ? active * 100 / ticks : 0
        let weights = ImpactWeights(cpuLoad: cpu, gpuLoad: graphics.load, pressure: sys.pressure)
        var tasks: [pid_t: Task] = [:]
        let capacity = max(2048, Int(proc_listallpids(nil, 0)) + 256)
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.stride))
        for pid in pids.prefix(max(0, Int(count))) {
            let old = oldTasks[pid]
            guard var task = Task.read(pid, previous: old) else { continue }
            if ready, let old, old.id == task.id, task.total >= old.total {
                task.cpu = Double(task.total - old.total) * tickNS / (elapsed * 10_000_000)
                task.gpu = shares[pid] ?? 0
            }
            task.impact = weights.score(task, previous: ready ? old : nil)
            tasks[pid] = task
        }
        // IORegistry also reports GPU clients whose task counters require privileges.
        for (pid, share) in shares where tasks[pid] == nil {
            var task = Task(id: Identity(pid: pid, started: 0), parent: 0, owner: .max,
                            path: "", name: graphics.names[pid] ?? "PID \(pid)", total: 0,
                            memory: 0, gpu: share)
            task.impact = weights.score(task, previous: nil)
            tasks[pid] = task
        }
        timestamp = now
        oldTasks = tasks
        oldSystem = sys
        oldGPU = graphics
        return Reading(cpu: cpu, gpu: graphics.load, used: Double(sys.used) / 1073741824,
                       swap: Double(sys.swap) / 1073741824, diskAvailableBytes: disk?.volumeAvailableCapacity,
                       diskTotalBytes: disk?.volumeTotalCapacity,
                       pressure: sys.pressure,
                       measuredGPU: !shares.isEmpty, tasks: tasks, ready: ready)
    }
}
