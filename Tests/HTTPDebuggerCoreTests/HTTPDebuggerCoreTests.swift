import Foundation
import X509
import XCTest
@testable import HTTPDebuggerCore

final class GlobTests: XCTestCase {
    func testWildcards() {
        XCTAssertTrue(Glob.matches(pattern: "https://api.example.com/*", text: "https://api.example.com/v1/users"))
        XCTAssertTrue(Glob.matches(pattern: "*://*.example.com/users/*/posts", text: "https://api.example.com/users/42/posts"))
        XCTAssertFalse(Glob.matches(pattern: "https://api.example.com/users", text: "https://api.example.com/users/42"))
        XCTAssertTrue(Glob.matches(pattern: "HTTPS://API.example.com/*", text: "https://api.example.com/a"))
        XCTAssertTrue(Glob.matches(pattern: "*", text: ""))
    }
}

final class RuleTests: XCTestCase {
    private func url(_ string: String) -> URL { URL(string: string)! }

    func testQueryIgnoredByDefault() {
        let rule = ProxyRule(name: "user", method: "GET", urlPattern: "https://api.example.com/user")
        XCTAssertTrue(rule.matches(method: "GET", url: url("https://api.example.com/user?id=1&debug=true")))
        XCTAssertFalse(rule.matches(method: "POST", url: url("https://api.example.com/user")))
    }

    func testQueryMatchingWhenEnabled() {
        let rule = ProxyRule(name: "user", urlPattern: "https://api.example.com/user?id=1", matchQuery: true)
        XCTAssertTrue(rule.matches(method: "GET", url: url("https://api.example.com/user?id=1")))
        XCTAssertFalse(rule.matches(method: "GET", url: url("https://api.example.com/user?id=2")))
    }

    func testPatternWithoutSchemeMatchesBoth() {
        let rule = ProxyRule(name: "any", urlPattern: "api.example.com/v1/*")
        XCTAssertTrue(rule.matches(method: "GET", url: url("http://api.example.com/v1/a")))
        XCTAssertTrue(rule.matches(method: "PUT", url: url("https://api.example.com/v1/b")))
    }

    func testDisabledRuleNeverMatches() {
        let rule = ProxyRule(name: "off", isEnabled: false, urlPattern: "*")
        XCTAssertFalse(rule.matches(method: "GET", url: url("https://example.com/")))
    }

    func testNonDefaultPortIsPartOfURL() {
        XCTAssertEqual(ProxyRule.defaultPattern(for: url("https://example.com:8443/a?b=c")), "https://example.com:8443/a")
        XCTAssertEqual(ProxyRule.defaultPattern(for: url("https://example.com:443/a")), "https://example.com/a")
    }

    func testRuleBookReturnsFirstMatch() {
        let first = ProxyRule(name: "first", urlPattern: "https://example.com/*")
        let second = ProxyRule(name: "second", urlPattern: "https://example.com/a")
        let book = RuleBook(rules: [first, second])
        XCTAssertEqual(book.firstMatch(method: "GET", url: url("https://example.com/a"))?.name, "first")
    }

    func testRuleFileRoundTrip() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        // ISO 8601 dates are stored to the second, so use a whole-second date.
        let rule = ProxyRule(name: "round trip", urlPattern: "https://example.com/*", statusCode: 503, body: "{\"down\":true}",
                                createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        try RuleFile.save([rule], to: file)
        XCTAssertEqual(RuleFile.load(from: file), [rule])
    }
}

final class CertificateTests: XCTestCase {
    func testCreatesStoresAndReloadsAuthority() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileCertificateStore(directory: directory)
        let first = try CertificateAuthority.loadOrCreate(store: store, deviceName: "Test")
        let second = try CertificateAuthority.loadOrCreate(store: store, deviceName: "Test")
        XCTAssertEqual(first.certificatePEM, second.certificatePEM, "the saved certificate should be reused")
        XCTAssertTrue(first.commonName.hasPrefix("HTTP Debugger CA (Test"))

        let attributes = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("HTTPDebugger-CA.key").path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600, "the private key must be private")
    }

    func testIssuedCertificateIsSignedByRoot() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let authority = try CertificateAuthority.loadOrCreate(store: FileCertificateStore(directory: directory), deviceName: "Test")
        let leaf = try authority.issueCertificate(for: "api.example.com")
        XCTAssertEqual(leaf.issuer, authority.certificate.subject)
        XCTAssertTrue(authority.certificate.publicKey.isValidSignature(leaf.signature, for: leaf))
        let san = try leaf.extensions.subjectAlternativeNames
        XCTAssertEqual(san?.first, .dnsName("api.example.com"))
        XCTAssertLessThanOrEqual(leaf.notValidAfter.timeIntervalSince(leaf.notValidBefore), 398 * 86400)

        let ipLeaf = try authority.issueCertificate(for: "192.168.1.10")
        if case .ipAddress = try ipLeaf.extensions.subjectAlternativeNames?.first {} else {
            XCTFail("IP hosts need an IP address SAN")
        }
        XCTAssertNoThrow(try authority.serverContext(for: "api.example.com"))
    }
}

final class HTTPUtilitiesTests: XCTestCase {
    func testGunzip() throws {
        // "hello map local" gzipped with `printf 'hello map local' | gzip | xxd -i`
        let gz: [UInt8] = [0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x57,
                           0xc8, 0x4d, 0x2c, 0x50, 0xc8, 0xc9, 0x4f, 0x4e, 0xcc, 0x01, 0x00, 0xfb, 0x24, 0x27, 0x70, 0x0f,
                           0x00, 0x00, 0x00]
        let decoded = HTTPUtilities.displayBody(Data(gz), contentEncoding: "gzip")
        XCTAssertEqual(String(data: decoded, encoding: .utf8), "hello map local")
    }

    func testAuthorityParsing() {
        XCTAssertEqual(ProxyHandler.parseAuthority("example.com:8443")?.0, "example.com")
        XCTAssertEqual(ProxyHandler.parseAuthority("example.com:8443")?.1, 8443)
        XCTAssertEqual(ProxyHandler.parseAuthority("[::1]:443")?.0, "::1")
        XCTAssertEqual(ProxyHandler.parseAuthority("example.com")?.1, 443)
    }

    func testBypassMatching() {
        XCTAssertTrue(ProxyServer.hostMatches(pattern: "*.apple.com", host: "gateway.icloud.apple.com"))
        XCTAssertTrue(ProxyServer.hostMatches(pattern: "*.apple.com", host: "apple.com"))
        XCTAssertFalse(ProxyServer.hostMatches(pattern: "*.apple.com", host: "notapple.com"))
    }
}
