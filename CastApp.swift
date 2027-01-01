import SwiftUI
import PhotosUI
import AVKit
import MediaPlayer
import Network
import UniformTypeIdentifiers

// MARK: Media

struct Media: Equatable {
    let url: URL, mime: String, name: String
    var isPhoto: Bool { mime.hasPrefix("image") }
    var isMusic: Bool { mime.hasPrefix("audio") }

    /// Copies into temp; photos become upright JPEGs that TVs can read.
    static func prepare(_ source: URL) throws -> Media {
        guard let type = UTType(filenameExtension: source.pathExtension) else { throw CocoaError(.fileReadUnknown) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = source.deletingPathExtension().lastPathComponent
        if type.conforms(to: .image) {
            guard let image = UIImage(contentsOfFile: source.path) else { throw CocoaError(.fileReadCorruptFile) }
            let k = min(1, 1920 / max(image.size.width, image.size.height))
            let size = CGSize(width: image.size.width * k, height: image.size.height * k)
            let format = UIGraphicsImageRendererFormat(); format.scale = 1
            let data = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.9) { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
            let out = dir.appendingPathComponent("photo.jpg")
            try data.write(to: out)
            return Media(url: out, mime: "image/jpeg", name: name)
        }
        let out = dir.appendingPathComponent("media." + source.pathExtension.lowercased())
        try FileManager.default.copyItem(at: source, to: out)
        return Media(url: out, mime: type.preferredMIMEType ?? "video/mp4", name: name)
    }
}

struct Picked: Transferable {
    let media: Media
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { Picked(media: try Media.prepare($0.file)) }
        FileRepresentation(importedContentType: .image) { Picked(media: try Media.prepare($0.file)) }
    }
}

// MARK: Local HTTP server

final class Server: @unchecked Sendable {
    private var listener: NWListener?
    private var media: Media?

    func serve(_ m: Media) throws -> String {
        media = m
        if listener == nil || listener?.state != .ready {
            listener?.cancel()
            let params = NWParameters.tcp; params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params, on: 8765)
            l.newConnectionHandler = { [weak self] c in c.start(queue: .main); self?.read(c, Data()) }
            l.start(queue: .main)
            listener = l
        }
        guard let ip = localIP() else { throw URLError(.notConnectedToInternet) }
        return "http://\(ip):8765/\(UUID().uuidString)/\(m.url.lastPathComponent)"
    }

    private func read(_ c: NWConnection, _ buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, error in
            let all = buffer + (data ?? Data())
            if all.range(of: Data("\r\n\r\n".utf8)) != nil { self?.reply(c, String(decoding: all, as: UTF8.self)) }
            else if done || error != nil || all.count > 32_000 { c.cancel() }
            else { self?.read(c, all) }
        }
    }

    private func reply(_ c: NWConnection, _ request: String) {
        guard let media, request.contains(media.url.lastPathComponent),
              let file = try? FileHandle(forReadingFrom: media.url),
              let size = try? file.seekToEnd(), size > 0 else { return c.cancel() }
        var start: UInt64 = 0, end = size - 1, partial = false
        if let line = request.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("range:") }),
           let spec = line.components(separatedBy: "bytes=").last {
            let p = spec.components(separatedBy: "-")
            if let a = UInt64(p[0]) { start = a; if p.count > 1, let b = UInt64(p[1]) { end = min(b, end) }; partial = true }
            else if p.count > 1, let n = UInt64(p[1]) { start = size - min(n, size); partial = true }
        }
        guard start <= end else { return c.cancel() }
        var head = "HTTP/1.1 \(partial ? "206 Partial Content" : "200 OK")\r\nContent-Type: \(media.mime)\r\nContent-Length: \(end - start + 1)\r\nAccept-Ranges: bytes\r\nConnection: close\r\nAccess-Control-Allow-Origin: *\r\ntransferMode.dlna.org: \(media.isPhoto ? "Interactive" : "Streaming")\r\ncontentFeatures.dlna.org: DLNA.ORG_OP=01\r\n"
        if partial { head += "Content-Range: bytes \(start)-\(end)/\(size)\r\n" }
        try? file.seek(toOffset: start)
        let body = !request.hasPrefix("HEAD")
        c.send(content: Data((head + "\r\n").utf8), completion: .contentProcessed { [weak self] _ in
            if body { self?.pump(c, file, end - start + 1) } else { c.cancel() }
        })
    }

    private func pump(_ c: NWConnection, _ file: FileHandle, _ left: UInt64) {
        guard left > 0, let chunk = try? file.read(upToCount: Int(min(left, 262_144))), !chunk.isEmpty else {
            return c.send(content: nil, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
        }
        c.send(content: chunk, completion: .contentProcessed { [weak self] error in
            if error == nil { self?.pump(c, file, left - UInt64(chunk.count)) } else { c.cancel() }
        })
    }
}

func localIP() -> String? {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return nil }
    defer { freeifaddrs(list) }
    for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
        let i = p.pointee
        guard let a = i.ifa_addr, a.pointee.sa_family == UInt8(AF_INET),
              String(cString: i.ifa_name) == "en0" else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        getnameinfo(a, socklen_t(a.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
        return String(cString: host)
    }
    return nil
}

// MARK: DLNA

struct DLNA: Hashable {
    let name: String, control: URL
    let rendering: URL?

    /// Unicast search of each address, so no multicast entitlement is needed.
    static func search(_ hosts: [String]) async -> [DLNA] {
        let locations = await Task.detached { () -> Set<String> in
            let s = socket(AF_INET, SOCK_DGRAM, 0)
            guard s >= 0 else { return [] }
            defer { close(s) }
            var wait = timeval(tv_sec: 0, tv_usec: 300_000)
            setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
            for host in hosts {
                let msg = "M-SEARCH * HTTP/1.1\r\nHOST: \(host):1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: urn:schemas-upnp-org:service:AVTransport:1\r\n\r\n"
                var to = sockaddr_in()
                to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                to.sin_family = sa_family_t(AF_INET)
                to.sin_port = UInt16(1900).bigEndian
                to.sin_addr.s_addr = inet_addr(host)
                _ = withUnsafePointer(to: &to) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(s, msg, msg.utf8.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                usleep(2000)
            }
            var found = Set<String>()
            var buf = [UInt8](repeating: 0, count: 2048)
            let end = Date().addingTimeInterval(3)
            while Date() < end {
                let n = recv(s, &buf, buf.count, 0)
                guard n > 0 else { continue }
                for line in String(decoding: buf[0..<n], as: UTF8.self).components(separatedBy: "\r\n")
                where line.lowercased().hasPrefix("location:") {
                    found.insert(line.dropFirst(9).trimmingCharacters(in: .whitespaces))
                }
            }
            return found
        }.value

        var result: [DLNA] = []
        for location in locations {
            guard let url = URL(string: location), let (data, _) = try? await URLSession.shared.data(from: url) else { continue }
            let xml = String(decoding: data, as: UTF8.self)
            guard let service = xml.components(separatedBy: "</service>").first(where: { $0.contains("service:AVTransport:") }),
                  let path = tag("controlURL", service),
                  let control = URL(string: path, relativeTo: url)?.absoluteURL else { continue }
            let volumePath = xml.components(separatedBy: "</service>").first { $0.contains("service:RenderingControl:") }.flatMap { tag("controlURL", $0) }
            let rendering = volumePath.flatMap { URL(string: $0, relativeTo: url)?.absoluteURL }
            result.append(DLNA(name: tag("friendlyName", xml) ?? url.host ?? "DLNA device", control: control, rendering: rendering))
        }
        return result
    }

    static func tag(_ name: String, _ xml: String) -> String? {
        guard let a = xml.range(of: "<\(name)>"), let b = xml.range(of: "</\(name)>", range: a.upperBound..<xml.endIndex) else { return nil }
        return String(xml[a.upperBound..<b.lowerBound])
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    @discardableResult
    func send(_ action: String, _ args: String = "", service: String = "AVTransport") async throws -> String {
        guard let address = service == "AVTransport" ? control : rendering else { throw URLError(.unsupportedURL) }
        var r = URLRequest(url: address, timeoutInterval: 8)
        r.httpMethod = "POST"
        r.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        r.setValue("\"urn:schemas-upnp-org:service:\(service):1#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        r.httpBody = Data("<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:\(action) xmlns:u=\"urn:schemas-upnp-org:service:\(service):1\"><InstanceID>0</InstanceID>\(args)</u:\(action)></s:Body></s:Envelope>".utf8)
        let (data, response) = try await URLSession.shared.data(for: r)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return String(decoding: data, as: UTF8.self)
    }

    func load(_ url: String, _ m: Media) async throws {
        let kind = m.isPhoto ? "imageItem.photo" : m.isMusic ? "audioItem.musicTrack" : "videoItem"
        let didl = "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\"><item id=\"0\" parentID=\"-1\" restricted=\"1\"><dc:title>\(Self.escape(m.name))</dc:title><upnp:class>object.item.\(kind)</upnp:class><res protocolInfo=\"http-get:*:\(m.mime):*\">\(url)</res></item></DIDL-Lite>"
        _ = try? await send("Stop")
        try await send("SetAVTransportURI", "<CurrentURI>\(url)</CurrentURI><CurrentURIMetaData>\(Self.escape(didl))</CurrentURIMetaData>")
        try await send("Play", "<Speed>1</Speed>")
    }
}

// MARK: Google Cast

final class Cast: @unchecked Sendable {
    private let connection: NWConnection
    private var timer: Timer?
    private var request = 1, session: String?, transport: String?, mediaSession: Int?
    private var pending: [String: Any]?
    var onStatus: (@MainActor @Sendable (Double, Double?, Bool) -> Void)?
    var onError: (@MainActor @Sendable () -> Void)?
    var onVolume: (@MainActor @Sendable (Double) -> Void)?
    private let base = "urn:x-cast:com.google.cast."

    init(_ endpoint: NWEndpoint, url: String, media: Media) {
        let tls = NWProtocolTLS.Options()
        // Cast devices use self-signed certificates on the local network.
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, done in done(true) }, .main)
        connection = NWConnection(to: endpoint, using: NWParameters(tls: tls))
        pending = ["contentId": url, "contentType": media.mime, "streamType": media.isPhoto ? "NONE" : "BUFFERED",
                   "metadata": ["metadataType": 0, "title": media.name]]
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state {
                send("tp.connection", ["type": "CONNECT"])
                send("receiver", ["type": "LAUNCH", "appId": "CC1AD845"])
                receive()
            }
            if case .failed = state { fail() }
        }
        connection.start(queue: .main)
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            send("tp.heartbeat", ["type": "PING"])
            if mediaSession != nil { control("GET_STATUS") }
        }
    }

    private func fail() { let cb = onError; Task { @MainActor in cb?() } }

    func control(_ type: String, _ extra: [String: Any] = [:]) {
        guard let mediaSession, let transport else { return }
        send("media", extra.merging(["type": type, "mediaSessionId": mediaSession]) { a, _ in a }, to: transport)
    }

    func setVolume(_ level: Double) { send("receiver", ["type": "SET_VOLUME", "volume": ["level": level]]) }

    func close() {
        if let session { send("receiver", ["type": "STOP", "sessionId": session]) }
        timer?.invalidate()
        let c = connection
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { c.cancel() }
    }

    private func send(_ space: String, _ body: [String: Any], to: String = "receiver-0") {
        var body = body
        if space == "receiver" || space == "media" { body["requestId"] = request; request += 1 }
        guard let json = try? JSONSerialization.data(withJSONObject: body) else { return }
        var m = Data([0x08, 0])
        func field(_ tag: UInt8, _ value: Data) {
            m.append(tag)
            var n = value.count
            repeat { m.append(UInt8(n & 127) | (n > 127 ? 128 : 0)); n >>= 7 } while n > 0
            m.append(value)
        }
        field(0x12, Data("sender-0".utf8)); field(0x1a, Data(to.utf8)); field(0x22, Data((base + space).utf8))
        m.append(contentsOf: [0x28, 0]); field(0x32, json)
        var length = UInt32(m.count).bigEndian
        connection.send(content: Data(bytes: &length, count: 4) + m, completion: .idempotent)
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] head, _, _, _ in
            guard let self, let head, head.count == 4 else { return }
            let length = head.reduce(0) { $0 << 8 | Int($1) }
            guard length > 0, length < 1_000_000 else { return fail() }
            connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, _, _ in
                guard let self, let data else { return }
                handle([UInt8](data))
                receive()
            }
        }
    }

    private func handle(_ bytes: [UInt8]) {
        var i = 0, payload: [UInt8] = []
        func varint() -> Int {
            var v = 0, shift = 0
            while i < bytes.count, shift < 35 {
                let b = bytes[i]; i += 1
                v |= Int(b & 127) << shift; shift += 7
                if b < 128 { break }
            }
            return v
        }
        while i < bytes.count {
            let key = varint(), value = varint()
            if key & 7 == 2 {
                guard value >= 0, i + value <= bytes.count else { return }
                if key >> 3 == 6 { payload = Array(bytes[i..<i + value]) }
                i += value
            }
        }
        guard let json = try? JSONSerialization.jsonObject(with: Data(payload)) as? [String: Any],
              let type = json["type"] as? String else { return }
        switch type {
        case "PING": send("tp.heartbeat", ["type": "PONG"])
        case "RECEIVER_STATUS":
            if let v = (json["status"] as? [String: Any])?["volume"] as? [String: Any], let level = v["level"] as? Double {
                let cb = onVolume
                Task { @MainActor in cb?(level) }
            }
            guard transport == nil,
                  let apps = (json["status"] as? [String: Any])?["applications"] as? [[String: Any]],
                  let app = apps.first(where: { $0["appId"] as? String == "CC1AD845" }),
                  let id = app["transportId"] as? String, let media = pending else { return }
            transport = id; session = app["sessionId"] as? String
            send("tp.connection", ["type": "CONNECT"], to: id)
            send("media", ["type": "LOAD", "autoplay": true, "media": media], to: id)
        case "MEDIA_STATUS":
            guard let s = (json["status"] as? [[String: Any]])?.first else { return }
            mediaSession = s["mediaSessionId"] as? Int
            let time = s["currentTime"] as? Double ?? 0
            let total = (s["media"] as? [String: Any])?["duration"] as? Double
            let playing = s["playerState"] as? String != "PAUSED"
            let cb = onStatus
            Task { @MainActor in cb?(time, total, playing) }
        case "LOAD_FAILED", "LAUNCH_ERROR": fail()
        default: break
        }
    }
}

// MARK: Model

struct Device: Identifiable, Hashable {
    enum Kind: Hashable { case cast(NWEndpoint), dlna(DLNA) }
    let name: String, kind: Kind
    var id: Kind { kind }
}

@MainActor @Observable final class Model {
    var media: Media?
    var device: Device?
    var player: AVPlayer?
    var casts: [Device] = []
    var dlnas: [Device] = []
    var time = 0.0
    var duration = 0.0
    var playing = false
    var scanning = false
    var busy = false
    var seeking = false
    var volume: Double?
    var adjusting = false
    var message: String?
    private let server = Server()
    private var cast: Cast?
    private var browser: NWBrowser?
    private var poll: Task<Void, Never>?

    func scan(manual: String = "") {
        if browser == nil {
            let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_googlecast._tcp", domain: nil), using: .tcp)
            b.browseResultsChangedHandler = { [weak self] results, _ in
                let found = results.map { r -> Device in
                    var name = "Cast device"
                    if case .bonjour(let txt) = r.metadata, let fn = txt["fn"] { name = fn }
                    return Device(name: name, kind: .cast(r.endpoint))
                }
                Task { @MainActor in self?.casts = found }
            }
            b.start(queue: .main)
            browser = b
        }
        guard !scanning else { return }
        var hosts = [manual]
        if manual.isEmpty {
            guard let ip = localIP() else { message = "Join Wi-Fi, then scan again."; return }
            let prefix = ip.split(separator: ".").dropLast().joined(separator: ".")
            hosts = (1...254).map { "\(prefix).\($0)" }
        }
        scanning = true
        let targets = hosts
        Task {
            let found = await DLNA.search(targets).map { Device(name: $0.name, kind: .dlna($0)) }
            dlnas = Array(Set(dlnas + found))
            scanning = false
        }
    }

    func pick(_ m: Media) { stop(); media = m; message = nil }

    func start(on target: Device?) {
        guard let media else { message = "Choose something first."; return }
        stop()
        device = target; message = nil
        UIApplication.shared.isIdleTimerDisabled = true
        do {
            guard let target else {
                try AVAudioSession.sharedInstance().setCategory(.playback)
                try AVAudioSession.sharedInstance().setActive(true)
                if !media.isPhoto { player = AVPlayer(url: media.url); player?.play() }
                return
            }
            let url = try server.serve(media)
            switch target.kind {
            case .cast(let endpoint):
                let c = Cast(endpoint, url: url, media: media)
                c.onStatus = { [weak self] t, d, p in
                    guard let self else { return }
                    if !seeking { time = t }
                    if let d { duration = d }
                    playing = p
                }
                c.onError = { [weak self] in self?.message = "The device couldn’t play this. Try MP4, MP3 or JPEG." }
                c.onVolume = { [weak self] level in
                    guard let self, !adjusting else { return }
                    volume = level
                }
                cast = c; playing = true
            case .dlna(let d):
                busy = true
                poll = Task {
                    do { try await d.load(url, media); playing = true }
                    catch { if !Task.isCancelled { message = "The TV rejected this file." } }
                    busy = false
                    if let x = try? await d.send("GetVolume", "<Channel>Master</Channel>", service: "RenderingControl"),
                       !Task.isCancelled, let v = DLNA.tag("CurrentVolume", x).flatMap({ Double($0) }) { volume = v / 100 }
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        guard let x = try? await d.send("GetPositionInfo"), !Task.isCancelled else { continue }
                        if !seeking { time = seconds(DLNA.tag("RelTime", x)) }
                        duration = seconds(DLNA.tag("TrackDuration", x))
                    }
                }
            }
        } catch { message = "Couldn’t start. Check Wi-Fi and try again." }
    }

    private func seconds(_ s: String?) -> Double {
        (s ?? "").split(separator: ":").reduce(0) { $0 * 60 + (Double($1) ?? 0) }
    }

    func toggle() {
        guard let device else { return }
        if case .dlna(let d) = device.kind {
            let pause = playing
            Task {
                do { try await d.send(pause ? "Pause" : "Play", pause ? "" : "<Speed>1</Speed>"); playing = !pause }
                catch { message = "The TV didn’t respond." }
            }
        } else { cast?.control(playing ? "PAUSE" : "PLAY"); playing.toggle() }
    }

    func seek() {
        if case .dlna(let d) = device?.kind {
            let t = Int(time)
            let target = String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
            Task { _ = try? await d.send("Seek", "<Unit>REL_TIME</Unit><Target>\(target)</Target>"); seeking = false }
        } else { cast?.control("SEEK", ["currentTime": time]); seeking = false }
    }

    func applyVolume() {
        adjusting = false
        guard let volume else { return }
        if case .dlna(let d) = device?.kind {
            Task { _ = try? await d.send("SetVolume", "<Channel>Master</Channel><DesiredVolume>\(Int((volume * 100).rounded()))</DesiredVolume>", service: "RenderingControl") }
        } else { cast?.setVolume(volume) }
    }

    func stop() {
        poll?.cancel()
        if case .dlna(let d) = device?.kind { Task { _ = try? await d.send("Stop") } }
        cast?.close(); cast = nil
        player?.pause(); player = nil
        device = nil; time = 0; duration = 0; playing = false; busy = false; seeking = false; volume = nil; adjusting = false
        UIApplication.shared.isIdleTimerDisabled = false
    }
}

// MARK: Views

extension Color {
    static func adaptive(_ light: UInt, _ dark: UInt) -> Color {
        Color(UIColor { t in
            let h = t.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1)
        })
    }
    static let paper = adaptive(0xFAF9F5, 0x262624)
    static let card = adaptive(0xF0EEE6, 0x30302E)
    static let clay = adaptive(0xC6613F, 0xD97757)
}

struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = UIColor(Color.clay); v.activeTintColor = UIColor(Color.clay)
        v.prioritizesVideoDevices = false
        return v
    }
    func updateUIView(_ v: AVRoutePickerView, context: Context) {}
}

struct SystemVolume: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let v = MPVolumeView()
        v.tintColor = UIColor(Color.clay)
        return v
    }
    func updateUIView(_ v: MPVolumeView, context: Context) {}
}

struct ContentView: View {
    @State private var model = Model()
    @State private var photo: PhotosPickerItem?
    @State private var files = false
    @State private var devices = false
    @State private var ip = ""

    var body: some View {
        VStack(spacing: 20) {
            Text("Cast").font(.system(.largeTitle, design: .rounded, weight: .heavy)).frame(maxWidth: .infinity, alignment: .leading)
            preview.frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.card, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            Text(model.message ?? model.media?.name ?? "Choose something to cast")
                .lineLimit(2).multilineTextAlignment(.center)
            if model.device != nil { controls.transition(.move(edge: .bottom).combined(with: .opacity)) }
            if model.player != nil {
                SystemVolume().frame(height: 34)
                HStack {
                    Text("Speakers and AirPlay"); RoutePicker().frame(width: 44, height: 44)
                    Button("Stop") { model.stop() }
                }
            }
            HStack(spacing: 12) {
                PhotosPicker(selection: $photo, matching: .any(of: [.images, .videos]), preferredItemEncoding: .compatible) {
                    Label("Photos", systemImage: "photo").frame(maxWidth: .infinity)
                }
                Button { files = true } label: { Label("Files", systemImage: "folder").frame(maxWidth: .infinity) }
            }.buttonStyle(.bordered).controlSize(.large)
            Button { devices = true } label: {
                Label(model.device?.name ?? "Choose a device", systemImage: "tv").frame(maxWidth: .infinity)
            }.buttonStyle(.borderedProminent).controlSize(.large).disabled(model.media == nil)
        }
        .padding(20)
        .background(Color.paper.ignoresSafeArea())
        .tint(.clay)
        .fontDesign(.rounded)
        .fontWeight(.semibold)
        .buttonBorderShape(.capsule)
        .animation(.spring(duration: 0.4, bounce: 0.15), value: model.media)
        .animation(.spring(duration: 0.4, bounce: 0.15), value: model.device)
        .task(id: photo) {
            guard let photo else { return }
            do { if let p = try await photo.loadTransferable(type: Picked.self) { model.pick(p.media) } }
            catch { model.message = "Couldn’t load that item." }
            self.photo = nil
        }
        .fileImporter(isPresented: $files, allowedContentTypes: [.image, .movie, .audio]) { result in
            guard let url = try? result.get() else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            Task {
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                do { model.pick(try await Task.detached { try Media.prepare(url) }.value) }
                catch { model.message = "Couldn’t open that file." }
            }
        }
        .sheet(isPresented: $devices) { sheet.presentationDetents([.medium, .large]).tint(.clay).fontDesign(.rounded) }
    }

    @ViewBuilder private var preview: some View {
        if let player = model.player, model.media?.isMusic == false {
            VideoPlayer(player: player).clipShape(RoundedRectangle(cornerRadius: 24))
        } else if let m = model.media, m.isPhoto, let image = UIImage(contentsOfFile: m.url.path) {
            Image(uiImage: image).resizable().scaledToFit().padding(12)
        } else if let player = model.player {
            VideoPlayer(player: player).clipShape(RoundedRectangle(cornerRadius: 24))
        } else {
            Image(systemName: model.media == nil ? "tv" : model.media!.isMusic ? "music.note" : "film")
                .font(.system(size: 56, weight: .light)).foregroundStyle(Color.clay)
        }
    }

    private var controls: some View {
        @Bindable var model = model
        return VStack {
            if model.busy { ProgressView() }
            if model.media?.isPhoto == false {
                Slider(value: $model.time, in: 0...max(model.duration, model.time, 1)) { editing in
                    if editing { model.seeking = true } else { model.seek() }
                }.disabled(model.duration == 0)
            }
            HStack(spacing: 48) {
                if model.media?.isPhoto == false {
                    Button { model.toggle() } label: { Image(systemName: model.playing ? "pause.fill" : "play.fill") }
                }
                Button { model.stop() } label: { Image(systemName: "stop.fill") }
            }.font(.title)
            if model.volume != nil {
                HStack {
                    Image(systemName: "speaker.fill")
                    Slider(value: Binding(get: { model.volume ?? 0 }, set: { model.volume = $0 }), in: 0...1) { editing in
                        if editing { model.adjusting = true } else { model.applyVolume() }
                    }
                    Image(systemName: "speaker.wave.3.fill")
                }
            }
        }
    }

    private var sheet: some View {
        NavigationStack {
            List {
                Button("This iPhone, AirPlay or Bluetooth") { choose(nil) }
                Section("Google Cast") { ForEach(model.casts) { d in Button(d.name) { choose(d) } } }
                Section("DLNA") {
                    ForEach(model.dlnas) { d in Button(d.name) { choose(d) } }
                    if model.scanning { ProgressView() }
                    TextField("TV or speaker IP address", text: $ip)
                        .keyboardType(.numbersAndPunctuation).onSubmit { model.scan(manual: ip) }
                }
            }
            .scrollContentBackground(.hidden).background(Color.paper)
            .navigationTitle("Devices")
            .toolbar { Button("Scan") { model.scan() } }
            .onAppear { model.scan() }
        }
    }

    private func choose(_ d: Device?) { devices = false; model.start(on: d) }
}

@main struct CastApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}
