import Foundation
import Darwin

/// A UPnP AV / DLNA MediaRenderer found on the local network.
struct DLNARenderer: Hashable {
    let usn: String
    let name: String
    let location: URL
    let avTransportControlURL: URL?
    let renderingControlURL: URL?
    let deviceType: String

    var host: String { location.host ?? avTransportControlURL?.host ?? "" }
    var supportsPlayback: Bool { avTransportControlURL != nil }
}

/// Minimal DLNA control point: SSDP discovery + AVTransport SOAP calls.
///
/// CarWithin only controls a renderer. Video comes from the existing session-scoped HLS
/// endpoint, so no media bytes are pushed from the phone; the head unit pulls the live
/// playlist over HTTP. Audio stays on the iPhone (or its Bluetooth output).
final class DLNAController {
    private static let ssdpHost = "239.255.255.250"
    private static let ssdpPort: UInt16 = 1900
    private static let mediaRendererType = "urn:schemas-upnp-org:device:MediaRenderer:1"
    private static let allDevicesType = "ssdp:all"
    private static let avTransportType = "urn:schemas-upnp-org:service:AVTransport:1"
    private static let renderingControlType = "urn:schemas-upnp-org:service:RenderingControl:1"

    private let queue = DispatchQueue(label: "com.carwithin.dlna", qos: .utility)
    private var localAddress: String?
    private(set) var renderers: [DLNARenderer] = []
    private(set) var selected: DLNARenderer? {
        didSet { persist() }
    }
    private var currentStreamURL: URL?
    private var monitor: DispatchSourceTimer?
    private var scanning = false

    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onRenderers: (([DLNARenderer]) -> Void)?

    init() {
        let defaults = UserDefaults.standard
        guard let control = defaults.string(forKey: "dlnaControlURL").flatMap(URL.init(string:)),
              let location = defaults.string(forKey: "dlnaLocation").flatMap(URL.init(string:)) else { return }
        let name = defaults.string(forKey: "dlnaRendererName") ?? location.host ?? "DLNA"
        let rendering = defaults.string(forKey: "dlnaRenderingControlURL").flatMap(URL.init(string:))
        selected = DLNARenderer(usn: location.absoluteString, name: name, location: location,
                                avTransportControlURL: control, renderingControlURL: rendering,
                                deviceType: Self.mediaRendererType)
    }

    func configure(localAddress: String?) { self.localAddress = localAddress }

    // MARK: Discovery

    func scan() {
        queue.async { [weak self] in
            guard let self, !self.scanning else { return }
            guard let address = self.localAddress, !address.isEmpty else {
                self.state(CWL("DLNA：请先连接 Wi-Fi 再扫描车机。"))
                return
            }
            self.scanning = true
            self.state(CWL("DLNA：正在扫描同一局域网的 UPnP/DLNA 设备…"))
            let locations = self.ssdp(localAddress: address)
            guard !locations.isEmpty else {
                self.scanning = false
                self.renderersChanged()
                self.state(CWL("DLNA：未发现 UPnP/DLNA 设备，可手动填写控制地址。"))
                return
            }
            let group = DispatchGroup()
            let lock = NSLock()
            var found: [DLNARenderer] = []
            for (location, usn) in locations {
                group.enter()
                self.fetchDescription(location: location, usn: usn) { renderer in
                    if let renderer {
                        lock.lock(); found.append(renderer); lock.unlock()
                    }
                    group.leave()
                }
            }
            group.wait()
            found.sort { lhs, rhs in
                if lhs.supportsPlayback != rhs.supportsPlayback { return lhs.supportsPlayback }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            self.renderers = found
            self.scanning = false
            self.renderersChanged()
            if self.selected == nil, let first = found.first(where: { $0.supportsPlayback }) {
                self.selected = first
                self.state(CWL("DLNA：已自动选择 {1}", [first.name]))
            } else {
                let playable = found.filter { $0.supportsPlayback }.count
                self.state(CWL("DLNA：发现 {1} 台设备，其中 {2} 台可投屏。",
                               [String(describing: found.count), String(describing: playable)]))
            }
        }
    }

    /// One SSDP M-SEARCH round. Runs on the controller queue; blocking is bounded to ~4 s.
    private func ssdp(localAddress: String) -> [(URL, String)] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            log(CWL("DLNA：无法创建 SSDP 套接字（errno \(errno)）"))
            return []
        }
        defer { close(fd) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))
        // Bind to the SSDP port itself, not a random one. Many renderers (Macast included)
        // never reply to M-SEARCH but announce themselves with ssdp:alive NOTIFY packets
        // sent to 239.255.255.250:1900. A socket on a random port cannot receive them.
        func bindSSDP(port: UInt16) -> Int32 {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(port).bigEndian
            address.sin_addr.s_addr = inet_addr("0.0.0.0")
            return withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        var bound = bindSSDP(port: Self.ssdpPort)
        var listeningToNotify = bound == 0
        if bound != 0 {
            // Port 1900 unavailable: fall back to an ephemeral port and rely on M-SEARCH
            // unicast replies only (some other renderers do answer those).
            listeningToNotify = false
            bound = bindSSDP(port: 0)
        }
        guard bound == 0 else {
            log(CWL("DLNA：SSDP 绑定失败（errno \(errno)）"))
            return []
        }
        if !listeningToNotify {
            log(CWL("DLNA：1900 端口被占用，只能依靠 M-SEARCH 回应发现设备。"))
        }
        let preferred = inet_addr(localAddress)
        var interfaceAddress = in_addr(s_addr: preferred == INADDR_NONE ? inet_addr("0.0.0.0") : preferred)
        if setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &interfaceAddress,
                      socklen_t(MemoryLayout<in_addr>.size)) != 0 {
            log(CWL("DLNA：无法指定扫描网卡，改用默认接口（errno \(errno)）。"))
        }
        var membership = ip_mreq(imr_multiaddr: in_addr(s_addr: inet_addr(Self.ssdpHost)),
                                 imr_interface: interfaceAddress)
        if setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &membership,
                      socklen_t(MemoryLayout<ip_mreq>.size)) != 0 {
            membership.imr_interface.s_addr = inet_addr("0.0.0.0")
            if setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &membership,
                          socklen_t(MemoryLayout<ip_mreq>.size)) != 0 {
                log(CWL("DLNA：加入 SSDP 组播失败（errno \(errno)）。"))
                return []
            }
        }

        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = in_port_t(Self.ssdpPort).bigEndian
        target.sin_addr.s_addr = inet_addr(Self.ssdpHost)
        // Ask both for renderers and for all UPnP devices so non-renderer devices
        // (MediaServer, phones, routers) can be shown in the list as non-playable.
        for searchTarget in [Self.mediaRendererType, Self.allDevicesType] {
            let request = "M-SEARCH * HTTP/1.1\r\n" +
                "HOST: \(Self.ssdpHost):\(Self.ssdpPort)\r\n" +
                "MAN: \"ssdp:discover\"\r\n" +
                "MX: 2\r\n" +
                "ST: \(searchTarget)\r\n" +
                "USER-AGENT: CarWithin/1.0 UPnP/1.1\r\n\r\n"
            let bytes = Array(request.utf8)
            for _ in 0..<2 {
                _ = bytes.withUnsafeBytes { raw in
                    withUnsafePointer(to: &target) { pointer in
                        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(fd, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
        }

        var results: [String: (URL, String)] = [:]
        // NOTIFY is periodic rather than triggered, so listen long enough to catch a
        // repeat announcement (Macast re-announces every few seconds).
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = withUnsafeMutablePointer(to: &descriptor) { poll($0, 1, 400) }
            guard ready > 0, descriptor.revents & Int16(POLLIN) != 0 else { continue }
            var buffer = [CChar](repeating: 0, count: 8192)
            let count = buffer.withUnsafeMutableBytes { raw in
                var from = sockaddr_in()
                return withUnsafeMutablePointer(to: &from) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                        return recvfrom(fd, raw.baseAddress, raw.count, 0, socketAddress, &length)
                    }
                }
            }
            guard count > 0 else { continue }
            let text = String(decoding: buffer.prefix(count).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let headers = text.components(separatedBy: "\r\n")
            var location: URL?
            var usn = ""
            for line in headers {
                let colon = line.firstIndex(of: ":") ?? line.endIndex
                let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let value = colon < line.endIndex ? String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces) : ""
                if key == "location" { location = URL(string: value) }
                if key == "usn" { usn = value }
            }
            guard let location, results[location.absoluteString] == nil else { continue }
            results[location.absoluteString] = (location, usn)
        }
        return Array(results.values)
    }

    private func fetchDescription(location: URL, usn: String, completion: @escaping (DLNARenderer?) -> Void) {
        var request = URLRequest(url: location, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.setValue("CarWithin/1.0 UPnP/1.1", forHTTPHeaderField: "USER-AGENT")
        URLSession.shared.dataTask(with: request) { data, _, error in
            guard let data, error == nil else { completion(nil); return }
            let parser = DescriptionParser(base: location)
            let xmlParser = XMLParser(data: data)
            xmlParser.delegate = parser
            guard xmlParser.parse() else { completion(nil); return }
            completion(DLNARenderer(usn: usn, name: parser.name.isEmpty ? (location.host ?? "DLNA") : parser.name,
                                    location: location, avTransportControlURL: parser.avTransportControlURL,
                                    renderingControlURL: parser.renderingControlControlURL,
                                    deviceType: parser.deviceType))
        }.resume()
    }

    private final class DescriptionParser: NSObject, XMLParserDelegate {
        private let base: URL
        private var element = ""
        private var text = ""
        private var serviceType = ""
        private(set) var name = ""
        private(set) var deviceType = ""
        private(set) var avTransportControlURL: URL?
        private(set) var renderingControlControlURL: URL?

        init(base: URL) { self.base = base }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            element = elementName
            text = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch elementName.lowercased() {
            case "friendlyname": name = value
            case "devicetype": deviceType = value
            case "servicetype": serviceType = value
            case "controlurl":
                let resolved = URL(string: value, relativeTo: base)?.absoluteURL
                if serviceType.localizedCaseInsensitiveContains("avtransport:1") {
                    avTransportControlURL = resolved
                } else if serviceType.localizedCaseInsensitiveContains("renderingcontrol:1") {
                    renderingControlControlURL = resolved
                }
            case "service": serviceType = ""
            default: break
            }
            element = ""
            text = ""
        }

    }

    // MARK: Selection

    func select(_ renderer: DLNARenderer) {
        queue.async { [weak self] in
            guard let self else { return }
            self.selected = renderer
            self.renderersChanged()
            self.state(CWL("DLNA：已选择 {1}", [renderer.name]))
            if let url = self.currentStreamURL { self.castOnQueue(streamURL: url) }
        }
    }

    /// Accepts either a full AVTransport control URL or a bare host / device description URL.
    func selectManual(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        queue.async { [weak self] in
            guard let self, !trimmed.isEmpty else { return }
            let candidate = trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") ? trimmed : "http://\(trimmed)"
            guard             var url = URL(string: candidate), let host = url.host else {
                self.state(CWL("DLNA：请输入有效的车机地址。"))
                return
            }
            var control = url
            var location = url
            var name = host
            var rendering: URL?
            var deviceType = Self.mediaRendererType
            // A bare host (or a description XML) does not tell us the SOAP path. Macast,
            // for example, uses /AVTransport/action instead of /AVTransport/control.
            if url.path.isEmpty || url.path == "/" || url.pathExtension.lowercased() == "xml" {
                let group = DispatchGroup()
                var discovered: DLNARenderer?
                // Try the standard device-description locations. Macast serves the real
                // XML at lowercase /description.xml while /Description.xml is its web UI,
                // so a bare host must probe both and use whichever yields AVTransport.
                var candidates: [URL] = []
                if url.path.isEmpty || url.path == "/" {
                    candidates = [url.appendingPathComponent("description.xml"),
                                  url.appendingPathComponent("Description.xml")]
                } else {
                    candidates = [url]
                }
                for candidateURL in candidates where discovered?.avTransportControlURL == nil {
                    group.enter()
                    self.fetchDescription(location: candidateURL, usn: "") { found in
                        if found?.avTransportControlURL != nil { discovered = found }
                        group.leave()
                    }
                    group.wait()
                }
                if let found = discovered, let foundControl = found.avTransportControlURL {
                    control = foundControl
                    location = found.location
                    name = found.name
                    rendering = found.renderingControlURL
                    deviceType = found.deviceType
                } else {
                    let base = candidate.hasSuffix("/") ? String(candidate.dropLast()) : candidate
                    control = URL(string: base + "/AVTransport/control") ?? url
                }
            }
            let renderer = DLNARenderer(usn: location.absoluteString, name: name, location: location,
                                        avTransportControlURL: control, renderingControlURL: rendering,
                                        deviceType: deviceType)
            self.selected = renderer
            self.state(CWL("DLNA：已使用手动地址 {1}", [host]))
            if let stream = self.currentStreamURL { self.castOnQueue(streamURL: stream) }
        }
    }

    private func persist() {
        let defaults = UserDefaults.standard
        if let renderer = selected {
            if let control = renderer.avTransportControlURL {
                defaults.set(control.absoluteString, forKey: "dlnaControlURL")
            } else {
                defaults.removeObject(forKey: "dlnaControlURL")
            }
            defaults.set(renderer.location.absoluteString, forKey: "dlnaLocation")
            defaults.set(renderer.name, forKey: "dlnaRendererName")
            if let rendering = renderer.renderingControlURL {
                defaults.set(rendering.absoluteString, forKey: "dlnaRenderingControlURL")
            } else {
                defaults.removeObject(forKey: "dlnaRenderingControlURL")
            }
        } else {
            for key in ["dlnaControlURL", "dlnaLocation", "dlnaRendererName", "dlnaRenderingControlURL"] {
                defaults.removeObject(forKey: key)
            }
        }
    }

    // MARK: Playback

    func cast(streamURL: URL) {
        queue.async { [weak self] in self?.castOnQueue(streamURL: streamURL) }
    }

    private func castOnQueue(streamURL: URL) {
        guard let renderer = selected else {
            state(CWL("DLNA：请先扫描或填写车机地址。"))
            return
        }
        guard let control = renderer.avTransportControlURL else {
            state(CWL("DLNA：{1} 不是 DLNA 渲染器（没有 AVTransport 服务），无法投屏。", [renderer.name]))
            return
        }
        currentStreamURL = streamURL
        state(CWL("DLNA：正在向 {1} 发送直播地址…", [renderer.name]))
        let metadata = """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/"><item id="carwithin-live" parentID="-1" restricted="1"><dc:title>CarWithin Live</dc:title><upnp:class>object.item.videoItem</upnp:class><res protocolInfo="http-get:*:video/mp4:*">\(escape(streamURL.absoluteString))</res></item></DIDL-Lite>
        """
        let arguments = "<InstanceID>0</InstanceID><CurrentURI>\(escape(streamURL.absoluteString))</CurrentURI>" +
            "<CurrentURIMetaData>\(escape(metadata))</CurrentURIMetaData>"
        soap(service: "AVTransport", controlURL: control, action: "SetAVTransportURI", arguments: arguments) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.state(CWL("DLNA：设置播放地址失败：{1}", [error.localizedDescription]))
            case .success(let response):
                if Self.isFault(response) {
                    self.state(CWL("DLNA：车机拒绝了播放地址（可能是直播格式不受支持）。"))
                    return
                }
                self.playOnQueue(renderer: renderer)
            }
        }
    }

    private func playOnQueue(renderer: DLNARenderer) {
        guard let control = renderer.avTransportControlURL else { return }
        soap(service: "AVTransport", controlURL: control, action: "Play",
             arguments: "<InstanceID>0</InstanceID><Speed>1</Speed>") { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.state(CWL("DLNA：播放指令失败：{1}", [error.localizedDescription]))
            case .success(let response):
                if Self.isFault(response) {
                    self.state(CWL("DLNA：车机拒绝播放，请确认它支持 HLS 直播地址。"))
                    return
                }
                self.state(CWL("DLNA：已开始投屏到 {1}（触控和声音仍在 iPhone）。", [renderer.name]))
                self.startMonitor()
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.monitor?.cancel(); self.monitor = nil
            self.currentStreamURL = nil
            guard let renderer = self.selected, let control = renderer.avTransportControlURL else { return }
            self.soap(service: "AVTransport", controlURL: control, action: "Stop",
                      arguments: "<InstanceID>0</InstanceID>") { [weak self] result in
                if case .failure(let error) = result {
                    self?.log(CWL("DLNA：停止播放时出错：{1}", [error.localizedDescription]))
                }
            }
        }
    }

    private func startMonitor() {
        monitor?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 8, repeating: 8)
        timer.setEventHandler { [weak self] in self?.checkTransport() }
        timer.resume()
        monitor = timer
    }

    private func checkTransport() {
        guard let renderer = selected, let control = renderer.avTransportControlURL, currentStreamURL != nil else { return }
        soap(service: "AVTransport", controlURL: control, action: "GetTransportInfo",
             arguments: "<InstanceID>0</InstanceID>") { [weak self] result in
            guard let self, let xml = try? result.get(), !Self.isFault(xml) else { return }
            let state = Self.tag("CurrentTransportState", in: xml) ?? ""
            if state.localizedCaseInsensitiveContains("STOPPED") || state.localizedCaseInsensitiveContains("NO_MEDIA") {
                self.log(CWL("DLNA：车机已停止，正在恢复播放。"))
                self.playOnQueue(renderer: renderer)
            }
        }
    }

    // MARK: SOAP helpers

    private func soap(service: String, controlURL: URL, action: String, arguments: String,
                      completion: @escaping (Result<String, Error>) -> Void) {
        var request = URLRequest(url: controlURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"urn:schemas-upnp-org:service:\(service):1#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        request.setValue("CarWithin/1.0 UPnP/1.1", forHTTPHeaderField: "USER-AGENT")
        request.httpBody = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:\(action) xmlns:u="urn:schemas-upnp-org:service:\(service):1">\(arguments)</u:\(action)></s:Body></s:Envelope>
        """.data(using: .utf8)
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error { completion(.failure(error)); return }
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                completion(.failure(DLNAError.http(code)))
                return
            }
            completion(.success(String(decoding: data ?? Data(), as: UTF8.self)))
        }.resume()
    }

    private static func isFault(_ xml: String) -> Bool {
        xml.localizedCaseInsensitiveContains("<s:Fault") || xml.localizedCaseInsensitiveContains(":Fault>")
    }

    private static func tag(_ name: String, in xml: String) -> String? {
        let pattern = "<(?:[A-Za-z0-9_]+:)?\(name)>([^<]*)</(?:[A-Za-z0-9_]+:)?\(name)>"
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(xml.startIndex..., in: xml)
        guard let match = expression.firstMatch(in: xml, range: range),
              let value = Range(match.range(at: 1), in: xml) else { return nil }
        return String(xml[value]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private func renderersChanged() {
        let list = renderers
        DispatchQueue.main.async { [weak self] in self?.onRenderers?(list) }
    }
    private func state(_ message: String) { DispatchQueue.main.async { [weak self] in self?.onState?(message) } }
    private func log(_ message: String) { DispatchQueue.main.async { [weak self] in self?.onLog?(message) } }
}

enum DLNAError: LocalizedError {
    case http(Int)
    var errorDescription: String? {
        switch self {
        case .http(let code): return CWL("DLNA 车机返回 HTTP {1}", [String(describing: code)])
        }
    }
}
