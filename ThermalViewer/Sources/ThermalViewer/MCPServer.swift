import Combine
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Network
import UniformTypeIdentifiers

/// A temperature warning set up by an AI assistant through MCP.
struct ThermalWarning: Codable, Identifiable, Equatable {
    enum Metric: String, Codable, CaseIterable { case max, min, centre, point, area_max, area_min, area_avg }
    enum Condition: String, Codable, CaseIterable { case above, below }
    var id: String
    var name: String
    var metric: Metric
    var condition: Condition
    /// °C.
    var threshold: Double
    /// °C back past the threshold before the warning clears.
    var hysteresis: Double = 2
    /// The condition must hold this long before the warning triggers.
    var forSeconds: Double = 0
    /// Normalised image coordinates (0...1, origin top left) for point and area metrics.
    var x: Double?
    var y: Double?
    var x2: Double?
    var y2: Double?
    var enabled = true
    /// Also show a notification on this device.
    var notifyDevice = true

    var summary: String {
        var where_ = metric.rawValue.replacingOccurrences(of: "_", with: " ")
        if metric == .point, let x, let y { where_ += String(format: " (%.2f, %.2f)", x, y) }
        if metric.isArea, let x, let y, let x2, let y2 { where_ += String(format: " (%.2f, %.2f)–(%.2f, %.2f)", x, y, x2, y2) }
        return "\(where_) \(condition.rawValue) \(Self.format(threshold)) °C"
    }

    static func format(_ v: Double) -> String { String(format: "%.1f", v) }
}

extension ThermalWarning.Metric {
    var isArea: Bool { self == .area_max || self == .area_min || self == .area_avg }
}

/// A URL the device POSTs every event to (JSON), so an agent is told even when it is not connected or waiting.
struct ThermalWebhook: Codable, Identifiable, Equatable {
    var id: String
    var url: String
    /// Event types to send (nil: all).
    var events: [String]?
    /// When set, each POST carries X-Thermal-Signature: sha256=<hex HMAC-SHA256 of the body with this secret>.
    var secret: String?
    var lastResult: String?
    var lastDelivery: Date?
}

/// Something the monitoring noticed: a warning triggered or cleared, or the camera stopped / resumed.
struct ThermalEvent {
    var seq: Int
    var time: Date
    var type: String
    var warningId: String?
    var name: String?
    var value: Double?
    var threshold: Double?
    var message: String

    var json: [String: Any] {
        var d: [String: Any] = ["seq": seq, "time": ThermalMCPServer.iso.string(from: time), "type": type, "message": message]
        if let warningId { d["warning_id"] = warningId }
        if let name { d["name"] = name }
        if let value { d["value_c"] = ThermalMCPServer.round1(value) }
        if let threshold { d["threshold_c"] = threshold }
        return d
    }
}

/// MCP server (Streamable HTTP, JSON-RPC 2.0) on the local network: AI assistants read temperatures, set up warnings
/// and are told when a warning triggers. Off unless the user enables it; a new client is allowed only after the user
/// approves it on the device (a session is bound to the approved client's address).
@MainActor
final class ThermalMCPServer: ObservableObject {
    static let port: UInt16 = 8765
    nonisolated(unsafe) static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    nonisolated static func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }

    @Published private(set) var running = false
    @Published private(set) var listenError: String?
    /// Open notification streams (clients listening for warnings).
    @Published private(set) var listeners = 0
    @Published private(set) var lastClient: String?
    @Published private(set) var lastRequest: Date?
    /// Clients waiting for the user's approval (the first one is asked).
    @Published private(set) var pendingApprovals: [ClientApproval] = []
    /// Clients the user chose to always allow.
    @Published private(set) var trusted: [TrustedClient] = []
    /// Called when a client asks to connect (the app notifies the user when it is not on screen).
    var onApprovalRequest: ((ClientApproval) -> Void)?
    /// Called when a request has been decided (to remove its notification).
    var onApprovalDecided: ((ClientApproval) -> Void)?
    @Published private(set) var warnings: [ThermalWarning] = []
    @Published private(set) var webhooks: [ThermalWebhook] = []
    /// Warnings currently triggered.
    @Published private(set) var triggered: Set<String> = []

    /// App-specific status (camera, streaming, settings), merged into get_status.
    var statusProvider: (() -> [String: Any])?
    /// Called for every event (on the main actor), with the warning it concerns.
    var onEvent: ((ThermalEvent, ThermalWarning?) -> Void)?

    private var listener: NWListener?
    private var connections: [ObjectIdentifier: MCPConnection] = [:]
    /// An approved client: its address and its notification preferences.
    private struct Session {
        var address: String
        var logLevel = 1   // index into levels: info
        var subscriptions: Set<String> = []
    }
    private var sessions: [String: Session] = [:]
    private var allowedThisRun: Set<String> = []
    private var deniedUntil: [String: Date] = [:]
    private var approvalWaiters: [String: [(id: UUID, cont: CheckedContinuation<Bool?, Never>)]] = [:]
    private static let levels = ["debug", "info", "notice", "warning", "error", "critical", "alert", "emergency"]
    private var frame: ProcessedFrame?
    private var rules: [MeasureRule] = []
    private var lastFrameAt: Date?
    private var monitoringStopped = false
    /// Frames still in flight when the app pauses or the camera goes away must not count as monitoring resuming.
    private var resumeNotBefore = Date.distantPast
    private var conditionSince: [String: Date] = [:]
    private var lastValue: [String: Double] = [:]
    private var events: [ThermalEvent] = []
    /// Event sequence number, kept across app restarts so a client's `since` stays valid.
    private var seq = UserDefaults.standard.integer(forKey: "mcpSeq")
    /// Per webhook: the delivery in progress, so events arrive in order.
    private var webhookChains: [String: Task<Void, Never>] = [:]
    private var history: [(t: Date, max: Double, min: Double, centre: Double)] = []
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var timer: Timer?
    private var lastPing = Date()

    init() {
        UserDefaults.standard.removeObject(forKey: "mcpToken")   // earlier builds used a token
        if let d = UserDefaults.standard.data(forKey: "mcpTrusted"),
           let t = try? JSONDecoder().decode([TrustedClient].self, from: d) { trusted = t }
        if let d = UserDefaults.standard.data(forKey: "mcpWarnings"),
           let w = try? JSONDecoder().decode([ThermalWarning].self, from: d) { warnings = w }
        if let d = UserDefaults.standard.data(forKey: "mcpWebhooks"),
           let w = try? JSONDecoder().decode([ThermalWebhook].self, from: d) { webhooks = w }
    }

    // MARK: Webhooks

    private func saveWebhooks() {
        if let d = try? JSONEncoder().encode(webhooks) { UserDefaults.standard.set(d, forKey: "mcpWebhooks") }
    }

    func deleteWebhook(_ id: String) {
        webhooks.removeAll { $0.id == id }
        saveWebhooks()
    }

    /// POSTs the event to every matching webhook (3 attempts).
    private func deliver(_ e: ThermalEvent, only: String? = nil) {
        for h in webhooks where only.map({ $0 == h.id }) ?? (h.events?.contains(e.type) ?? true) {
            guard let url = URL(string: h.url) else { continue }
            var payload = e.json
            payload["source"] = "thermal-viewer"
            payload["text"] = e.message      // Slack-style incoming webhooks
            payload["content"] = e.message   // Discord-style
            payload["title"] = e.name.map { "Thermal: \($0)" } ?? "Thermal camera"
            guard let body = try? JSONSerialization.data(withJSONObject: Self.tidy(payload), options: [.sortedKeys, .withoutEscapingSlashes]) else { continue }
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.httpMethod = "POST"
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("thermal-viewer", forHTTPHeaderField: "User-Agent")
            req.setValue(e.type, forHTTPHeaderField: "X-Thermal-Event")
            if let s = h.secret, !s.isEmpty {
                let mac = HMAC<SHA256>.authenticationCode(for: body, using: SymmetricKey(data: Data(s.utf8)))
                req.setValue("sha256=" + mac.map { String(format: "%02x", $0) }.joined(), forHTTPHeaderField: "X-Thermal-Signature")
            }
            let id = h.id
            let previous = webhookChains[id]
            webhookChains[id] = Task { @MainActor in
                await previous?.value
                var result = ""
                for attempt in 0..<3 {
                    if attempt > 0 { try? await Task.sleep(for: .seconds(attempt == 1 ? 2 : 6)) }
                    do {
                        let (_, resp) = try await URLSession.shared.data(for: req)
                        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                        result = "HTTP \(code)"
                        if (200..<300).contains(code) { break }
                    } catch { result = error.localizedDescription }
                }
                if let i = self.webhooks.firstIndex(where: { $0.id == id }) {
                    self.webhooks[i].lastResult = "event \(e.seq): \(result)"
                    self.webhooks[i].lastDelivery = Date()
                    self.saveWebhooks()
                }
            }
        }
    }

    // MARK: Approval

    struct ClientApproval: Identifiable, Equatable {
        let id = UUID()
        let client: String
        let address: String
        var key: String { address + "|" + client }
    }

    struct TrustedClient: Codable, Hashable, Identifiable {
        var client: String
        var address: String
        var id: String { address + "|" + client }
    }

    /// Asks the user (once per client and address); nil when there was no answer in time.
    private func approve(client: String, address: String) async -> Bool? {
        let key = address + "|" + client
        if allowedThisRun.contains(key) || trusted.contains(where: { $0.id == key }) { return true }
        if let until = deniedUntil[address], until > Date() { return false }
        if !pendingApprovals.contains(where: { $0.key == key }) {
            // Limits, so a device on the network cannot flood the user with requests.
            guard pendingApprovals.filter({ $0.address == address }).count < 2, pendingApprovals.count < 5 else { return false }
            let a = ClientApproval(client: client, address: address)
            pendingApprovals.append(a)
            onApprovalRequest?(a)
        }
        let id = UUID()
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool?, Never>) in
            approvalWaiters[key, default: []].append((id, cont))
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let i = self.approvalWaiters[key]?.firstIndex(where: { $0.id == id }) else { return }
                    self.approvalWaiters[key]!.remove(at: i).cont.resume(returning: nil)
                }
            }
        }
    }

    /// The user's answer. An answer given after the client stopped waiting still counts for its next attempt.
    func decide(_ id: UUID, allow: Bool, always: Bool = false) {
        guard let a = pendingApprovals.first(where: { $0.id == id }) else { return }
        pendingApprovals.removeAll { $0.key == a.key }
        if allow {
            allowedThisRun.insert(a.key)
            deniedUntil[a.address] = nil
            if always, !trusted.contains(where: { $0.id == a.key }) {
                trusted.append(TrustedClient(client: a.client, address: a.address))
                saveTrusted()
            }
        } else {
            // Any client from this address waits a minute (changing the name does not ask again).
            deniedUntil[a.address] = Date().addingTimeInterval(60)
            let others = pendingApprovals.filter { $0.address == a.address }
            pendingApprovals.removeAll { $0.address == a.address }
            for o in others {
                for w in approvalWaiters.removeValue(forKey: o.key) ?? [] { w.cont.resume(returning: false) }
                onApprovalDecided?(o)
            }
        }
        for w in approvalWaiters.removeValue(forKey: a.key) ?? [] { w.cont.resume(returning: allow) }
        onApprovalDecided?(a)
    }

    func removeTrusted(_ id: String) {
        guard let t = trusted.first(where: { $0.id == id }) else { return }
        trusted.removeAll { $0.id == id }
        saveTrusted()
        allowedThisRun.remove(id)
        endSessions { $0.address == t.address }
    }

    /// Ends every session; clients must be approved again (except the always-allowed ones).
    func disconnectAll() {
        allowedThisRun = []
        endSessions { _ in true }
        for c in connections.values { c.shutDown() }
    }

    /// Removes sessions and closes their notification streams.
    private func endSessions(where match: (Session) -> Bool) {
        let ended = Set(sessions.filter { match($0.value) }.keys)
        guard !ended.isEmpty else { return }
        sessions = sessions.filter { !ended.contains($0.key) }
        for c in connections.values where c.isStream && c.sessionId.map(ended.contains) ?? true { c.shutDown() }
    }

    private func saveTrusted() {
        if let d = try? JSONEncoder().encode(trusted) { UserDefaults.standard.set(d, forKey: "mcpTrusted") }
    }

    // MARK: Lifecycle

    func start() {
        guard listener == nil else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: Self.port)!)
            l.newConnectionHandler = { [weak self] c in
                MainActor.assumeIsolated { self?.accept(c) }
            }
            l.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated { self?.listenerState(state) }
            }
            l.start(queue: .main)
            listener = l
            listenError = nil
        } catch {
            listenError = error.localizedDescription
            return
        }
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
        }
    }

    func stop() {
        if listener != nil {
            emit("server_stopping", level: 3, message: "The thermal camera's AI access was turned off on the device: no more events or tool calls until it is turned on again.")
        }
        listener?.cancel()
        listener = nil
        for c in connections.values { c.shutDown() }
        timer?.invalidate()
        timer = nil
        running = false
        listeners = 0
        for (_, w) in waiters { w.resume() }
        waiters = [:]
        sessions = [:]
        allowedThisRun = []
        for (_, ws) in approvalWaiters { for w in ws { w.cont.resume(returning: false) } }
        approvalWaiters = [:]
        let pending = pendingApprovals
        pendingApprovals = []
        for a in pending { onApprovalDecided?(a) }
    }

    /// Every event type, as sent to streams, webhooks and wait_for_event.
    static let eventTypes = ["warning_triggered", "warning_cleared", "monitoring_stopped", "monitoring_resumed",
                             "camera_disconnected", "camera_connected", "app_paused", "app_terminating", "server_stopping"]

    /// An app-level event (camera plugged or unplugged, app leaving the screen or quitting). Events that stop
    /// monitoring mark it stopped, so monitoring_resumed follows when frames arrive again.
    func announce(_ type: String, message: String, stopsMonitoring: Bool) {
        guard listener != nil else { return }
        emit(type, level: stopsMonitoring ? 3 : 2, message: message)
        if stopsMonitoring, lastFrameAt != nil { monitoringStopped = true }
        if stopsMonitoring { resumeNotBefore = Date().addingTimeInterval(1.5) }
        if stopsMonitoring { conditionSince = [:] }
    }

    /// After the app comes back: iOS may have torn the listener down while suspended.
    func restartIfNeeded() {
        guard listener != nil else { return }
        if case .failed = listener?.state { listener = nil; stop(); start() }
        if case .cancelled = listener?.state { listener = nil; stop(); start() }
    }

    private func listenerState(_ state: NWListener.State) {
        switch state {
        case .ready: running = true; listenError = nil
        case .failed(let e):
            running = false
            listenError = e.localizedDescription
            listener?.cancel()
            listener = nil
            // Retry: the port can be busy for a moment after a restart.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                MainActor.assumeIsolated { if let self, self.timer != nil, self.listener == nil { self.start() } }
            }
        case .cancelled: running = false
        default: break
        }
    }

    private func accept(_ c: NWConnection) {
        let mc = MCPConnection(c, server: self)
        // Limits per address and overall (a device on the network must not exhaust the app's sockets).
        let fromSame = connections.values.filter { $0.remoteAddress == mc.remoteAddress }.count
        guard fromSame < 12, connections.count < 48 else { c.cancel(); return }
        connections[ObjectIdentifier(mc)] = mc
        mc.start()
    }

    fileprivate func closed(_ c: MCPConnection) {
        connections[ObjectIdentifier(c)] = nil
        listeners = connections.values.filter(\.isStream).count
    }

    private func tick() {
        let now = Date()
        if let last = lastFrameAt, !monitoringStopped, now.timeIntervalSince(last) > 3 {
            monitoringStopped = true
            conditionSince = [:]
            emit("monitoring_stopped", level: 3, message: "No camera frames for 3 s (camera disconnected, app in the background or stream stopped). Warnings are not evaluated until frames arrive again.")
        }
        for c in Array(connections.values) { c.checkTimeouts(now) }
        if now.timeIntervalSince(lastPing) >= 15 {
            lastPing = now
            for c in connections.values where c.isStream { c.sendChunk(Data(": ping\n\n".utf8)) }
        }
    }

    // MARK: Frames and warnings

    /// Called for every displayed frame.
    func update(frame f: ProcessedFrame, rules: [MeasureRule]) {
        guard running || listener != nil else { return }
        let now = Date()
        if monitoringStopped, now < resumeNotBefore { return }
        frame = f
        self.rules = rules
        lastFrameAt = now
        if monitoringStopped {
            monitoringStopped = false
            emit("monitoring_resumed", level: 2, message: "Camera frames are arriving again; warnings are evaluated.")
        }
        guard let c = f.celsius else { return }
        let mx = Double(c(f.maxValue)), mn = Double(c(f.minValue)), ce = Double(c(f.centerValue))
        if mx.isFinite, history.last.map({ now.timeIntervalSince($0.t) >= 1 }) ?? true {
            history.append((now, mx, mn, ce))
            if history.count > 3600 { history.removeFirst(history.count - 3600) }
        }
        for w in warnings where w.enabled {
            guard let v = value(of: w, f, c), v.isFinite else { continue }
            lastValue[w.id] = v
            let beyond = w.condition == .above ? v >= w.threshold : v <= w.threshold
            if !triggered.contains(w.id) {
                if beyond {
                    let since = conditionSince[w.id] ?? now
                    conditionSince[w.id] = since
                    if now.timeIntervalSince(since) >= w.forSeconds {
                        triggered.insert(w.id)
                        emit("warning_triggered", level: 3, warning: w, value: v,
                             message: "\(w.name): \(w.metric.rawValue.replacingOccurrences(of: "_", with: " ")) is \(ThermalWarning.format(v)) °C, \(w.condition.rawValue) \(ThermalWarning.format(w.threshold)) °C")
                    }
                } else {
                    conditionSince[w.id] = nil
                }
            } else {
                let back = w.condition == .above ? v < w.threshold - w.hysteresis : v > w.threshold + w.hysteresis
                if back {
                    triggered.remove(w.id)
                    conditionSince[w.id] = nil
                    emit("warning_cleared", level: 2, warning: w, value: v,
                         message: "\(w.name): back to \(ThermalWarning.format(v)) °C (threshold \(ThermalWarning.format(w.threshold)) °C)")
                }
            }
        }
    }

    private func value(of w: ThermalWarning, _ f: ProcessedFrame, _ c: (Float) -> Float) -> Double? {
        switch w.metric {
        case .max: return Double(c(f.maxValue))
        case .min: return Double(c(f.minValue))
        case .centre: return Double(c(f.centerValue))
        case .point:
            guard let x = w.x, let y = w.y else { return nil }
            let p = CGPoint(x: x, y: y)
            return MeasureRule(kind: .point, a: p, b: p).stats(f).map { Double(c($0.max)) }
        case .area_max, .area_min, .area_avg:
            guard let x = w.x, let y = w.y, let x2 = w.x2, let y2 = w.y2,
                  let s = MeasureRule(kind: .box, a: CGPoint(x: x, y: y), b: CGPoint(x: x2, y: y2)).stats(f) else { return nil }
            return Double(c(w.metric == .area_max ? s.max : w.metric == .area_min ? s.min : s.avg))
        }
    }

    private func saveWarnings() {
        if let d = try? JSONEncoder().encode(warnings) { UserDefaults.standard.set(d, forKey: "mcpWarnings") }
        notifyResource("thermal://warnings")
    }

    /// Clears a triggered warning because it was changed or deleted (clients see the pair close).
    private func clearTriggered(_ w: ThermalWarning, reason: String) {
        guard triggered.contains(w.id) else { return }
        triggered.remove(w.id)
        emit("warning_cleared", level: 2, warning: w, value: lastValue[w.id], message: "\(w.name): cleared (\(reason))")
    }

    func deleteWarning(_ id: String) {
        if let w = warnings.first(where: { $0.id == id }) { clearTriggered(w, reason: "warning deleted") }
        warnings.removeAll { $0.id == id }
        triggered.remove(id)
        conditionSince[id] = nil
        lastValue[id] = nil
        saveWarnings()
    }

    private func emit(_ type: String, level: Int, warning: ThermalWarning? = nil, value: Double? = nil, message: String) {
        seq += 1
        UserDefaults.standard.set(seq, forKey: "mcpSeq")
        let e = ThermalEvent(seq: seq, time: Date(), type: type, warningId: warning?.id, name: warning?.name, value: value,
                             threshold: warning?.threshold, message: message)
        events.append(e)
        if events.count > 500 { events.removeFirst(events.count - 500) }
        for (_, w) in waiters { w.resume() }
        waiters = [:]
        broadcast(["jsonrpc": "2.0", "method": "notifications/message",
                   "params": ["level": Self.levels[level], "logger": "thermal-viewer", "data": e.json]]) { level >= $0.logLevel }
        notifyResource("thermal://events")
        deliver(e)
        onEvent?(e, warning)
    }

    private func notifyResource(_ uri: String) {
        broadcast(["jsonrpc": "2.0", "method": "notifications/resources/updated", "params": ["uri": uri]]) { $0.subscriptions.contains(uri) }
    }

    /// Sends to the notification streams of the sessions that want it.
    private func broadcast(_ msg: [String: Any], to wants: (Session) -> Bool) {
        guard let data = try? JSONSerialization.data(withJSONObject: Self.tidy(msg), options: [.withoutEscapingSlashes]) else { return }
        var sse = Data("event: message\ndata: ".utf8)
        sse.append(data)
        sse.append(Data("\n\n".utf8))
        for c in connections.values where c.isStream {
            guard let sid = c.sessionId, let session = sessions[sid], wants(session) else { continue }
            c.sendChunk(sse)
        }
    }

    // MARK: HTTP

    fileprivate func handle(_ req: MCPRequest, on c: MCPConnection) {
        let path = req.path.split(separator: "?").first.map(String.init) ?? req.path
        guard path == "/mcp" || path == "/mcp/" || path == "/" else {
            return c.respond(404, json: ["error": "not found; the MCP endpoint is /mcp"])
        }
        // Browsers send Origin: refuse them (DNS rebinding / cross-site requests).
        if req.headers["origin"] != nil { return c.respond(403, json: ["error": "browser requests are not accepted"]) }
        let address = c.remoteAddress
        let sid = req.headers["mcp-session-id"]
        // A session exists only after the user approved the client, and only for the address it was approved for.
        if let sid, sessions[sid]?.address != address {
            return c.respond(404, json: ["jsonrpc": "2.0", "error": ["code": -32001, "message": "Session not found; initialize again"]])
        }
        lastRequest = Date()
        switch req.method {
        case "POST":
            guard let obj = try? JSONSerialization.jsonObject(with: req.body) else {
                return c.respond(400, json: ["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
            }
            let isBatch = obj is [Any]
            let items: [Any] = (obj as? [Any]) ?? [obj]
            if items.isEmpty {
                return c.respond(400, json: ["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32600, "message": "Empty batch"]])
            }
            // Items that are not JSON-RPC objects get an error each.
            let invalid: [[String: Any]] = items.filter { !($0 is [String: Any]) || ($0 as! [String: Any])["method"] == nil && ($0 as! [String: Any])["result"] == nil && ($0 as! [String: Any])["error"] == nil }
                .map { _ in ["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32600, "message": "Invalid Request"]] }
            let requests = items.compactMap { $0 as? [String: Any] }.filter { $0["id"] != nil && $0["method"] != nil }
            let initialize = requests.first { $0["method"] as? String == "initialize" }
            if sid == nil, initialize == nil {
                return c.respond(400, json: ["jsonrpc": "2.0", "id": NSNull(),
                                             "error": ["code": -32600, "message": "No session: send initialize first"]])
            }
            if requests.isEmpty {
                if invalid.isEmpty { return c.respond(202, body: Data()) }   // notifications and responses only
                return c.respond(400, json: isBatch ? invalid as Any : invalid[0] as Any)
            }
            Task { @MainActor in
                if sid == nil, let initialize {
                    let info = (initialize["params"] as? [String: Any])?["clientInfo"] as? [String: Any]
                    let client = (info?["title"] as? String) ?? (info?["name"] as? String) ?? "An MCP client"
                    let answer = await self.approve(client: String(client.prefix(60)), address: address)
                    guard answer == true else {
                        let msg = answer == false ? "The connection was declined on the phone."
                            : "No answer on the phone yet: allow the connection there, then connect again."
                        return c.respond(403, json: ["jsonrpc": "2.0", "id": initialize["id"] ?? NSNull(),
                                                     "error": ["code": -32001, "message": msg]])
                    }
                }
                var extra: [String: String] = [:]
                var session = sid
                if sid == nil, initialize != nil {
                    let s = UUID().uuidString
                    self.sessions[s] = Session(address: address)
                    extra["Mcp-Session-Id"] = s
                    session = s
                }
                var replies: [[String: Any]] = []
                for m in requests { replies.append(await self.rpc(m, session: session)) }
                replies += invalid
                if isBatch { c.respond(200, json: replies, extra: extra) } else { c.respond(200, json: replies[0], extra: extra) }
            }
        case "GET":
            guard let sid else { return c.respond(400, json: ["error": "No session: send initialize first"]) }
            guard req.headers["accept"]?.contains("text/event-stream") ?? false else {
                return c.respond(405, json: ["error": "GET opens the notification stream (Accept: text/event-stream)"])
            }
            c.openStream(session: sid)
            listeners = connections.values.filter(\.isStream).count
        case "DELETE":
            if let sid { sessions[sid] = nil; closeStreams(of: sid) }
            c.respond(200, body: Data())
        default:
            c.respond(405, json: ["error": "method not allowed"], extra: ["Allow": "GET, POST, DELETE"])
        }
    }

    private func closeStreams(of sid: String) {
        for c in connections.values where c.isStream && c.sessionId == sid { c.shutDown() }
    }

    // MARK: JSON-RPC

    private static let supportedVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private func rpc(_ m: [String: Any], session: String?) async -> [String: Any] {
        let id = m["id"] ?? NSNull()
        let method = m["method"] as? String ?? ""
        let params = m["params"] as? [String: Any] ?? [:]
        func ok(_ r: [String: Any]) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "result": r] }
        func err(_ code: Int, _ msg: String) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": msg]] }
        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            if let info = params["clientInfo"] as? [String: Any] { lastClient = info["name"] as? String }
            return ok([
                "protocolVersion": Self.supportedVersions.contains(asked) ? asked : Self.supportedVersions[1],
                "capabilities": ["tools": ["listChanged": false], "resources": ["subscribe": true, "listChanged": false],
                                 "logging": [String: Any]()],
                "serverInfo": ["name": "thermal-viewer", "title": "Thermal Viewer (HIKMICRO P09)", "version": "1.0"],
                "instructions": Self.instructions,
            ])
        case "ping": return ok([:])
        case "tools/list": return ok(["tools": Self.tools])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let args = params["arguments"] as? [String: Any] ?? [:]
            do { return ok(try await callTool(name, args)) } catch let e as ToolError {
                return ok(["content": [["type": "text", "text": e.message]], "isError": true])
            } catch { return err(-32603, error.localizedDescription) }
        case "resources/list":
            return ok(["resources": [
                ["uri": "thermal://temperature", "name": "temperature", "title": "Current temperatures", "mimeType": "application/json"],
                ["uri": "thermal://warnings", "name": "warnings", "title": "Warnings and their state", "mimeType": "application/json"],
                ["uri": "thermal://events", "name": "events", "title": "Recent warning events", "mimeType": "application/json"],
            ]])
        case "resources/templates/list": return ok(["resourceTemplates": [Any]()])
        case "resources/read":
            let uri = params["uri"] as? String ?? ""
            let body: [String: Any]
            switch uri {
            case "thermal://temperature": body = temperatureJSON(nil, nil)
            case "thermal://warnings": body = ["warnings": warnings.map(warningJSON)]
            case "thermal://events": body = ["events": events.suffix(50).map(\.json), "last_seq": seq]
            default: return err(-32002, "Resource not found: \(uri)")
            }
            return ok(["contents": [["uri": uri, "mimeType": "application/json", "text": Self.jsonText(body)]]])
        case "resources/subscribe":
            if let uri = params["uri"] as? String, let session { sessions[session]?.subscriptions.insert(uri) }
            return ok([:])
        case "resources/unsubscribe":
            if let uri = params["uri"] as? String, let session { sessions[session]?.subscriptions.remove(uri) }
            return ok([:])
        case "logging/setLevel":
            if let l = params["level"] as? String, let i = Self.levels.firstIndex(of: l), let session { sessions[session]?.logLevel = i }
            return ok([:])
        case "prompts/list": return ok(["prompts": [Any]()])
        default: return err(-32601, "Method not found: \(method)")
        }
    }

    private struct ToolError: Error { var message: String }

    private static let instructions = """
    Live thermal camera (HIKMICRO P09) connected to this device. Temperatures are object temperatures in °C, computed \
    with the emissivity and other measurement settings shown by get_status. Image coordinates are normalised: x and y \
    from 0 to 1, origin at the top left of the displayed image (get_snapshot shows it). To monitor, create warnings with \
    set_warning. You are told when one triggers or clears in any of these ways: register a webhook with set_webhook \
    (the device POSTs each event as JSON to that URL, also while you are idle or disconnected), call wait_for_event \
    (returns as soon as an event happens; call it in a loop), poll get_events, or read the MCP notification stream if \
    your client supports it. You are also told when the camera is unplugged (camera_disconnected), when the app \
    leaves the screen or quits (app_paused, app_terminating) and when monitoring resumes. Monitoring runs only while the app is open on screen or in its floating \
    window, with the camera streaming; get_status tells whether frames are arriving.
    """

    private static let tools: [[String: Any]] = [
        ["name": "get_status", "title": "Camera status",
         "description": "Camera connection, whether frames are arriving, frame rate, correction mode, temperature range (normal −20…150 °C or high 100…650 °C), measurement settings, and warning counts.",
         "inputSchema": ["type": "object", "properties": [String: Any]()],
         "annotations": ["readOnlyHint": true]],
        ["name": "get_temperature", "title": "Current temperatures",
         "description": "Current hottest, coldest and centre temperatures (°C) with their image positions, the user's measurement rules, and optionally the temperature at a point (x, y normalised 0–1, origin top left) or the max/min/average of an area (x, y to x2, y2).",
         "inputSchema": ["type": "object", "properties": [
            "x": ["type": "number", "minimum": 0, "maximum": 1], "y": ["type": "number", "minimum": 0, "maximum": 1],
            "x2": ["type": "number", "minimum": 0, "maximum": 1], "y2": ["type": "number", "minimum": 0, "maximum": 1]]],
         "annotations": ["readOnlyHint": true]],
        ["name": "get_snapshot", "title": "Thermal image",
         "description": "The current thermal image (PNG, false colour, without overlays) with the readings and the positions of the hottest and coldest points, to see what the camera looks at and to pick coordinates for warnings.",
         "inputSchema": ["type": "object", "properties": [
            "max_size": ["type": "integer", "minimum": 96, "maximum": 1024, "description": "Longest side in pixels (default 480)."]]],
         "annotations": ["readOnlyHint": true]],
        ["name": "get_history", "title": "Temperature history",
         "description": "Hottest, coldest and centre temperature sampled once per second over the last seconds (up to one hour, while frames were arriving).",
         "inputSchema": ["type": "object", "properties": [
            "seconds": ["type": "integer", "minimum": 1, "maximum": 3600, "description": "Default 300."],
            "step": ["type": "integer", "minimum": 1, "maximum": 600, "description": "Seconds between returned samples (default: chosen to return at most 120)."]]],
         "annotations": ["readOnlyHint": true]],
        ["name": "list_warnings", "title": "List warnings",
         "description": "All warnings with their state (triggered or not) and the latest measured value.",
         "inputSchema": ["type": "object", "properties": [String: Any]()],
         "annotations": ["readOnlyHint": true]],
        ["name": "set_warning", "title": "Create or update a warning",
         "description": "Creates a warning (or updates the one with this id) that triggers when a temperature goes above or below a threshold. Metrics: max, min, centre (whole image), point (x, y), area_max / area_min / area_avg (box x, y to x2, y2), coordinates normalised 0–1 from the top left. Triggers once when the condition has held for for_seconds, clears when the value is back by hysteresis °C, then can trigger again.",
         "inputSchema": ["type": "object", "required": ["name", "metric", "condition", "threshold_c"], "properties": [
            "id": ["type": "string", "description": "Existing warning to update; omit to create."],
            "name": ["type": "string", "description": "Short name shown to the user, e.g. \"Kettle boiling\"."],
            "metric": ["type": "string", "enum": ThermalWarning.Metric.allCases.map(\.rawValue)],
            "condition": ["type": "string", "enum": ["above", "below"]],
            "threshold_c": ["type": "number", "description": "Threshold in °C."],
            "hysteresis_c": ["type": "number", "minimum": 0, "description": "Default 2."],
            "for_seconds": ["type": "number", "minimum": 0, "description": "How long the condition must hold first (default 0)."],
            "x": ["type": "number", "minimum": 0, "maximum": 1], "y": ["type": "number", "minimum": 0, "maximum": 1],
            "x2": ["type": "number", "minimum": 0, "maximum": 1], "y2": ["type": "number", "minimum": 0, "maximum": 1],
            "enabled": ["type": "boolean", "description": "Default true."],
            "notify_device": ["type": "boolean", "description": "Also notify the person on the phone (default true)."]]],
         "annotations": ["readOnlyHint": false, "destructiveHint": false, "idempotentHint": true]],
        ["name": "delete_warning", "title": "Delete warnings",
         "description": "Deletes the warning with this id, or all warnings with id \"all\".",
         "inputSchema": ["type": "object", "required": ["id"], "properties": ["id": ["type": "string"]]],
         "annotations": ["readOnlyHint": false, "destructiveHint": true, "idempotentHint": true]],
        ["name": "set_webhook", "title": "Register a webhook",
         "description": "Registers a URL that the device POSTs every event to as JSON (fields: seq, time, type, message, name, warning_id, value_c, threshold_c, plus text/content/title for chat webhooks), so you or an automation are told even while not connected. Updates the webhook with this id if given. Works with any HTTP endpoint (agent webhook, n8n, Home Assistant, Slack/Discord incoming webhooks, ntfy). Plain http only to local network addresses.",
         "inputSchema": ["type": "object", "required": ["url"], "properties": [
            "id": ["type": "string", "description": "Existing webhook to update; omit to create."],
            "url": ["type": "string", "description": "http(s) URL."],
            "events": ["type": "array", "items": ["type": "string", "enum": ThermalMCPServer.eventTypes], "description": "Event types to send (default: all)."],
            "secret": ["type": "string", "description": "Optional: sign each body, header X-Thermal-Signature: sha256=<HMAC-SHA256 hex>."],
            "test": ["type": "boolean", "description": "Send a test event right away (default true)."]]],
         "annotations": ["readOnlyHint": false, "destructiveHint": false, "openWorldHint": true]],
        ["name": "list_webhooks", "title": "List webhooks",
         "description": "Registered webhooks with the result of their last delivery.",
         "inputSchema": ["type": "object", "properties": [String: Any]()],
         "annotations": ["readOnlyHint": true]],
        ["name": "delete_webhook", "title": "Delete webhooks",
         "description": "Deletes the webhook with this id, or all with id \"all\".",
         "inputSchema": ["type": "object", "required": ["id"], "properties": ["id": ["type": "string"]]],
         "annotations": ["readOnlyHint": false, "destructiveHint": true, "idempotentHint": true]],
        ["name": "get_events", "title": "Recent events",
"description": "Events after sequence number `since`: warning_triggered, warning_cleared; monitoring_stopped (no frames for 3 s), monitoring_resumed; camera_disconnected, camera_connected; app_paused (the app left the screen, monitoring paused), app_terminating; server_stopping (AI access turned off).",
         "inputSchema": ["type": "object", "properties": [
            "since": ["type": "integer", "description": "Last seq already seen (default 0)."],
            "limit": ["type": "integer", "minimum": 1, "maximum": 500, "description": "Default 50 (most recent)."]]],
         "annotations": ["readOnlyHint": true]],
        ["name": "wait_for_event", "title": "Wait for an event",
"description": "Waits until something happens (a warning triggers or clears, the camera is unplugged or reconnected, the app leaves the screen or quits, monitoring stops or resumes) and returns the events, or returns after timeout_seconds with none. Pass the last seq you saw as `since` so nothing is missed between calls; omit it to wait for new events only.",
         "inputSchema": ["type": "object", "properties": [
            "since": ["type": "integer"],
            "timeout_seconds": ["type": "integer", "minimum": 1, "maximum": 600, "description": "Default 60."]]],
         "annotations": ["readOnlyHint": true]],
    ]

    private func callTool(_ name: String, _ a: [String: Any]) async throws -> [String: Any] {
        func text(_ d: [String: Any]) -> [String: Any] { ["content": [["type": "text", "text": Self.jsonText(d)]]] }
        func num(_ k: String) -> Double? { (a[k] as? NSNumber)?.doubleValue.nonNaN }
        /// Whole-number argument, clamped so huge values cannot trap.
        func int(_ k: String, _ d: Int) -> Int { num(k).map { Int(max(-1e12, min(1e12, $0)).rounded(.down)) } ?? d }
        switch name {
        case "get_status":
            return text(statusJSON())
        case "get_temperature":
            return text(temperatureJSON(num("x").flatMap { x in num("y").map { (x, $0) } },
                                        num("x2").flatMap { x in num("y2").map { (x, $0) } }))
        case "get_snapshot":
            guard let f = frame else { throw ToolError(message: "No camera image yet: is the camera connected and the app open?") }
            let size = int("max_size", 480)
            guard let png = Self.png(f.image, maxSize: max(96, min(size, 1024))) else { throw ToolError(message: "Could not encode the image") }
            return ["content": [["type": "image", "data": png.base64EncodedString(), "mimeType": "image/png"],
                                ["type": "text", "text": Self.jsonText(temperatureJSON(nil, nil))]]]
        case "get_history":
            let secs = Double(min(max(int("seconds", 300), 1), 3600))
            let cutoff = Date().addingTimeInterval(-secs)
            let h = history.filter { $0.t >= cutoff }
            let step = max(min(int("step", 0), 3600), Int((Double(h.count) / 120).rounded(.up)), 1)
            let s = stride(from: 0, to: h.count, by: step).map { h[$0] }
            return text([
                "unit": "°C", "samples": s.count, "step_seconds": step,
                "start": s.first.map { Self.iso.string(from: $0.t) } ?? NSNull(),
                "time_offset_s": s.map { Int($0.t.timeIntervalSince(s[0].t).rounded()) },
                "max": s.map { Self.round1($0.max) }, "min": s.map { Self.round1($0.min) },
                "centre": s.map { Self.round1($0.centre) },
                "peak_max": h.map(\.max).max().map(Self.round1) ?? NSNull(),
                "lowest_min": h.map(\.min).min().map(Self.round1) ?? NSNull(),
            ])
        case "list_warnings":
            return text(["warnings": warnings.map(warningJSON), "last_seq": seq])
        case "set_warning":
            guard let wname = (a["name"] as? String)?.trimmingCharacters(in: .whitespaces), !wname.isEmpty else { throw ToolError(message: "name is required") }
            guard let m = (a["metric"] as? String).flatMap(ThermalWarning.Metric.init(rawValue:)) else {
                throw ToolError(message: "metric must be one of " + ThermalWarning.Metric.allCases.map(\.rawValue).joined(separator: ", "))
            }
            guard let cond = (a["condition"] as? String).flatMap(ThermalWarning.Condition.init(rawValue:)) else { throw ToolError(message: "condition must be above or below") }
            guard let t = num("threshold_c"), t.isFinite, t > -100, t < 2000 else { throw ToolError(message: "threshold_c must be a temperature in °C") }
            let id = (a["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let id, !warnings.contains(where: { $0.id == id }) { throw ToolError(message: "No warning with id \(id)") }
            var w = ThermalWarning(id: id ?? String(UUID().uuidString.prefix(8)).lowercased(), name: String(wname.prefix(60)), metric: m, condition: cond, threshold: t)
            w.hysteresis = num("hysteresis_c") ?? 2
            w.forSeconds = num("for_seconds") ?? 0
            guard (0...100).contains(w.hysteresis) else { throw ToolError(message: "hysteresis_c must be 0 to 100 °C") }
            guard (0...86400).contains(w.forSeconds) else { throw ToolError(message: "for_seconds must be 0 to 86400") }
            for k in ["x", "y", "x2", "y2"] {
                if let v = num(k), !(0...1).contains(v) { throw ToolError(message: "\(k) must be between 0 and 1") }
            }
            w.x = num("x"); w.y = num("y"); w.x2 = num("x2"); w.y2 = num("y2")
            if m == .point, w.x == nil || w.y == nil { throw ToolError(message: "metric point needs x and y") }
            if m.isArea, w.x == nil || w.y == nil || w.x2 == nil || w.y2 == nil { throw ToolError(message: "area metrics need x, y, x2 and y2") }
            w.enabled = a["enabled"] as? Bool ?? true
            w.notifyDevice = a["notify_device"] as? Bool ?? true
            if let i = warnings.firstIndex(where: { $0.id == w.id }) {
                // A changed warning starts from a clean state (it triggers again if the condition still holds).
                clearTriggered(warnings[i], reason: "warning changed")
                warnings[i] = w
            } else {
                guard warnings.count < 50 else { throw ToolError(message: "Too many warnings (50); delete some first") }
                warnings.append(w)
            }
            conditionSince[w.id] = nil
            saveWarnings()
            var d = warningJSON(w)
            d["created"] = id == nil
            if lastFrameAt == nil || monitoringStopped { d["note"] = "No camera frames at the moment: the warning is evaluated once frames arrive." }
            return text(d)
        case "delete_warning":
            guard let id = a["id"] as? String else { throw ToolError(message: "id is required") }
            if id == "all" {
                let n = warnings.count
                for w in warnings { deleteWarning(w.id) }
                return text(["deleted": n])
            }
            guard warnings.contains(where: { $0.id == id }) else { throw ToolError(message: "No warning with id \(id)") }
            deleteWarning(id)
            return text(["deleted": 1])
        case "set_webhook":
            guard let s = a["url"] as? String, let u = URL(string: s), let scheme = u.scheme?.lowercased(),
                  scheme == "http" || scheme == "https", u.host != nil else { throw ToolError(message: "url must be an http(s) URL") }
            let id = (a["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let id, !webhooks.contains(where: { $0.id == id }) { throw ToolError(message: "No webhook with id \(id)") }
            let kinds = Self.eventTypes
            let events = (a["events"] as? [String]).map { $0.filter(kinds.contains) }
            let h = ThermalWebhook(id: id ?? "wh-" + String(UUID().uuidString.prefix(6)).lowercased(), url: s,
                                   events: events?.isEmpty == false ? events : nil, secret: a["secret"] as? String)
            if let i = webhooks.firstIndex(where: { $0.id == h.id }) { webhooks[i] = h } else {
                guard webhooks.count < 10 else { throw ToolError(message: "Too many webhooks (10); delete some first") }
                webhooks.append(h)
            }
            saveWebhooks()
            if a["test"] as? Bool ?? true {
                // Not part of the event log: only this webhook gets it.
                deliver(ThermalEvent(seq: 0, time: Date(), type: "webhook_test",
                                     message: "Test event from the thermal camera: webhook \(h.id) registered"), only: h.id)
            }
            return text(["id": h.id, "url": h.url, "events": h.events ?? kinds, "signed": h.secret?.isEmpty == false,
                         "test_sent": a["test"] as? Bool ?? true])
        case "list_webhooks":
            return text(["webhooks": webhooks.map { h -> [String: Any] in
                var d: [String: Any] = ["id": h.id, "url": h.url, "events": h.events ?? ["all"], "signed": h.secret?.isEmpty == false]
                if let r = h.lastResult { d["last_result"] = r }
                if let t = h.lastDelivery { d["last_delivery"] = Self.iso.string(from: t) }
                return d
            }])
        case "delete_webhook":
            guard let id = a["id"] as? String else { throw ToolError(message: "id is required") }
            if id == "all" { let n = webhooks.count; webhooks = []; saveWebhooks(); return text(["deleted": n]) }
            guard webhooks.contains(where: { $0.id == id }) else { throw ToolError(message: "No webhook with id \(id)") }
            deleteWebhook(id)
            return text(["deleted": 1])
        case "get_events":
            var (since, note) = checkSince(int("since", 0))
            since = max(since, 0)
            let limit = min(max(int("limit", 50), 1), 500)
            var d: [String: Any] = ["events": events.filter { $0.seq > since }.suffix(limit).map(\.json), "last_seq": seq]
            if let note { d["note"] = note }
            return text(d)
        case "wait_for_event":
            let (since, note) = checkSince(int("since", seq))
            let timeout = Double(min(max(int("timeout_seconds", 60), 1), 600))
            let deadline = Date().addingTimeInterval(timeout)
            while !events.contains(where: { $0.seq > since }), Date() < deadline, listener != nil {
                let id = UUID()
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    waiters[id] = cont
                    let wait = deadline.timeIntervalSinceNow
                    DispatchQueue.main.asyncAfter(deadline: .now() + max(0, wait)) { [weak self] in
                        MainActor.assumeIsolated { self?.waiters.removeValue(forKey: id)?.resume() }
                    }
                }
            }
            let new = events.filter { $0.seq > since }
            var d: [String: Any] = ["events": new.map(\.json), "last_seq": seq, "timed_out": new.isEmpty]
            if let note { d["note"] = note }
            if new.isEmpty { d["current"] = temperatureJSON(nil, nil) }
            return text(d)
        default:
            throw ToolError(message: "Unknown tool \(name)")
        }
    }

    /// A `since` from a client: past the last event (the counter was reset) means from the start; before the oldest
    /// kept event means some were dropped.
    private func checkSince(_ since: Int) -> (Int, String?) {
        if since > seq { return (0, "since is ahead of the last event (\(seq)): the event counter was reset; returning from the start") }
        if let first = events.first, since < first.seq - 1 {
            return (since, "events \(since + 1)…\(first.seq - 1) are no longer kept (the app restarted or more than 500 events)")
        }
        if events.isEmpty, since < seq { return (since, "events up to \(seq) are no longer kept (the app restarted)") }
        return (since, nil)
    }

    // MARK: JSON views

    private func statusJSON() -> [String: Any] {
        var d = statusProvider?() ?? [:]
        let now = Date()
        d["frames_arriving"] = lastFrameAt.map { now.timeIntervalSince($0) < 3 } ?? false
        if let t = lastFrameAt { d["last_frame"] = Self.iso.string(from: t) }
        if let f = frame {
            d["correction"] = f.mode.rawValue
            d["radiometric"] = f.celsius != nil
            d["camera_range"] = f.highRange ? "high (100…650 °C)" : "normal (−20…150 °C)"
            d["sensor_temperature_c"] = Self.round1(Double(f.fpaTemp))
            d["image_size"] = [f.width, f.height]
        }
        d["warnings"] = warnings.count
        d["warnings_triggered"] = triggered.count
        d["notification_streams"] = listeners
        d["last_event_seq"] = seq
        return d
    }

    private func temperatureJSON(_ point: (Double, Double)?, _ point2: (Double, Double)?) -> [String: Any] {
        guard let f = frame else { return ["error": "No camera image yet"] }
        guard let c = f.celsius else { return ["error": "No temperature calibration yet (relative image only)", "correction": f.mode.rawValue] }
        func t(_ v: Float) -> Any { let x = Double(c(v)); return x.isFinite ? Self.round1(x) : NSNull() }
        func pos(_ p: PixelPoint) -> [String: Double] {
            ["x": Self.round3((Double(p.x) + 0.5) / Double(f.width)), "y": Self.round3((Double(p.y) + 0.5) / Double(f.height))]
        }
        var d: [String: Any] = [
            "unit": "°C", "time": Self.iso.string(from: lastFrameAt ?? Date()),
            "max": ["value": t(f.maxValue), "position": pos(f.maxPoint)],
            "min": ["value": t(f.minValue), "position": pos(f.minPoint)],
            "centre": t(f.centerValue),
            "camera_range": f.highRange ? "high" : "normal",
        ]
        if f.highRange == false, Double(c(f.maxValue)) > 145 {
            d["note"] = "The hottest point is near the top of the normal range (about 150 °C): readings above it saturate unless the camera switches to the high range."
        }
        if let (x, y) = point {
            let a = CGPoint(x: x, y: y)
            if let (x2, y2) = point2, let s = MeasureRule(kind: .box, a: a, b: CGPoint(x: x2, y: y2)).stats(f) {
                d["area"] = ["max": t(s.max), "min": t(s.min), "avg": t(s.avg), "max_position": pos(s.maxPt), "min_position": pos(s.minPt)]
            } else if let s = MeasureRule(kind: .point, a: a, b: a).stats(f) {
                d["point"] = ["x": x, "y": y, "value": t(s.max)]
            }
        }
        if !rules.isEmpty {
            d["rules"] = rules.enumerated().compactMap { i, r -> [String: Any]? in
                guard let s = r.stats(f) else { return nil }
                var e: [String: Any] = ["label": r.label(i + 1), "kind": r.kind.rawValue]
                if r.kind == .point { e["value"] = t(s.max) } else { e["max"] = t(s.max); e["min"] = t(s.min); e["avg"] = t(s.avg) }
                return e
            }
        }
        return d
    }

    private func warningJSON(_ w: ThermalWarning) -> [String: Any] {
        var d: [String: Any] = [
            "id": w.id, "name": w.name, "metric": w.metric.rawValue, "condition": w.condition.rawValue,
            "threshold_c": w.threshold, "hysteresis_c": w.hysteresis, "for_seconds": w.forSeconds,
            "enabled": w.enabled, "notify_device": w.notifyDevice, "triggered": triggered.contains(w.id),
            "description": w.summary,
        ]
        if let x = w.x { d["x"] = x }
        if let y = w.y { d["y"] = y }
        if let x2 = w.x2 { d["x2"] = x2 }
        if let y2 = w.y2 { d["y2"] = y2 }
        if let v = lastValue[w.id] { d["last_value_c"] = Self.round1(v) }
        return d
    }

    private static func round3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }

    /// Doubles as their shortest decimal form (JSONSerialization would write 61.8 as 61.799999999999997).
    nonisolated static func tidy(_ o: Any) -> Any {
        switch o {
        case let d as [String: Any]: return d.mapValues(tidy)
        case let a as [Any]: return a.map(tidy)
        case let n as NSNumber where CFGetTypeID(n) != CFBooleanGetTypeID() && CFNumberIsFloatType(n):
            let v = n.doubleValue
            guard v.isFinite else { return NSNull() }
            // Only in the range where the decimal form is exact and safe (NSDecimalNumber turns extremes into NaN,
            // which JSONSerialization cannot write).
            guard abs(v) < 1e15, v == 0 || abs(v) >= 1e-6 else { return n }
            let d = NSDecimalNumber(string: "\(v)")
            return d == NSDecimalNumber.notANumber ? n : d
        default: return o
        }
    }

    static func jsonText(_ o: Any) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: tidy(o), options: [.sortedKeys, .withoutEscapingSlashes]) else { return "{}" }
        return String(decoding: d, as: UTF8.self)
    }

    static func png(_ image: CGImage, maxSize: Int) -> Data? {
        var img = image
        let longest = max(image.width, image.height)
        if longest > maxSize {
            let s = Double(maxSize) / Double(longest)
            let w = max(1, Int(Double(image.width) * s)), h = max(1, Int(Double(image.height) * s))
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let scaled = ctx.makeImage() else { return nil }
            img = scaled
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// IPv4 addresses of the Wi-Fi / hotspot interfaces, for the URL shown to the user.
    static func localAddresses() -> [String] {
        var out: [String] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return [] }
        defer { freeifaddrs(ifap) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let i = p.pointee
            guard let sa = i.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  (i.ifa_flags & UInt32(IFF_UP)) != 0, (i.ifa_flags & UInt32(IFF_LOOPBACK)) == 0 else { continue }
            let name = String(cString: i.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let a = String(cString: host)
                if !a.hasPrefix("169.254.") { out.append(a) }
            }
        }
        return out
    }
}

struct MCPRequest {
    var method: String
    var path: String
    var headers: [String: String]
    var body: Data
}

/// One HTTP/1.1 connection: requests one after another (keep-alive), or a server-sent-events stream after a GET.
@MainActor
final class MCPConnection {
    static let maxHeader = 16 * 1024
    private let conn: NWConnection
    private weak var server: ThermalMCPServer?
    private var buffer = Data()
    /// A request is being handled (its response not sent yet).
    private var busy = false
    private(set) var isStream = false
    /// The session a notification stream belongs to.
    var sessionId: String?
    private var closed = false
    /// The client finished sending: close once the current response is out.
    private var peerDone = false
    private var closeAfterResponse = false
    /// Parsed header of a request whose body is still arriving.
    private var pendingHead: (method: String, path: String, headers: [String: String], length: Int)?
    private var lastActivity = Date()
    private var requestStarted: Date?
    /// The client's IP address.
    let remoteAddress: String

    init(_ conn: NWConnection, server: ThermalMCPServer) {
        self.conn = conn
        self.server = server
        var a = "unknown"
        if case .hostPort(let host, _) = conn.endpoint {
            a = "\(host)"
            if let i = a.firstIndex(of: "%") { a = String(a[..<i]) }
            if a.hasPrefix("::ffff:") { a.removeFirst(7) }
        }
        remoteAddress = a
    }

    func start() {
        conn.stateUpdateHandler = { [weak self] s in
            MainActor.assumeIsolated {
                switch s {
                case .failed, .cancelled: self?.close()
                default: break
                }
            }
        }
        conn.start(queue: .main)
        receive()
    }

    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                if let data, !data.isEmpty {
                    self.lastActivity = Date()
                    if self.requestStarted == nil, !self.isStream { self.requestStarted = Date() }
                    self.buffer.append(data)
                    self.parse()
                }
                if done || error != nil {
                    // A request still being answered gets its response first.
                    if self.busy, !self.isStream, error == nil { self.peerDone = true } else { self.close() }
                    return
                }
                self.receive()
            }
        }
    }

    /// Called every second: drops slow requests and idle keep-alive connections.
    func checkTimeouts(_ now: Date) {
        guard !closed, !isStream, !busy else { return }
        if let s = requestStarted, now.timeIntervalSince(s) > 10 {
            respond(408, json: ["error": "request took too long"], close: true)
        } else if requestStarted == nil, now.timeIntervalSince(lastActivity) > 30 {
            close()
        }
    }

    private func parse() {
        guard !busy, !isStream, !closed else { return }
        if pendingHead == nil {
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if buffer.count > Self.maxHeader { respond(431, json: ["error": "headers too large"], close: true) }
                return
            }
            guard end.lowerBound - buffer.startIndex <= Self.maxHeader else {
                return respond(431, json: ["error": "headers too large"], close: true)
            }
            let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
            buffer = Data(buffer[end.upperBound...])
            var lines = head.components(separatedBy: "\r\n")
            let requestLine = lines.removeFirst().split(separator: " ")
            guard requestLine.count >= 2 else { return respond(400, json: ["error": "bad request"], close: true) }
            var headers: [String: String] = [:]
            for l in lines {
                guard let colon = l.firstIndex(of: ":") else { continue }
                headers[l[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] = l[l.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            if headers["transfer-encoding"]?.lowercased().contains("chunked") ?? false {
                return respond(411, json: ["error": "send Content-Length"], close: true)
            }
            let length = Int(headers["content-length"] ?? "0") ?? -1
            guard length >= 0, length <= 1 << 20 else { return respond(413, json: ["error": "bad or too large body"], close: true) }
            pendingHead = (String(requestLine[0]), String(requestLine[1]), headers, length)
        }
        guard let h = pendingHead, buffer.count >= h.length else { return }
        let body = Data(buffer.prefix(h.length))
        buffer = Data(buffer.dropFirst(h.length))
        pendingHead = nil
        requestStarted = buffer.isEmpty ? nil : Date()
        busy = true
        server?.handle(MCPRequest(method: h.method, path: h.path, headers: h.headers, body: body), on: self)
    }

    func respond(_ status: Int, json: Any, extra: [String: String] = [:], close: Bool = false) {
        let body = (try? JSONSerialization.data(withJSONObject: ThermalMCPServer.tidy(json), options: [.withoutEscapingSlashes])) ?? Data()
        var h = extra
        h["Content-Type"] = "application/json"
        respond(status, body: body, extra: h, close: close)
    }

    func respond(_ status: Int, body: Data, extra: [String: String] = [:], close: Bool = false) {
        guard !closed else { return }
        let closing = close || peerDone || closeAfterResponse
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\nContent-Length: \(body.count)\r\n"
        for (k, v) in extra { head += "\(k): \(v)\r\n" }
        head += closing ? "Connection: close\r\n\r\n" : "\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if closing || self.peerDone || self.closeAfterResponse { self.close(); return }
                self.busy = false
                self.lastActivity = Date()
                self.parse()
            }
        })
    }

    /// Server-sent events for notifications (chunked, open until the client goes away).
    func openStream(session: String) {
        isStream = true
        busy = true
        sessionId = session
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nTransfer-Encoding: chunked\r\n\r\n"
        conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        sendChunk(Data(": connected\n\n".utf8))
    }

    func sendChunk(_ d: Data) {
        guard isStream, !closed else { return }
        var out = Data((String(d.count, radix: 16) + "\r\n").utf8)
        out.append(d)
        out.append(Data("\r\n".utf8))
        conn.send(content: out, completion: .contentProcessed { [weak self] e in
            if e != nil { MainActor.assumeIsolated { self?.close() } }
        })
    }

    /// Ends the connection once what is queued has gone out: a stream after its last event, a request after its
    /// response.
    func shutDown() {
        guard !closed else { return }
        if isStream {
            conn.send(content: Data("0\r\n\r\n".utf8), completion: .contentProcessed { [weak self] _ in
                MainActor.assumeIsolated { self?.close() }
            })
        } else if busy {
            closeAfterResponse = true
        } else {
            close()
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        conn.cancel()
        server?.closed(self)
    }

    private static func reason(_ s: Int) -> String {
        switch s {
        case 200: return "OK"; case 202: return "Accepted"; case 400: return "Bad Request"; case 401: return "Unauthorized"
        case 403: return "Forbidden"; case 404: return "Not Found"; case 405: return "Method Not Allowed"
        case 408: return "Request Timeout"; case 411: return "Length Required"; case 413: return "Payload Too Large"
        case 429: return "Too Many Requests"; case 431: return "Request Header Fields Too Large"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }
}

private extension Double {
    var nonNaN: Double? { isNaN ? nil : self }
}
