import SwiftUI

/// Listen together, speaking desktop Aeri's Jam protocol v1 (server/README.md upstream). GPL-3.0.
@MainActor @Observable
final class Jam {
    static let shared = Jam()

    private(set) var code: String?
    private(set) var members: [[String: Any]] = []
    private(set) var status = ""
    var guestsControl = false { didSet { sendControl() } }
    var guestsAdd = true { didSet { sendControl() } }
    var following = true { didSet { if following, let s = last { follow(s.0, s.1) } } }
    private var me = ""
    private var host = ""
    var isHost: Bool { code != nil && me == host }
    var isGuest: Bool { code != nil && !me.isEmpty && me != host }
    /// Set while the Jam itself drives the player.
    @ObservationIgnored private(set) var applying = false

    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var offset = 0.0
    @ObservationIgnored private var last: ([String: Any], Double)?
    @ObservationIgnored private var sent = ""
    @ObservationIgnored private var sentAt = (time: 0.0, pos: 0.0)
    @ObservationIgnored private var first = 0
    @ObservationIgnored private var name = ""
    @ObservationIgnored private var retries = 0

    private var clock: Double { Date().timeIntervalSince1970 * 1000 }

    func start(_ code: String?, name: String) {
        leave()
        let alphabet = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"
        var c = (code ?? String((0..<6).map { _ in alphabet.randomElement()! })).uppercased().filter { $0.isLetter || $0.isNumber }
        if c.count == 8, c.hasPrefix("JM") { c.removeFirst(2) }
        guard c.count == 6, c.allSatisfy({ alphabet.contains($0) }) else { status = "Codes are 6 letters and numbers"; return }
        self.code = c
        self.name = name
        retries = 0
        connect(create: code == nil)
    }

    private func connect(create: Bool) {
        guard let code else { return }
        tasks.forEach { $0.cancel() }
        var url = URLComponents(string: "wss://jam.aerimusic.app/jam/\(code)")!
        url.queryItems = [.init(name: "create", value: create ? "1" : "0"), .init(name: "name", value: name), .init(name: "v", value: "1")]
        let s = URLSession.shared.webSocketTask(with: url.url!)
        socket = s
        status = "Connecting…"
        s.resume()
        tasks = [
            Task { [weak self] in
                do {
                    while !Task.isCancelled {
                        if case .string(let text) = try await s.receive() { self?.handle(text) }
                    }
                } catch { if !Task.isCancelled { await self?.dropped() } }
            },
            Task { [weak self] in
                var n = 0
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    n += 1
                    if n % 25 == 0 { try? await s.send(.string("ping")) }
                    self?.publish()
                }
            },
        ]
    }

    private func dropped() async {
        retries += 1
        guard retries <= 6 else { return close("Lost the connection to the jam") }
        status = "Reconnecting…"
        me = ""
        try? await Task.sleep(for: .seconds(2 * retries))
        if !Task.isCancelled { connect(create: false) }
    }

    func leave() {
        send(["t": isHost ? "end" : "bye"])
        close("")
    }

    private func close(_ why: String) {
        tasks.forEach { $0.cancel() }
        tasks = []
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        code = nil
        me = ""; host = ""; sent = ""; last = nil; members = []
        following = true
        status = why
    }

    private func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        socket?.send(.string(String(decoding: data, as: UTF8.self))) { _ in }
    }

    private func sendControl() {
        if isHost { send(["t": "control", "on": guestsControl, "queue": guestsAdd]) }
    }

    private func handle(_ text: String) {
        guard let m = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], let t = m["t"] as? String else { return }
        switch t {
        case "welcome":
            me = m["you"] as? String ?? ""
            host = m["host"] as? String ?? ""
            members = m["members"] as? [[String: Any]] ?? []
            offset = (m["now"] as? Double ?? clock) - clock
            status = ""; retries = 0; sent = ""
            send(["t": "ping", "c": Int(clock)])
            if isHost { sendControl() } else {
                guestsControl = m["control"] as? Bool ?? false
                guestsAdd = m["queue"] as? Bool ?? true
                if let s = m["state"] as? [String: Any] { receive(s) }
                if let tick = m["tick"] as? [String: Any], (tick["ts"] as? Double ?? 0) > (last?.1 ?? 0) { receive(tick) }
            }
        case "members":
            host = m["host"] as? String ?? host
            members = m["members"] as? [[String: Any]] ?? []
            sent = ""
        case "control":
            if !isHost {
                guestsControl = m["on"] as? Bool ?? false
                guestsAdd = m["queue"] as? Bool ?? true
            }
        case "pong":
            if let c = m["c"] as? Double, let s = m["s"] as? Double { offset = s - (c + clock) / 2 }
        case "state", "tick": if isGuest { receive(m) }
        case "req": if isHost, let cmd = m["cmd"] as? [String: Any] { obey(cmd) }
        case "ended": close("The host ended the jam")
        case "error":
            let why = m["code"] as? String ?? ""
            if ["not_found", "taken", "full", "bad"].contains(why), me.isEmpty {
                close(["not_found": "No jam has that code", "taken": "Code taken, try again", "full": "That jam is full"][why] ?? "Couldn't join")
            } else { status = why == "rate" ? "Slow down a moment" : "Only the host can do that" }
        default: break
        }
    }

    // MARK: Guest

    private func receive(_ m: [String: Any]) {
        let ts = m["ts"] as? Double ?? clock + offset
        var s = last?.0 ?? [:]
        s.merge(m) { $1 }
        last = (s, ts)
        if following { follow(s, ts) }
    }

    private func follow(_ s: [String: Any], _ ts: Double) {
        guard isGuest, let vid = s["vid"] as? String else { return }
        let tracks = (s["queue"] as? [[String: Any]] ?? []).compactMap(Self.track)
        var index = s["index"] as? Int ?? 0
        if !tracks.indices.contains(index) || tracks[index].id != vid { index = tracks.firstIndex { $0.id == vid } ?? -1 }
        guard index >= 0 else { return }
        let playing = s["playing"] as? Bool ?? false
        var pos = (s["pos"] as? Double ?? 0) / 1000
        if playing { pos += min(max(clock + offset - ts, 0), 60_000) / 1000 }
        applying = true
        Player.shared.mirror(tracks, index: index, position: pos, playing: playing)
        applying = false
    }

    /// A guest's action goes to the host instead of this phone's player.
    func intercept(_ cmd: String, _ extra: [String: Any] = [:]) -> Bool {
        guard isGuest, following, !applying else { return false }
        let adding = cmd == "add" || cmd == "next"
        if adding ? guestsAdd : guestsControl {
            send(["t": "req", "cmd": extra.merging(["k": cmd]) { $1 }])
        } else { status = "Only the host can do that" }
        return true
    }

    func add(_ tracks: [Track], next: Bool) -> Bool {
        guard isGuest, following, !applying else { return false }
        for t in tracks.prefix(5) { _ = intercept(next ? "next" : "add", ["track": Self.wire(t)]) }
        return true
    }

    // MARK: Host

    private func publish() {
        let p = Player.shared
        guard isHost, let current = p.current else { return }
        first = max(0, p.index - 20)
        let window = p.queue.dropFirst(first).prefix(100)
        let key = window.map(\.track.id).joined() + "\(p.index) \(p.playing)"
        let now = clock, pos = p.now
        let expected = sentAt.pos + (p.playing ? (now - sentAt.time) / 1000 : 0)
        var m: [String: Any] = ["vid": current.id, "pos": Int(max(0, pos) * 1000), "playing": p.playing && !p.loading]
        if key != sent {
            m["t"] = "state"
            m["queue"] = window.map { Self.wire($0.track) }
            m["index"] = p.index - first
        } else if abs(pos - expected) > 1.5 || now - sentAt.time > 15_000 {
            m["t"] = "tick"
        } else { return }
        sent = key
        sentAt = (now, pos)
        send(m)
    }

    private func obey(_ cmd: [String: Any]) {
        let p = Player.shared
        let k = cmd["k"] as? String ?? ""
        if k == "add" || k == "next" {
            guard guestsAdd, let t = (cmd["track"] as? [String: Any]).flatMap(Self.track) else { return }
            if k == "next" { p.playNext([t]) } else { p.addToQueue([t]) }
            return
        }
        guard guestsControl else { return }
        switch k {
        case "toggle": p.toggle()
        case "skip": p.next()
        case "prev": p.previous()
        case "seek": p.seek(to: (cmd["pos"] as? Double ?? 0) / 1000)
        case "jump":
            let i = first + (cmd["index"] as? Int ?? -1)
            if p.queue.indices.contains(i) { p.jump(to: p.queue[i].id) }
        default: break
        }
    }

    // MARK: Songs on the wire (upstream model.rs)

    private static func wire(_ t: Track) -> [String: Any] {
        func link(_ l: Link) -> [String: Any] { ["name": l.name, "id": l.id as Any? ?? NSNull()] }
        var d: [String: Any] = ["id": t.id, "title": t.title, "artists": t.artists.map(link), "album": t.album.map(link) as Any? ?? NSNull(),
                                "duration": t.duration as Any? ?? NSNull(), "thumbs": t.art.map { [["url": $0, "width": 544, "height": 544]] } ?? []]
        if t.explicit { d["explicit"] = true }
        if t.video { d["video"] = true }
        return d
    }

    /// Anyone in the room can send anything: accept only video IDs and YouTube's picture hosts.
    private static func track(_ d: [String: Any]) -> Track? {
        guard let id = d["id"] as? String, id.wholeMatch(of: /[A-Za-z0-9_-]{11}/) != nil, let title = d["title"] as? String else { return nil }
        func link(_ v: Any?) -> Link? {
            guard let l = v as? [String: Any], let name = l["name"] as? String else { return nil }
            return Link(name: name, id: l["id"] as? String)
        }
        let art = (d["thumbs"] as? [[String: Any]])?.compactMap { $0["url"] as? String }.last { s in
            guard let u = URL(string: s), u.scheme == "https", let h = u.host() else { return false }
            return ["ytimg.com", "googleusercontent.com", "ggpht.com"].contains { h == $0 || h.hasSuffix("." + $0) }
        }
        return Track(id: id, title: title, artists: (d["artists"] as? [Any] ?? []).compactMap(link), album: link(d["album"]),
                     duration: d["duration"] as? Int, art: art, explicit: d["explicit"] as? Bool ?? false, video: d["video"] as? Bool ?? false)
    }
}

struct JamSection: View {
    @Bindable private var jam = Jam.shared
    @AppStorage("jamName") private var name = ""
    @State private var join = ""

    var body: some View {
        Section("Jam") {
            if let code = jam.code {
                LabeledContent("Code", value: code)
                ShareLink("Share link", item: URL(string: "https://aerimusic.app/jam/?c=\(code)")!)
                ForEach(jam.members.indices, id: \.self) { Text(jam.members[$0]["name"] as? String ?? "Guest") }
                if jam.isHost {
                    Toggle("Guests can add songs", isOn: $jam.guestsAdd)
                    Toggle("Guests can control playback", isOn: $jam.guestsControl)
                } else {
                    Toggle("Follow host", isOn: $jam.following)
                }
                Button(jam.isHost ? "End jam" : "Leave", role: .destructive) { jam.leave() }
            } else {
                TextField("Your name", text: $name)
                Button("Start a jam") { jam.start(nil, name: name) }
                TextField("Code", text: $join).textInputAutocapitalization(.characters).autocorrectionDisabled()
                Button("Join") { jam.start(join, name: name) }.disabled(join.isEmpty)
            }
            if !jam.status.isEmpty { Text(jam.status).foregroundStyle(.secondary) }
        }
    }
}
