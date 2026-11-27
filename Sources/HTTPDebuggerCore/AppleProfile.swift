import Crypto
import Foundation

/// Things iPhones and iPads need from the proxy.
public enum AppleProfile {
    /// A configuration profile (.mobileconfig) that installs the root certificate. Safari on
    /// iPhone and iPad offers to install it, and Settings then shows it as "HTTP Debugger".
    public static func rootCertificate(der: [UInt8], certificateName: String) -> Data {
        let digest = Array(SHA256.hash(data: der))
        let profile: [String: Any] = [
            "PayloadContent": [[
                "PayloadCertificateFileName": "HTTPDebugger-CA.cer",
                "PayloadContent": Data(der),
                "PayloadDescription": "Adds the HTTP Debugger root certificate.",
                "PayloadDisplayName": certificateName,
                "PayloadIdentifier": "com.nikmark.httpdebugger.certificate.\(uuid(digest, salt: 1))",
                "PayloadType": "com.apple.security.root",
                "PayloadUUID": uuid(digest, salt: 1),
                "PayloadVersion": 1,
            ]],
            "PayloadDescription": "Lets HTTP Debugger on your Mac show and change this device's HTTPS traffic. Remove it in Settings when you're done.",
            "PayloadDisplayName": "HTTP Debugger",
            "PayloadIdentifier": "com.nikmark.httpdebugger.profile.\(uuid(digest, salt: 2))",
            "PayloadOrganization": "HTTP Debugger",
            "PayloadRemovalDisallowed": false,
            "PayloadType": "Configuration",
            "PayloadUUID": uuid(digest, salt: 2),
            "PayloadVersion": 1,
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: profile, format: .xml, options: 0)) ?? Data()
    }

    /// iPhone, iPad and iPod touch browsers. iPads asking for desktop sites look like a Mac, so the
    /// setup page also has links to switch.
    public static func isAppleMobile(userAgent: String) -> Bool {
        let agent = userAgent.lowercased()
        return agent.contains("iphone") || agent.contains("ipad") || agent.contains("ipod")
    }

    /// The same certificate always gets the same IDs, so installing it again replaces the old profile.
    private static func uuid(_ digest: [UInt8], salt: UInt8) -> String {
        var bytes = Array(digest.prefix(16))
        bytes[0] ^= salt
        bytes[6] = (bytes[6] & 0x0F) | 0x40 // version 4
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // variant
        let hex = bytes.map { String(format: "%02X", $0) }.joined()
        let parts = [hex.prefix(8), hex.dropFirst(8).prefix(4), hex.dropFirst(12).prefix(4), hex.dropFirst(16).prefix(4), hex.dropFirst(20)]
        return parts.map(String.init).joined(separator: "-")
    }
}
