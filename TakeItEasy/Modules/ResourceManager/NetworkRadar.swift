import CoreWLAN
import Network
import SwiftUI

/// Devices on the same Wi-Fi network. Scans only when asked: an empty packet to every address makes
/// macOS ask who is there (ARP), and whoever answers ends up in the ARP table. Nothing leaves the LAN.
@Observable
final class NetworkRadar {
    private(set) var devices: [LANDevice] = []
    private(set) var scanning = false
    /// macOS hides the whole neighbor table from apps without the Local Network permission.
    private(set) var blocked = false
    /// Only to make macOS show the Local Network prompt: raw packets alone may not.
    private var browser: NWBrowser?

    func scan() {
        guard !scanning else { return }
        scanning = true
        let preferred = CWWiFiClient.shared().interface()?.interfaceName
        let browser = NWBrowser(for: .bonjour(type: "_http._tcp", domain: nil), using: .tcp)
        browser.start(queue: .main)
        self.browser = browser
        Task {
            (devices, blocked) = await Task.detached { LAN.devices(preferred: preferred) }.value
            scanning = false
            browser.cancel()
            // Names come one by one: a device without one takes seconds to give up.
            await withTaskGroup(of: (String, String?).self) { group in
                for device in devices {
                    let ip = device.ip
                    group.addTask { (ip, await Task.detached { LAN.hostName(ip) }.value) }
                }
                for await (ip, name) in group {
                    if let name, let i = devices.firstIndex(where: { $0.ip == ip }) { devices[i].name = name }
                }
            }
        }
    }
}

nonisolated struct LANDevice: Identifiable, Sendable {
    enum Kind: Sendable { case router, thisMac, privateAddress, other }
    let ip: String
    var kind: Kind
    var name: String?
    var mac: String?
    var brand: String?
    var id: String { ip }
}

nonisolated enum LAN {
    /// Blocks for about a second.
    static func devices(preferred: String?) -> ([LANDevice], blocked: Bool) {
        guard let local = interface(preferred: preferred) else { return ([], false) }
        sweep(local)
        Thread.sleep(forTimeInterval: 1)
        let router = gateway()
        // Read in process: an `arp` child gets an empty table even with the Local Network permission.
        // After a sweep it lists every address, answered or not: empty means it is hidden from us.
        let table = neighborTable()
        var found = parseTable(table, interface: if_nametoindex(local.name)).map {
            LANDevice(ip: $0.ip, kind: $0.ip == router ? .router : isPrivate(mac: $0.mac) ? .privateAddress : .other, mac: $0.mac)
        }
        found.removeAll { $0.ip == string(local.address) }
        found.append(LANDevice(ip: string(local.address), kind: .thisMac, mac: hardwareAddress(local.name)))
        let brands = vendors(for: found.compactMap(\.mac))
        for i in found.indices { found[i].brand = found[i].mac.flatMap { brands[prefix($0)] } }
        return (found.sorted { number($0.ip) < number($1.ip) }, table.isEmpty)
    }

    /// The kernel's ARP table, as routing messages.
    private static func neighborTable() -> [UInt8] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, 0x400] // 0x400: RTF_LLINFO
        var size = 0
        guard sysctl(&mib, 6, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 6, &buffer, &size, nil, 0) == 0 else { return [] }
        return Array(buffer.prefix(size))
    }

    private static let headerSize = 92 // sizeof(rt_msghdr), which Swift doesn't import

    /// (ip, mac) of the answered entries on `interface`; broadcast and multicast addresses are left out.
    /// Each message is a header, a sockaddr_in (the IP) and a sockaddr_dl (the MAC).
    static func parseTable(_ table: [UInt8], interface: UInt32) -> [(ip: String, mac: String)] {
        var result: [(ip: String, mac: String)] = []
        var start = 0
        while start + headerSize <= table.count {
            let length = Int(table[start]) | Int(table[start + 1]) << 8
            guard length >= headerSize, start + length <= table.count else { break }
            let message = Array(table[start..<start + length])
            start += length
            let index = UInt32(message[4]) | UInt32(message[5]) << 8
            let address = headerSize
            guard index == interface, message.count > address + 8 else { continue }
            let link = address + ((Int(message[address]) + 3) & ~3) // sockaddrs are 4-byte aligned
            guard message.count >= link + 8, message[link + 1] == UInt8(AF_LINK) else { continue }
            let first = link + 8 + Int(message[link + 5]) // past the interface name
            guard message[link + 6] == 6, message.count >= first + 6, message[first] & 1 == 0 else { continue }
            let ip = message[address + 4..<address + 8].map(String.init).joined(separator: ".")
            let mac = message[first..<first + 6].map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined(separator: ":")
            result.append((ip, mac))
        }
        return result
    }

    /// The first three bytes, which name the maker.
    private static func prefix(_ mac: String) -> String { String(mac.filter { $0 != ":" }.prefix(6)).uppercased() }

    /// Reads the bundled list (from Wireshark's `manuf`) only during a scan and keeps just the matches.
    private static func vendors(for macs: [String]) -> [String: String] {
        let wanted = Set(macs.filter { !isPrivate(mac: $0) }.map(prefix))
        guard let url = Bundle.main.url(forResource: "oui", withExtension: "txt"),
              let list = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var result: [String: String] = [:]
        for line in list.split(separator: "\n") where wanted.contains(String(line.prefix(6))) {
            result[String(line.prefix(6))] = String(line.dropFirst(7))
        }
        return result
    }

    private static func hardwareAddress(_ interface: String) -> String? {
        let words = run("/sbin/ifconfig", [interface, "ether"]).split(whereSeparator: \.isWhitespace)
        let mac = words.firstIndex(of: "ether").flatMap { words.indices.contains($0 + 1) ? String(words[$0 + 1]) : nil }
        return mac == "02:00:00:00:00:00" ? nil : mac // macOS may answer apps with this placeholder
    }

    /// Phones and laptops often hide behind a random MAC: the "locally administered" bit says so.
    static func isPrivate(mac: String) -> Bool {
        UInt8(mac.prefix { $0 != ":" }, radix: 16).map { $0 & 2 != 0 } ?? false
    }

    static func hostName(_ ip: String) -> String? {
        var address = socketAddress(ip)
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, socklen_t(MemoryLayout<sockaddr_in>.size), &host, socklen_t(host.count), nil, 0, NI_NAMEREQD)
            }
        }
        guard status == 0 else { return nil }
        let name = String(decoding: host.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        return name.split(separator: ".").first.map(String.init)
    }

    private struct Interface { let name: String; let address: UInt32; let mask: UInt32 } // host byte order

    /// The Wi-Fi interface, or the first wired one with an IPv4 address.
    private static func interface(preferred: String?) -> Interface? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var found: [Interface] = []
        for pointer in sequence(first: list, next: { $0?.pointee.ifa_next }) {
            guard let entry = pointer?.pointee, let address = entry.ifa_addr, let mask = entry.ifa_netmask,
                  address.pointee.sa_family == UInt8(AF_INET), entry.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let name = String(cString: entry.ifa_name)
            guard name.hasPrefix("en") else { continue }
            func value(_ pointer: UnsafeMutablePointer<sockaddr>) -> UInt32 {
                pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            }
            found.append(Interface(name: name, address: value(address), mask: value(mask)))
        }
        return found.first { $0.name == preferred } ?? found.first
    }

    // ponytail: at most the /24 around this Mac; larger office networks would take thousands of packets.
    private static func sweep(_ local: Interface) {
        let mask = max(local.mask, 0xFFFF_FF00)
        let base = local.address & mask
        let socket = socket(AF_INET, SOCK_DGRAM, 0)
        guard socket >= 0 else { return }
        defer { close(socket) }
        for host in 1..<max(~mask, 1) {
            var address = socketAddress(string(base | host))
            address.sin_port = UInt16(9).bigEndian // "discard"
            _ = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(socket, "", 0, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private static func gateway() -> String? {
        run("/sbin/route", ["-n", "get", "default"]).split(separator: "\n")
            .first { $0.contains("gateway:") }?.split(separator: " ").last.map(String.init)
    }

    private static func socketAddress(_ ip: String) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        inet_pton(AF_INET, ip, &address.sin_addr)
        return address
    }

    private static func string(_ ip: UInt32) -> String {
        "\(ip >> 24).\(ip >> 16 & 255).\(ip >> 8 & 255).\(ip & 255)"
    }

    private static func number(_ ip: String) -> UInt32 {
        ip.split(separator: ".").reduce(0) { $0 << 8 | (UInt32($1) ?? 0) }
    }

    private static func run(_ path: String, _ arguments: [String]) -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = pipe
        guard (try? process.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    #if DEBUG
    static func selfCheck() {
        func message(ip: [UInt8], mac: [UInt8]) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: headerSize)
            bytes[4] = 7 // interface index
            bytes += [16, UInt8(AF_INET), 0, 0] + ip + [UInt8](repeating: 0, count: 8)
            bytes += [20, UInt8(AF_LINK), 7, 0, 6, 3, UInt8(mac.count), 0] + Array("en0".utf8) + mac
            bytes += [UInt8](repeating: 0, count: 20 - 11 - mac.count)
            bytes[0] = UInt8(bytes.count)
            return bytes
        }
        let table = message(ip: [192, 168, 1, 1], mac: [0, 0x11, 0x22, 0x33, 0x44, 0x55])
            + message(ip: [192, 168, 1, 7], mac: []) // no answer
            + message(ip: [192, 168, 1, 255], mac: [255, 255, 255, 255, 255, 255])
            + message(ip: [192, 168, 1, 9], mac: [0xa6, 1, 2, 3, 4, 5])
        let found = parseTable(table, interface: 7)
        assert(found.map(\.ip) == ["192.168.1.1", "192.168.1.9"])
        assert(found[0].mac == "00:11:22:33:44:55" && prefix(found[0].mac) == "001122")
        assert(isPrivate(mac: found[1].mac) && !isPrivate(mac: found[0].mac))
        assert(parseTable(table, interface: 8).isEmpty)
    }
    #endif
}

/// Collapsed by default: a count, then per device name and IP, with brand and MAC below. Click copies.
struct RadarView: View {
    let radar: NetworkRadar
    @Binding var expanded: Bool

    private static let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 6) {
                if radar.blocked {
                    Text("macOS nasconde gli altri dispositivi: attiva TakeItEasy in Rete locale, poi cerca di nuovo.")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    Button("Apri Impostazioni") { NSWorkspace.shared.open(Self.settings) }.controlSize(.small)
                }
                if radar.devices.isEmpty {
                    Text(radar.scanning ? String(localized: "Cerco…") : String(localized: "Nessun dispositivo: controlla il Wi-Fi e il permesso Rete locale."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    // Scrolls on its own: a busy network must not push the panel off screen.
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(radar.devices) { row($0) }
                        }
                    }
                    .frame(height: min(CGFloat(radar.devices.count) * 36, 260))
                }
            }
            .padding(.top, 4)
        } label: {
            HStack {
                Text("Dispositivi").font(.callout)
                if !radar.devices.isEmpty { Text(verbatim: "\(radar.devices.count)").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if expanded {
                    Button { radar.scan() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless).disabled(radar.scanning)
                        .help(String(localized: "Cerca di nuovo"))
                }
            }
        }
        .padding(.leading, 26)
    }

    private func row(_ device: LANDevice) -> some View {
        let title = device.name ?? device.brand ?? label(device.kind)
        let maker = device.brand ?? (device.kind == .privateAddress ? String(localized: "MAC privato") : "—")
        return HStack(spacing: 6) {
            Image(systemName: symbol(device.kind)).frame(width: 16).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(verbatim: title).font(.callout).lineLimit(1)
                    Spacer()
                    Text(verbatim: device.ip).font(.caption).monospacedDigit()
                }
                HStack {
                    Text(verbatim: maker).lineLimit(1)
                    Spacer()
                    Text(verbatim: device.mac ?? "").monospaced().fixedSize()
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString([title, device.ip, device.mac, device.brand].compactMap { $0 }.joined(separator: "\t"),
                                           forType: .string)
            Toast.show(String(localized: "Copiato"))
        }
        .help(String(localized: "Clic per copiare"))
    }

    private func symbol(_ kind: LANDevice.Kind) -> String {
        switch kind {
        case .router: "wifi.router"
        case .thisMac: "laptopcomputer"
        case .privateAddress: "iphone"
        case .other: "desktopcomputer"
        }
    }

    private func label(_ kind: LANDevice.Kind) -> String {
        switch kind {
        case .router: String(localized: "Router")
        case .thisMac: String(localized: "Questo Mac")
        case .privateAddress: String(localized: "Telefono o computer")
        case .other: String(localized: "Dispositivo")
        }
    }
}
