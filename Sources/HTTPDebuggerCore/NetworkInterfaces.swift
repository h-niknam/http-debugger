import Foundation

/// Finds this Mac's addresses on the local network (for the QR code and Wi-Fi setup).
public enum NetworkInterfaces {
    public struct Address: Hashable, Sendable {
        public let interface: String
        public let ip: String
    }

    /// IPv4 addresses of active, non-loopback interfaces. `en0` (usually Wi-Fi) comes first.
    public static func localIPv4Addresses() -> [Address] {
        var result: [Address] = []
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
        defer { freeifaddrs(pointer) }
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = current {
            defer { current = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET)
            else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            // Skip VPN tunnels, bridges and virtual interfaces where possible.
            let skippedPrefixes = ["utun", "awdl", "llw", "bridge", "anpi", "gif", "stf", "ipsec", "vmenet"]
            guard !skippedPrefixes.contains(where: { name.hasPrefix($0) }) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                if !ip.hasPrefix("169.254.") {
                    result.append(Address(interface: name, ip: ip))
                }
            }
        }
        return result.sorted { lhs, rhs in
            if lhs.interface == "en0" { return true }
            if rhs.interface == "en0" { return false }
            return lhs.interface < rhs.interface
        }
    }

    public static var preferredIPv4: String? {
        localIPv4Addresses().first?.ip
    }

    public static func isLoopback(_ ip: String) -> Bool {
        ip == "127.0.0.1" || ip == "::1" || ip == "::ffff:127.0.0.1" || ip.hasPrefix("127.")
    }
}
