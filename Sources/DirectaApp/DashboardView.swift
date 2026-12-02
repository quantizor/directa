import AppKit
import DirectaKit
import SwiftUI

/** The dashboard: sidebar of servers grouped by project; detail tabs for logs
    (live tail with stream/grep filters and jump-to-marker), the event timeline
    (phase lanes per server), and the config editor (optimistic concurrency via
    project.writeConfig, so an IDE save is never clobbered). */
struct DashboardView: View {
    var model: DaemonModel
    @State private var selection: ServerSelection?

    struct ServerSelection: Hashable {
        let name: String
        let project: String
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(model.projects) { project in
                    Section(project.name) {
                        ForEach(project.servers, id: \.server) { server in
                            HStack(spacing: 8) {
                                TallyDot(phase: server.phase)
                                Text(server.server)
                                Spacer()
                                Text(server.phase.rawValue)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .tag(ServerSelection(name: server.server, project: server.project))
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 220)
        } detail: {
            if let selection,
                let server = model.projects.first(where: { $0.path == selection.project })?
                    .servers.first(where: { $0.server == selection.name }) {
                ServerDetail(model: model, server: server)
            } else {
                ContentUnavailableView(
                    "Pick a server", systemImage: "server.rack",
                    description: Text("Logs, timeline, and configuration live here."))
            }
        }
        .onAppear {
            AppFocus.promote()
            Task { await model.refresh() }
        }
    }
}

struct ServerDetail: View {
    var model: DaemonModel
    let server: ServerStatus
    @State private var tab: Tab = .logs

    enum Tab: String, CaseIterable {
        case config = "Config"
        case logs = "Logs"
        case timeline = "Timeline"
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 10) {
                    TallyDot(phase: server.phase)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(server.server).font(.headline)
                        statusText
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    ServerLifecycleControls(
                        model: model, reserveSlot: false, server: server, size: 16)
                    if let url = server.url {
                        Button {
                            openURL(url)
                        } label: {
                            Image(systemName: "safari")
                                .font(.system(size: 13, weight: .semibold))
                                .frame(width: 16, height: 16)
                        }
                        .buttonStyle(.borderless)
                        .help(url)
                        .accessibilityLabel(Text("Open URL"))
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url, forType: .string)
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 12, weight: .semibold))
                                .frame(width: 16, height: 16)
                        }
                        .buttonStyle(.borderless)
                        .help("Copy URL")
                        .accessibilityLabel(Text("Copy URL"))
                    }
                    if let heads = server.heads, !heads.isEmpty {
                        Menu {
                            ForEach(heads.sorted(by: { $0.key < $1.key }), id: \.key) { name, url in
                                Button("\(name) · \(url)") {
                                    openURL(url)
                                }
                            }
                        } label: {
                            Image(systemName: "rectangle.stack")
                                .font(.system(size: 12, weight: .semibold))
                                .frame(width: 16, height: 16)
                        }
                        .menuStyle(.borderlessButton)
                        .frame(width: 22)
                        .help("Open head")
                        .accessibilityLabel(Text("Open head"))
                    }
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting(
                            [URL(fileURLWithPath: server.logPath)])
                    } label: {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(.borderless)
                    .help("Reveal log file")
                    .accessibilityLabel(Text("Reveal log file"))
                    Picker("", selection: $tab) {
                        ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 240)
                    .accessibilityLabel(Text("Detail view"))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            Divider()
            switch tab {
            case .config:
                ConfigEditor(project: server.project)
            case .logs:
                LogsPane(server: server)
            case .timeline:
                TimelinePane(changeCount: model.changeCount, project: server.project)
            }
        }
    }

    /** Uptime ticks on screen with no daemon traffic: it is drawn from the
        start time (status fetch time minus `uptimeSec`), so only a running or
        unhealthy server with a known uptime needs the per-second timeline. */
    @ViewBuilder
    private var statusText: some View {
        if let uptime = server.uptimeSec, server.phase == .running || server.phase == .unhealthy {
            let startedAt = model.statusFetchedAt.addingTimeInterval(-Double(uptime))
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(statusLine(uptimeSec: Int(max(0, context.date.timeIntervalSince(startedAt)))))
            }
        } else {
            Text(statusLine(uptimeSec: nil))
        }
    }

    private func statusLine(uptimeSec: Int?) -> String {
        var parts: [String] = [server.phase.rawValue]
        if let pid = server.pid {
            parts.append("pid \(pid)")
        }
        if let port = server.displayPort {
            parts.append("port \(port)")
        }
        if let uptimeSec {
            parts.append(Self.formatUptime(uptimeSec))
        }
        if server.specStale == true {
            parts.append("spec stale")
        }
        if let err = server.spawnError {
            parts.append(err.message)
        }
        return parts.joined(separator: " · ")
    }

    private func openURL(_ string: String?) {
        guard let string, let parsed = URL(string: string) else { return }
        NSWorkspace.shared.open(parsed)
    }

    private static func formatUptime(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s up" }
        if seconds < 3600 { return "\(seconds / 60)m up" }
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        return minutes == 0 ? "\(hours)h up" : "\(hours)h \(minutes)m up"
    }
}

/** Live log tail: polls logs.query incrementally via `after` cursor
    (restart-safe), filters by stream/regex, and jumps to a recent marker by
    turning it into a since-bound. */
struct LogsPane: View {
    private static let maxRows = 400

    private struct LogRow: Identifiable {
        let id: Int
        let record: LogRecord
    }

    let server: ServerStatus

    @State private var cursor: LogCursor?
    @State private var grep = ""
    @State private var marks: [LogRecord] = []
    @State private var nextRowID = 0
    @State private var rows: [LogRow] = []
    @State private var sinceMark: String?
    @State private var stream: String = "all"

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Stream", selection: $stream) {
                    Text("all").tag("all")
                    ForEach(["out", "err", "sys", "mark"], id: \.self) { Text($0).tag($0) }
                }
                .frame(width: 130)
                TextField("filter (regex)", text: $grep)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 220)
                Menu(sinceMark.map { "since \($0)" } ?? "since: all") {
                    Button("all") { sinceMark = nil }
                    ForEach(Array(marks.enumerated()), id: \.offset) { _, mark in
                        let id = mark.text.split(separator: "\t").first.map(String.init) ?? mark.text
                        Button("\(id) · \(JSONCoding.formatISO8601(mark.at))") { sinceMark = id }
                    }
                }
                .frame(maxWidth: 240)
                Spacer()
                Text("\(rows.count) lines")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(8)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(rows) { row in
                            HStack(alignment: .top, spacing: 6) {
                                Text(JSONCoding.formatISO8601(row.record.at).suffix(13).dropLast())
                                    .foregroundStyle(.tertiary)
                                Text(row.record.stream.rawValue)
                                    .foregroundStyle(streamColor(row.record.stream))
                                    .frame(width: 32, alignment: .leading)
                                Text(row.record.text)
                                    .textSelection(.enabled)
                            }
                            .font(.system(size: 11, design: .monospaced))
                            .id(row.id)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: rows.last?.id) { _, lastID in
                    if let lastID {
                        proxy.scrollTo(lastID, anchor: .bottom)
                    }
                }
            }
        }
        /** The project is part of the identity: two projects can each register a
            server of the same name, and without it selecting the second one left
            this task running against the first, tailing the wrong logs under the
            right header. */
        .task(id: "\(server.project)|\(server.server)|\(stream)|\(grep)|\(sinceMark ?? "")") {
            cursor = nil
            rows = []
            marks = []
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func streamColor(_ stream: LogStream) -> Color {
        switch stream {
        case .err: .orange
        case .mark: .blue
        case .out: .secondary
        case .sys: .purple
        }
    }

    private func refresh() async {
        let client = AppDaemon.client
        let streams: [LogStream]? = stream == "all" ? nil : LogStream(rawValue: stream).map { [$0] }
        let isIncremental = cursor != nil
        let params = LogsQueryParams(
            after: cursor,
            grep: grep.isEmpty ? nil : grep,
            name: server.server,
            project: server.project,
            sinceMark: isIncremental ? nil : sinceMark,
            streams: streams,
            tail: Self.maxRows)
        let result = try? await client.request(.logsQuery, params: params, expecting: LogsQueryResult.self)
        guard !Task.isCancelled else { return }
        if let result {
            if isIncremental {
                if !result.lines.isEmpty {
                    let appended = result.lines.map { record -> LogRow in
                        let id = nextRowID
                        nextRowID += 1
                        return LogRow(id: id, record: record)
                    }
                    rows.append(contentsOf: appended)
                    if rows.count > Self.maxRows {
                        rows.removeFirst(rows.count - Self.maxRows)
                    }
                }
            } else {
                rows = result.lines.map { record -> LogRow in
                    let id = nextRowID
                    nextRowID += 1
                    return LogRow(id: id, record: record)
                }
            }
            if let nextCursor = result.cursor {
                cursor = nextCursor
            }
        }
        let markParams = LogsQueryParams(
            name: server.server, project: server.project, streams: [.mark], tail: 15)
        let found = try? await client.request(.logsQuery, params: markParams, expecting: LogsQueryResult.self)
        guard !Task.isCancelled else { return }
        if let found {
            marks = found.lines.reversed()
        }
    }
}

/** Event timeline: one lane per server, phase spans over the last window with
    mark pins; the event list below carries the exact records. */
struct TimelinePane: View {
    /** The model's change counter: a move means the daemon reported a change, so the events reload. */
    let changeCount: Int
    let project: String

    @State private var events: [EventRecord] = []
    private let window: TimeInterval = 30 * 60

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let lanes = Dictionary(grouping: events, by: \.server).sorted { $0.key < $1.key }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(lanes, id: \.key) { name, laneEvents in
                    HStack(spacing: 8) {
                        Text(name)
                            .font(.caption)
                            .frame(width: 90, alignment: .trailing)
                            .foregroundStyle(.secondary)
                        LaneView(events: laneEvents, window: window)
                            .frame(height: 14)
                    }
                }
                HStack {
                    Text("last \(Int(window / 60)) minutes")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 98)
                    Spacer()
                }
            }
            .padding(10)
            Divider()
            List(Array(events.reversed().enumerated()), id: \.offset) { _, event in
                HStack(spacing: 8) {
                    Text(JSONCoding.formatISO8601(event.at))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                    Text(event.server).fontWeight(.medium)
                    Text(event.kind.rawValue)
                        .foregroundStyle(kindColor(event.kind))
                    if let detail = event.detail {
                        Text(detail).foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 12))
            }
        }
        .task(id: "\(project)|\(changeCount)") {
            let client = AppDaemon.client
            let result = try? await client.request(
                .eventsQuery,
                params: EventsQueryParams(project: project, since: Date().addingTimeInterval(-window)),
                expecting: EventsQueryResult.self)
            guard !Task.isCancelled else { return }
            if let result {
                events = result.events
            }
        }
    }

    private func kindColor(_ kind: EventKind) -> Color {
        switch kind {
        case .crashed, .failed: .red
        case .healthy, .started: .green
        case .marked: .blue
        case .registered, .stopped, .unknown, .unregistered: .secondary
        case .unhealthy: .orange
        }
    }
}

/** Phase spans reconstructed from event transitions inside the window. */
struct LaneView: View {
    let events: [EventRecord]
    let window: TimeInterval

    /** About one pixel of the window at a typical lane width (450 px), so the
        lane slides and an open span grows without a daemon change and without
        redrawing more often than a pixel moves. */
    private var redrawSeconds: TimeInterval { max(window / 450, 1) }

    var body: some View {
        TimelineView(.periodic(from: .now, by: redrawSeconds)) { timeline in
            Canvas { context, size in
                let now = timeline.date
                let start = now.addingTimeInterval(-window)
                func x(_ date: Date) -> CGFloat {
                    let fraction = date.timeIntervalSince(start) / window
                    return CGFloat(min(max(fraction, 0), 1)) * size.width
                }
                var spanStart: (Date, Color)?
                /** A span that ended before the window began has slid off the lane. */
                func flush(to endDate: Date) {
                    guard let (from, color) = spanStart, endDate >= start else { return }
                    let rect = CGRect(
                        x: x(from), y: 3, width: max(x(endDate) - x(from), 1.5), height: size.height - 6)
                    context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(color.opacity(0.75)))
                }
                /** Events older than the window still decide which span is open, but draw no mark. */
                for event in events.sorted(by: { $0.at < $1.at }) {
                    let inWindow = event.at >= start
                    switch event.kind {
                    case .started, .healthy:
                        if spanStart == nil { spanStart = (event.at, .green) }
                    case .unhealthy:
                        flush(to: event.at)
                        spanStart = (event.at, .orange)
                    case .crashed, .failed, .stopped:
                        flush(to: event.at)
                        spanStart = nil
                        guard inWindow else { break }
                        let color: Color = event.kind == .stopped ? .secondary : .red
                        let mark = CGRect(x: x(event.at) - 1, y: 1, width: 2, height: size.height - 2)
                        context.fill(Path(mark), with: .color(color))
                    case .marked:
                        guard inWindow else { break }
                        let pin = CGRect(x: x(event.at) - 0.75, y: 0, width: 1.5, height: size.height)
                        context.fill(Path(pin), with: .color(.blue.opacity(0.9)))
                    case .registered, .unregistered, .unknown:
                        break
                    }
                }
                flush(to: now)
            }
        }
        .background(Color(nsColor: .quaternarySystemFill), in: RoundedRectangle(cornerRadius: 3))
    }
}

/** devservers.json editor with optimistic concurrency: the daemon validates and
    rejects when the file changed under the editor. Syntax color is applied live
    by JSONSyntaxEditor (AppKit NSTextView); no third-party highlighter. */
struct ConfigEditor: View {
    let project: String

    @State private var baselineHash = ""
    @State private var content = ""
    @State private var feedback: String?
    @State private var feedbackIsError = false

    var body: some View {
        VStack(spacing: 0) {
            JSONSyntaxEditor(text: $content)
                .padding(.horizontal, 4)
                .padding(.vertical, 6)
            Divider()
            HStack {
                if let feedback {
                    Text(feedback)
                        .font(.caption)
                        .foregroundStyle(feedbackIsError ? .red : .secondary)
                        .lineLimit(2)
                }
                Spacer()
                Button("Reload") { load() }
                Button("Validate and Save") { save() }
                    .keyboardShortcut("s")
            }
            .padding(8)
        }
        .task(id: project) { load() }
    }

    private func load() {
        let url = ProjectConfigLoader.configURL(project: project)
        let data = (try? Data(contentsOf: url)) ?? Data()
        content = String(decoding: data, as: UTF8.self)
        baselineHash = data.isEmpty ? "" : DirectaPaths.hash8(content)
        feedback = "loaded \(url.lastPathComponent)"
        feedbackIsError = false
    }

    private func save() {
        Task {
            let client = AppDaemon.client
            do {
                let result = try await client.request(
                    .projectWriteConfig,
                    params: WriteConfigParams(baselineHash: baselineHash, content: content, project: project),
                    expecting: CheckResult.self)
                baselineHash = DirectaPaths.hash8(content)
                feedback = result.warnings.isEmpty
                    ? "saved (servers: \(result.servers.joined(separator: ", ")))"
                    : "saved with warnings: \(result.warnings.joined(separator: "; "))"
                feedbackIsError = false
            } catch let error as WireError {
                feedback = error.message
                feedbackIsError = true
            } catch {
                feedback = String(describing: error)
                feedbackIsError = true
            }
        }
    }
}
