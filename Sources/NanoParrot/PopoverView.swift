import SwiftUI
import Charts
import ServiceManagement
import NanoParrotCore

private func ms(_ value: Double?) -> String {
    guard let value else { return "—" }
    return String(format: value < 10 ? "%.1fms" : "%.0fms", value)
}

struct PopoverView: View {
    @ObservedObject var model: Monitor
    @State private var expanded = false

    var body: some View {
        VStack(spacing: 12) {
            Header(model: model, metrics: model.metrics)
            VStack(spacing: 0) {
                ForEach(Layer.allCases, id: \.self) { layer in
                    if layer != .gateway { Divider() }
                    row(layer)
                }
            }
            .padding(.horizontal, 10)
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
            Trends(model: model)
            Divider()
            HStack {
                Button { expanded.toggle() } label: {
                    Label(expanded ? "收起设置" : "设置", systemImage: "gearshape")
                }
                Spacer()
                Button("退出 NanoParrot") { NSApp.terminate(nil) }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            if expanded { SettingsStrip(model: model) }
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .padding(14)
        .frame(width: 358)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ layer: Layer) -> some View {
        let reading = model.readings[layer]
        return HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 3) {
                Text(layer.name).fontWeight(.medium)
                Text(reading?.target ?? "探测中").foregroundStyle(.secondary)
                    .font(.caption).lineLimit(1).truncationMode(.middle).help(reading?.target ?? "")
            }
            Spacer(minLength: 0)
            if let m = reading?.measurement {
                Text(ms(m.avgLatencyMs))
                Text("±\(ms(m.jitterMs))").foregroundStyle(.secondary).help("抖动（标准差）")
                Text(String(format: "%.0f%%", m.loss))
                    .foregroundStyle(m.loss >= 20 ? Color.red : (m.loss > 0 ? Color.orange : .secondary))
                    .frame(minWidth: 36, alignment: .trailing).help("丢包率")
            }
        }
        .padding(.vertical, 8)
    }
}

private struct Header: View {
    @ObservedObject var model: Monitor
    @ObservedObject var metrics: LiveMetrics

    var body: some View {
        let verdict = NetworkVerdict(model.readings)
        let color: Color = model.readings.isEmpty ? .secondary :
            (verdict.severity == .healthy ? .green : verdict.severity == .critical ? .red : .orange)
        let label = model.readings.isEmpty ? "探测中" : verdict.alert.isEmpty ? "全部正常" : verdict.alert
        return HStack(spacing: 6) {
            Text(label).fontWeight(.semibold)
                .padding(.vertical, 5).padding(.horizontal, 8)
                .background(color.opacity(0.18), in: Capsule())
            Spacer(minLength: 0)
            Text("CPU \(Int(metrics.cpu.rounded()))%")
            Text("↓\(DisplayMode.speed(metrics.download)) ↑\(DisplayMode.speed(metrics.upload))")
                .help("下载与上传速率（字节/秒）")
            Button { model.refresh(manual: true) } label: {
                Image(systemName: "arrow.clockwise")
                    .symbolEffect(.pulse, isActive: model.busy)
            }
            .disabled(model.busy).buttonStyle(.plain).help("立即刷新")
        }
        .lineLimit(1).minimumScaleFactor(0.8)
    }
}

private struct Trends: View {
    @ObservedObject var model: Monitor

    var body: some View {
        VStack(spacing: 9) {
            HStack(spacing: 6) {
                ForEach(Layer.allCases, id: \.self) { item in
                    Button {
                        model.layer = item
                    } label: {
                        Text(item.label)
                            .fontWeight(model.layer == item ? .semibold : .regular)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .background(
                                model.layer == item ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.1),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            Picker("时段", selection: $model.window) {
                ForEach(HistoryWindow.allCases, id: \.self) { Text($0.name).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            if model.historyError {
                Text("本地历史读写失败").frame(height: 110)
            } else if model.buckets.isEmpty {
                Text("此时段暂无采样").foregroundStyle(.secondary).frame(height: 110)
            } else {
                plot
                summary
            }
        }
    }

    private var plot: some View {
        let start = model.end.addingTimeInterval(-Double(model.window.rawValue))
        let maxLatency = model.buckets.compactMap(\.average).max() ?? 0
        let scale = max(model.layer.chartMinScale, (maxLatency * 1.15).rounded(.up))
        return Chart {
            if scale >= model.layer.warningLimit {
                RuleMark(y: .value("告警阈值", model.layer.warningLimit))
                    .foregroundStyle(Color.orange.opacity(0.45))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
            ForEach(model.buckets, id: \.date) { bucket in
                if bucket.loss > 0 {
                    BarMark(x: .value("时间", bucket.date), y: .value("丢包率", bucket.loss * scale / 100),
                            width: .fixed(2))
                        .foregroundStyle(.red.opacity(0.65))
                        .accessibilityValue("\(bucket.loss.formatted())%")
                }
                if let latency = bucket.average {
                    LineMark(x: .value("时间", bucket.date), y: .value("延迟", latency))
                        .foregroundStyle(.blue).lineStyle(StrokeStyle(lineWidth: 1.6))
                    PointMark(x: .value("时间", bucket.date), y: .value("延迟", latency))
                        .foregroundStyle(.blue).symbolSize(model.buckets.count < 6 ? 15 : 3)
                }
            }
        }
        .chartXScale(domain: start...model.end)
        .chartYScale(domain: 0...scale)
        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) {
                AxisGridLine()
                AxisValueLabel().foregroundStyle(.blue)
            }
            AxisMarks(position: .trailing, values: [0.0, scale]) { tick in
                AxisValueLabel { Text(tick.index == 0 ? "0%" : "100%").foregroundStyle(.red) }
            }
        }
        .frame(height: 96)
    }

    private var summary: some View {
        let data = model.buckets
        let responses = data.reduce(0) { $0 + $1.responses }
        let total = data.reduce(0.0) { $0 + ($1.average ?? 0) * Double($1.responses) }
        let loss = data.reduce(0.0) { $0 + $1.loss * Double($1.samples) }
        let count = data.reduce(0) { $0 + $1.samples }
        return HStack {
            Text("均值 " + ms(responses > 0 ? total / Double(responses) : nil)).foregroundStyle(.blue)
            Spacer()
            Text("最高 " + ms(data.compactMap(\.maximum).max()))
            Spacer()
            Text(String(format: "丢包 %.1f%%", loss / Double(max(1, count)))).foregroundStyle(.red)
        }.font(.caption)
    }
}

private struct SettingsStrip: View {
    @ObservedObject var model: Monitor
    @AppStorage("display") private var display = DisplayMode.iconOnlyAlertOnIssue
    @State private var direct = UserDefaults.standard.string(forKey: "directHost") ?? NetworkProber.defaultHost
    @State private var mode = ProxyChoice(rawValue: UserDefaults.standard.string(forKey: "proxyMode") ?? "") ?? .systemAuto
    @State private var host = UserDefaults.standard.string(forKey: "proxyHost") ?? ""
    @State private var port = UserDefaults.standard.string(forKey: "proxyPort") ?? ""
    @State private var login = SMAppService.mainApp.status == .enabled
    @State private var message = ""

    private var valid: Bool {
        NetworkProber.validSettings(direct: direct, manual: mode == .manual, host: host, port: port)
    }

    var body: some View {
        VStack(spacing: 8) {
            Picker("菜单栏", selection: $display) {
                ForEach(DisplayMode.allCases, id: \.self) { Text($0.name).tag($0) }
            }
            .pickerStyle(.segmented)
            .onChange(of: display) { model.onUpdate?() }
            HStack {
                Text("直连目标")
                TextField("主机或 IPv4 地址", text: $direct)
            }
            Picker("系统代理", selection: $mode) {
                ForEach(ProxyChoice.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            if mode == .manual {
                HStack {
                    TextField("HTTP 代理主机", text: $host)
                    TextField("端口", text: $port).frame(width: 70)
                }
            }
            HStack {
                Toggle("登录时启动", isOn: Binding(get: { login }, set: setLogin))
                Spacer()
                Button("应用探测设置") {
                    let cleanDirect = direct.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleanPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
                    direct = cleanDirect
                    host = cleanHost
                    port = cleanPort
                    let prefs = UserDefaults.standard
                    prefs.set(cleanDirect, forKey: "directHost")
                    prefs.set(mode.rawValue, forKey: "proxyMode")
                    if mode == .manual {
                        prefs.set(cleanHost, forKey: "proxyHost")
                        prefs.set(Int(cleanPort), forKey: "proxyPort")
                    }
                    model.refresh(manual: true)
                }.disabled(!valid || model.busy)
            }
            if !valid { Text("请检查主机和端口").foregroundStyle(.orange) }
            if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
        }
        .controlSize(.small)
    }

    private func setLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled { try service.register() }
            else { try service.unregister() }
            message = service.status == .requiresApproval ? "请在系统设置的登录项中批准" : ""
        } catch {
            message = "无法更改登录项，请检查系统设置"
        }
        login = service.status == .enabled
    }
}
