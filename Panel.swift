import SwiftUI

struct Snapshot {
    var reading = Reading()
    var groups: [Program] = []
    var recommendations: [Recommendation] = []
    var advisorReady = false
    var findings: [Finding] = []
    var last: Finding?
    var history: [[Double]] = [[], [], []]
}

final class Monitor: ObservableObject {
    @Published var state = Snapshot()
    @Published private(set) var shuttingDown: Set<UUID> = []
    @Published var feedback = ""
    var changed: ((Snapshot) -> Void)?
    private let queue = DispatchQueue(label: "LagWatch.sampling", qos: .utility)
    private let sampler = Sampler()
    private let grouping = Grouping()
    private var detector = Detector()
    private var advisor = CleanupAdvisor()
    private var snapshot = Snapshot()
    private var timer: DispatchSourceTimer?

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .seconds(3), leeway: .milliseconds(300))
        timer.setEventHandler { [weak self] in autoreleasepool { self?.refresh() } }
        self.timer = timer
        timer.resume()
    }

    func shutdown(_ device: SimulatorDevice) {
        guard shuttingDown.insert(device.udid).inserted else { return }
        feedback = "正在关闭 \(device.name)…"
        DispatchQueue.global(qos: .userInitiated).async {
            let message: String
            do {
                let command = try device.shutdownCommand()
                try command.run()
                command.waitUntilExit()
                guard command.terminationStatus == 0 else {
                    throw StopError("\(device.name) 关机失败，simctl 退出码 \(command.terminationStatus)")
                }
                message = "已关闭 \(device.name)"
            } catch { message = error.localizedDescription }
            DispatchQueue.main.async {
                self.shuttingDown.remove(device.udid)
                self.feedback = message
            }
        }
    }

    private func refresh() {
        let data = sampler.sample()
        snapshot.reading = data
        snapshot.groups = grouping.programs(data.tasks)
        let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier
        snapshot.recommendations = advisor.update(data, groups: snapshot.groups, foreground: foreground)
        snapshot.advisorReady = advisor.ready
        snapshot.findings = detector.update(data, groups: snapshot.groups)
        if let first = snapshot.findings.first { snapshot.last = first }
        if data.ready {
            let memory = data.used * 1073741824 / Double(ProcessInfo.processInfo.physicalMemory) * 100
            for (index, value) in [data.cpu, data.gpu ?? 0, memory].enumerated() {
                snapshot.history[index] = Array(snapshot.history[index].suffix(39)) + [value]
            }
        }
        let next = snapshot
        DispatchQueue.main.async {
            self.state = next
            self.changed?(next)
        }
    }
}

struct Sparkline: View {
    let values: [Double]
    let tint: Color
    var body: some View {
        Canvas { context, size in
            guard !values.isEmpty else { return }
            var path = Path()
            for (i, value) in values.enumerated() {
                let x = size.width * CGFloat(i + 40 - values.count) / 39
                let point = CGPoint(x: x, y: size.height * (1 - min(100, value) / 100))
                if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            context.stroke(path, with: .color(tint), lineWidth: 1.7)
            path.addLine(to: CGPoint(x: size.width, y: size.height))
            path.addLine(to: CGPoint(x: size.width * CGFloat(40 - values.count) / 39, y: size.height))
            context.fill(path, with: .color(tint.opacity(0.12)))
        }.frame(height: 23).padding(.vertical, 2)
    }
}

struct Panel: View {
    @ObservedObject var monitor: Monitor
    @State private var sort: Metric? // nil sorts by combined impact.
    @State private var query = ""
    @State private var selection: Program?
    @State private var showCleanup = true
    private var feedback: String {
        get { monitor.feedback }
        nonmutating set { monitor.feedback = newValue }
    }
    @State private var pinnedTaskOrder: [Identity] = []
    // Freeze positions across samples, including rows whose processes exit during hover.
    @State private var hoverSnapshot: Snapshot?
    private var state: Snapshot { monitor.state }
    private var ranking: Snapshot { hoverSnapshot ?? state }
    private var selected: Program? { state.groups.first { $0.id == selection?.id } }
    private let colors: [Color] = [.blue, .teal, .indigo]

    private func taskPrecedes(_ a: Task, _ b: Task) -> Bool {
        let left = sort?.value(a) ?? a.impact
        let right = sort?.value(b) ?? b.impact
        return left == right ? a.pid < b.pid : left > right
    }

    private func chooseMetric(_ key: Metric?) {
        sort = key
        if selection == nil { showCleanup = false }
        hoverSnapshot = nil
        if let selected {
            pinnedTaskOrder = selected.tasks.sorted(by: taskPrecedes).map(\.id)
        }
    }

    private var visible: [Program] {
        let key = sort
        let term = query.trimmingCharacters(in: .whitespaces)
        return ranking.groups.filter { program in
            term.isEmpty || program.name.localizedCaseInsensitiveContains(term) ||
            (program.device != nil && "iOS 模拟器".localizedCaseInsensitiveContains(term)) || program.tasks.contains {
                $0.name.localizedCaseInsensitiveContains(term) || String($0.pid) == term
            }
        }.sorted { a, b in
            let x = key.map { a.value($0) } ?? a.impact
            let y = key.map { b.value($0) } ?? b.impact
            return x == y ? a.id < b.id : x > y
        }
    }

    private var summary: some View {
        let r = state.reading
        let values = [r.ready ? Metric.cpu.format(r.cpu) : "—", r.gpu.map(Metric.gpu.format) ?? "—", r.pressureName]
        return HStack(spacing: 18) {
            ForEach(Array(Metric.allCases.enumerated()), id: \.offset) { i, kind in
                Button {
                    chooseMetric(kind)
                } label: {
                    VStack(spacing: 5) {
                        HStack {
                            Text(kind == .memory ? "内存压力" : kind.rawValue).foregroundStyle(.secondary)
                            Spacer(minLength: 2)
                            Text(values[i]).font(.system(size: 15, weight: .semibold)).monospacedDigit()
                        }
                        Sparkline(values: state.history[i], tint: colors[i])
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).help("按\(kind.rawValue)排序")
            }
        }
    }

    @ViewBuilder private var diagnosis: some View {
        if !ranking.findings.isEmpty {
            ForEach(ranking.findings, id: \.metric) { item in
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(item.metric.rawValue).fontWeight(.medium)
                    Text(item.name).fontWeight(.semibold).lineLimit(1).help(item.name)
                    Spacer(minLength: 2)
                    Text(item.evidence).font(.caption).foregroundStyle(.secondary)
                }
            }
        } else if let last = ranking.last {
            HStack {
                Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
                Text("上次高负载 \(last.date.formatted(date: .omitted, time: .shortened))")
                Text(last.name).bold().lineLimit(1)
                Spacer()
                Text(last.evidence).font(.caption).foregroundStyle(.secondary)
            }
        } else {
            Label(state.reading.ready ? "暂未检测到持续高负载" : "正在采样…", systemImage: "waveform.path.ecg").foregroundStyle(.secondary)
        }
    }

    private func cells(_ impact: Double, _ cpu: Double, _ gpu: Double, _ memory: Double) -> some View {
        HStack(spacing: 5) {
            Text(impact > 0 && impact < 0.1 ? "<0.1" : String(format: "%.1f", impact))
                .foregroundStyle(sort == nil ? Color.primary : Color.secondary)
                .frame(width: 60, alignment: .trailing)
            ForEach(Metric.allCases, id: \.self) { key in
                let value = key == .cpu ? cpu : (key == .gpu ? gpu : memory)
                let missing = (key == .gpu && !state.reading.measuredGPU) || (key == .cpu && !state.reading.ready) || (key == .memory && memory == 0)
                Text(missing ? "—" : key.format(value))
                    .foregroundStyle(key == sort ? Color.primary : Color.secondary)
                    .frame(width: key == .cpu ? 48 : 60, alignment: .trailing)
            }
        }.font(.system(size: 12, design: .rounded)).monospacedDigit()
    }

    private func sortButton(_ title: String, key: Metric?) -> some View {
        Button { chooseMetric(key) } label: {
            HStack(spacing: 2) {
                if key == sort { Image(systemName: "chevron.down").font(.system(size: 9)) }
                Text(title)
            }.frame(width: key == .cpu ? 48 : 60, alignment: .trailing).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(key == sort ? Color.accentColor : Color.secondary)
    }

    private var columns: some View {
        HStack(spacing: 5) {
            Text(selection == nil ? "应用与进程" : "进程 / PID")
            Spacer()
            sortButton("卡顿影响", key: nil)
                .help("根据近期 CPU、GPU、内存占用和系统压力估算。分数越高，影响可能越大。")
            ForEach(Metric.allCases, id: \.self) { key in
                sortButton(key == .gpu ? "GPU 占比" : key.rawValue, key: key)
            }
            Color.clear.frame(width: 50, height: 1)
        }.font(.caption).foregroundStyle(.secondary).padding(.leading, 6).padding(.trailing, 20)
    }

    @ViewBuilder private func stopButton(_ task: Task?, device: SimulatorDevice? = nil) -> some View {
        if let device, device.manager == task?.id {
            let pending = monitor.shuttingDown.contains(device.udid)
            Button(pending ? "关机中" : "关机") { monitor.shutdown(device) }
                .buttonStyle(.borderless).frame(width: 50).disabled(pending)
                .help("关闭模拟器 \(device.name)（\(device.udid.uuidString)）")
        } else if let task, task.canStop {
            Button("结束", role: .destructive) { end(task) }
                .buttonStyle(.borderless).frame(width: 50)
                .help("强制结束 \(task.name)（PID \(String(task.pid))）")
        } else {
            Image(systemName: "lock").foregroundStyle(.secondary).frame(width: 50).help("受保护的进程")
        }
    }

    private func exitedRow(_ name: String) -> some View {
        HStack {
            Text(name).lineLimit(1)
            Spacer()
            Text("已退出").font(.caption)
        }.foregroundStyle(.secondary).padding(.leading, 6).padding(.trailing, 20).frame(height: 44)
            .overlay(alignment: .bottom) { Divider() }
    }

    private func openGroup(_ group: Program) {
        feedback = ""
        pinnedTaskOrder = group.tasks.sorted(by: taskPrecedes).map(\.id)
        selection = group
    }

    private func programRow(_ group: Program) -> some View {
        HStack(spacing: 5) {
            Button { openGroup(group) } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(group.name).fontWeight(.medium).lineLimit(1)
                        Text(verbatim: group.root.map { "PID \($0.pid)  ·  \(group.tasks.count) 个进程" } ?? "\(group.tasks.count) 个进程")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.85)
                    }
                    Spacer(minLength: 1)
                    cells(group.impact, group.cpu, group.gpu, group.memory)
                }.frame(height: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).help(group.name)
            stopButton(group.tasks.first { $0.id == group.root }, device: group.device)
        }.padding(.leading, 6).padding(.trailing, 20).frame(height: 44)
            .overlay(alignment: .bottom) { Divider() }
    }

    private func taskRow(_ task: Task, root: Bool) -> some View {
        HStack(spacing: 5) {
            VStack(alignment: .leading, spacing: 2) {
                Text(task.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text("PID \(String(task.pid))" + (root ? "  ·  主进程" : ""))
                    .font(.caption).foregroundStyle(.secondary)
            }.help(task.path)
            Spacer(minLength: 1)
            cells(task.impact, task.cpu, task.gpu, task.memory)
            stopButton(task)
        }.padding(.leading, 6).padding(.trailing, 20).frame(height: 44)
            .overlay(alignment: .bottom) { Divider() }
    }

    private var cleanupRows: some View {
        let items = ranking.recommendations
        return VStack(alignment: .leading, spacing: 0) {
            if items.isEmpty {
                let idle = ranking.findings.isEmpty && ranking.reading.cpu < 75 &&
                    (ranking.reading.gpu ?? 0) < 75 && ranking.reading.pressure < 2
                VStack(spacing: 8) {
                    Image(systemName: state.advisorReady ? "checkmark.circle" : "clock")
                        .font(.title2).foregroundStyle(.secondary)
                    if !state.advisorReady {
                        Text("正在采样，约 15 秒后给出建议")
                    } else if idle {
                        Text("当前无需清理").fontWeight(.medium)
                        Text("CPU、GPU 和内存压力均未达到推荐阈值").foregroundStyle(.secondary)
                    } else {
                        Text("暂无适合结束的后台进程")
                    }
                }.frame(maxWidth: .infinity).padding(.vertical, 44)
            }
            ForEach(items) { item in
                let active = state.recommendations.first { $0.id == item.id }
                let group = state.groups.first { $0.id == item.groupID }
                HStack(spacing: 8) {
                    if let group, group.root == item.id {
                        Button { openGroup(group) } label: {
                            HStack {
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text(item.name).fontWeight(.semibold).lineLimit(1)
                                        Text(verbatim: "PID \(item.id.pid) · \(group.tasks.count) 个进程")
                                            .font(.caption).foregroundStyle(.secondary).fixedSize()
                                    }
                                    Text(active?.reason ?? "已移出推荐").font(.callout).monospacedDigit().lineLimit(1)
                                }
                                Spacer()
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).help(item.name)
                        if active != nil, let task = state.reading.tasks[item.id.pid], task.id == item.id {
                            stopButton(task, device: group.device)
                        }
                    } else {
                        exitedRow(item.name)
                    }
                }.frame(height: 54).padding(.leading, 6).padding(.trailing, 20)
                    .overlay(alignment: .bottom) { Divider() }
            }
        }
    }

    @ViewBuilder private var list: some View {
        if let selection {
            HStack {
                Button { self.selection = nil; feedback = "" } label: { Image(systemName: "chevron.left") }.help("返回排行")
                Text(selection.name).fontWeight(.semibold).lineLimit(1)
                Spacer()
                if let device = selected?.device {
                    stopButton(state.reading.tasks[device.manager.pid], device: device)
                }
                if selected == nil { Text("进程已退出").foregroundStyle(.secondary) }
            }.frame(height: 26)
        } else {
            Picker("列表", selection: $showCleanup) {
                Text("推荐清理 (\(ranking.recommendations.count))").tag(true)
                Text("全部进程").tag(false)
            }.pickerStyle(.segmented).labelsHidden()
                .onChange(of: showCleanup) { _, cleanup in
                    if cleanup { sort = nil }
                    hoverSnapshot = nil
                    feedback = ""
                }
        }
        if selection == nil && !showCleanup {
            HStack {
                TextField("搜索程序或 PID", text: $query).textFieldStyle(.roundedBorder)
                if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).help("清空搜索") }
            }.frame(height: 26)
        }
        if showCleanup && selection == nil {
            if !ranking.recommendations.isEmpty {
                Text("按影响从高到低 · 近 5 次采样中位数")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else { columns }
        ScrollView {
            LazyVStack(spacing: 0) {
                if selection != nil {
                    if let group = ranking.groups.first(where: { $0.id == selection?.id }) {
                        let rank = Dictionary(uniqueKeysWithValues: pinnedTaskOrder.enumerated().map { ($1, $0) })
                        let rows = group.tasks.sorted { a, b in
                            let left = rank[a.id] ?? Int.max
                            let right = rank[b.id] ?? Int.max
                            if left != right { return left < right }
                            if a.id == group.root || b.id == group.root { return a.id == group.root && a.id != b.id }
                            return taskPrecedes(a, b)
                        }
                        ForEach(rows) { task in
                            if let live = state.reading.tasks[task.pid], live.id == task.id {
                                taskRow(live, root: live.id == group.root)
                            } else {
                                exitedRow(task.name)
                            }
                        }
                    }
                } else if showCleanup {
                    cleanupRows
                } else {
                    let groups = visible
                    let current = Dictionary(uniqueKeysWithValues: state.groups.map { ($0.id, $0) })
                    if groups.isEmpty { Text("没有匹配的进程").foregroundStyle(.secondary).padding() }
                    ForEach(groups) { group in
                        if let live = current[group.id] { programRow(live) }
                        else { exitedRow(group.name) }
                    }
                }
            }
        }.frame(maxHeight: ranking.findings.count > 1 || !feedback.isEmpty ? 264 : 308)
            .clipped().id(selection?.id ?? (showCleanup ? "cleanup" : "list:" + query))
            .onHover { inside in
                let hasRows = selection != nil || !showCleanup || !state.recommendations.isEmpty
                hoverSnapshot = inside && hasRows ? state : nil
            }
    }

    private func end(_ task: Task) {
        do {
            try task.forceStop()
            let pending = "正在结束 \(task.name)（PID \(task.pid)）"
            feedback = pending
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard feedback == pending else { return }
                feedback = task.isCurrent() ? "PID \(task.pid) 仍在运行" : "已结束 \(task.name)（PID \(task.pid)）"
            }
        } catch { feedback = error.localizedDescription }
    }

    private var diskSpace: String {
        guard let bytes = state.reading.diskAvailableBytes else { return "—" }
        let free = Int64(bytes).formatted(.byteCount(style: .file))
        guard let total = state.reading.diskTotalBytes, total > 0 else { return free }
        let fraction = Double(bytes) / Double(total)
        return "\(free)（\(fraction.formatted(.percent.precision(.fractionLength(1))))）"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("LagWatch", systemImage: "waveform.path.ecg").font(.headline)
                Spacer()
                HStack(spacing: 10) {
                    Text("内存已用 \(Metric.memory.format(state.reading.used))")
                    Text("交换 \(Metric.memory.format(state.reading.swap))")
                    Text("硬盘剩余 \(diskSpace)").help("系统盘当前可用空间及其占总容量的比例")
                }.font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.85)
                Button { NSApp.terminate(nil) } label: {
                    Label("退出", systemImage: "power")
                }.buttonStyle(.borderless).help("退出 LagWatch")
            }
            summary
            diagnosis
            Divider()
            list
            if !feedback.isEmpty { Text(feedback).foregroundStyle(.secondary).lineLimit(2) }
            Spacer(minLength: 0)
            Text("CPU 单核为 100%   ·   GPU 占比按可测工作时间计算   ·   内存为估算值")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
    }
}
