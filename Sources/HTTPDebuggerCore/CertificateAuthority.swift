import Crypto
import Foundation
import NIOConcurrencyHelpers
import NIOSSL
import SwiftASN1
import X509

/// Where the root certificate and its private key are kept.
public protocol CertificateStore: Sendable {
    func load() -> (certificatePEM: String, privateKeyPEM: String)?
    func save(certificatePEM: String, privateKeyPEM: String) throws
    func delete() throws
}

/// Stores the root certificate in a folder that only the current user can read.
public struct FileCertificateStore: CertificateStore {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    var certificateURL: URL { directory.appendingPathComponent("HTTPDebugger-CA.pem") }
    var keyURL: URL { directory.appendingPathComponent("HTTPDebugger-CA.key") }

    public func load() -> (certificatePEM: String, privateKeyPEM: String)? {
        guard let cert = try? String(contentsOf: certificateURL, encoding: .utf8),
              let key = try? String(contentsOf: keyURL, encoding: .utf8)
        else { return nil }
        return (cert, key)
    }

    public func save(certificatePEM: String, privateKeyPEM: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data(certificatePEM.utf8).write(to: certificateURL, options: .atomic)
        try Data(privateKeyPEM.utf8).write(to: keyURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: certificateURL.path)
    }

    public func delete() throws {
        try? FileManager.default.removeItem(at: certificateURL)
        try? FileManager.default.removeItem(at: keyURL)
    }
}

public enum CertificateAuthorityError: Error, CustomStringConvertible {
    case invalidStoredCertificate

    public var description: String {
        switch self {
        case .invalidStoredCertificate: return "The saved certificate could not be read."
        }
    }
}

/// The per-install root certificate plus on-demand certificates for each host.
public final class CertificateAuthority: @unchecked Sendable {
    public let certificate: Certificate
    public let certificatePEM: String
    public let certificateDER: [UInt8]
    public let commonName: String
    private let privateKey: P256.Signing.PrivateKey
    /// One key pair is shared by all generated host certificates (fast and safe:
    /// the security comes from the root key, which never leaves this Mac).
    private let leafKey = P256.Signing.PrivateKey()
    private let lock = NIOLock()
    private var contexts: [String: NIOSSLContext] = [:]

    init(certificate: Certificate, privateKey: P256.Signing.PrivateKey) throws {
        self.certificate = certificate
        self.privateKey = privateKey
        self.certificatePEM = try certificate.serializeAsPEM().pemString
        var serializer = DER.Serializer()
        try serializer.serialize(certificate)
        self.certificateDER = serializer.serializedBytes
        self.commonName = Self.commonName(of: certificate) ?? "HTTP Debugger CA"
    }

    static func commonName(of certificate: Certificate) -> String? {
        for rdn in certificate.subject {
            for attribute in rdn where attribute.type == .RDNAttributeType.commonName {
                return String(describing: attribute.value)
            }
        }
        return nil
    }

    /// Loads the saved root certificate, or creates a brand-new one on first launch.
    public static func loadOrCreate(store: CertificateStore, deviceName: String) throws -> CertificateAuthority {
        if let saved = store.load() {
            do {
                let cert = try Certificate(pemEncoded: saved.certificatePEM)
                let key = try P256.Signing.PrivateKey(pemRepresentation: saved.privateKeyPEM)
                if cert.notValidAfter > Date().addingTimeInterval(30 * 86400) {
                    return try CertificateAuthority(certificate: cert, privateKey: key)
                }
            } catch {
                // Fall through and create a fresh one.
            }
        }
        let ca = try makeNew(deviceName: deviceName)
        try store.save(certificatePEM: ca.certificatePEM, privateKeyPEM: ca.privateKey.pemRepresentation)
        return ca
    }

    static func makeNew(deviceName: String) throws -> CertificateAuthority {
        let key = P256.Signing.PrivateKey()
        let suffix = String(UUID().uuidString.prefix(6))
        let name = try DistinguishedName {
            CommonName("HTTP Debugger CA (\(deviceName) \(suffix))")
            OrganizationName("HTTP Debugger")
        }
        let now = Date()
        let publicKey = Certificate.PublicKey(key.publicKey)
        let extensions = try Certificate.Extensions {
            Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
            Critical(KeyUsage(digitalSignature: true, keyCertSign: true, cRLSign: true))
            SubjectKeyIdentifier(hash: publicKey)
        }
        let certificate = try Certificate(
            version: .v3,
            serialNumber: Certificate.SerialNumber(),
            publicKey: publicKey,
            notValidBefore: now.addingTimeInterval(-86400),
            notValidAfter: now.addingTimeInterval(86400 * 365 * 5),
            issuer: name,
            subject: name,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: extensions,
            issuerPrivateKey: Certificate.PrivateKey(key)
        )
        return try CertificateAuthority(certificate: certificate, privateKey: key)
    }

    /// Issues a certificate for one host, signed by the root.
    public func issueCertificate(for host: String) throws -> Certificate {
        let now = Date()
        let subject = try DistinguishedName {
            CommonName(host)
            OrganizationName("HTTP Debugger")
        }
        let leafPublicKey = Certificate.PublicKey(leafKey.publicKey)
        let san: GeneralName
        if let ipBytes = IPAddressBytes.parse(host) {
            san = .ipAddress(ASN1OctetString(contentBytes: ArraySlice(ipBytes)))
        } else {
            san = .dnsName(host)
        }
        let extensions = try Certificate.Extensions {
            Critical(BasicConstraints.notCertificateAuthority)
            Critical(KeyUsage(digitalSignature: true))
            try ExtendedKeyUsage([.serverAuth])
            SubjectAlternativeNames([san])
            SubjectKeyIdentifier(hash: leafPublicKey)
            AuthorityKeyIdentifier(keyIdentifier: try authorityKeyIdentifier())
        }
        return try Certificate(
            version: .v3,
            serialNumber: Certificate.SerialNumber(),
            publicKey: leafPublicKey,
            notValidBefore: now.addingTimeInterval(-86400),
            // Apple platforms reject server certificates valid for more than 398 days.
            notValidAfter: now.addingTimeInterval(86400 * 397),
            issuer: certificate.subject,
            subject: subject,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: extensions,
            issuerPrivateKey: Certificate.PrivateKey(privateKey)
        )
    }

    /// A TLS server context presenting a certificate for `host`. Cached per host.
    public func serverContext(for host: String) throws -> NIOSSLContext {
        let key = host.lowercased()
        if let cached = lock.withLock({ contexts[key] }) {
            return cached
        }
        let leaf = try issueCertificate(for: key)
        var serializer = DER.Serializer()
        try serializer.serialize(leaf)
        let leafCert = try NIOSSLCertificate(bytes: serializer.serializedBytes, format: .der)
        let nioKey = try NIOSSLPrivateKey(bytes: Array(leafKey.pemRepresentation.utf8), format: .pem)
        var configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(leafCert)],
            privateKey: .privateKey(nioKey)
        )
        // Offer HTTP/1.1 only; clients fall back to it automatically.
        configuration.applicationProtocols = ["http/1.1"]
        let context = try NIOSSLContext(configuration: configuration)
        lock.withLock { contexts[key] = context }
        return context
    }

    private func authorityKeyIdentifier() throws -> ArraySlice<UInt8> {
        if let ski = try certificate.extensions.subjectKeyIdentifier {
            return ski.keyIdentifier
        }
        return SubjectKeyIdentifier(hash: certificate.publicKey).keyIdentifier
    }
}

enum IPAddressBytes {
    static func parse(_ string: String) -> [UInt8]? {
        var v4 = in_addr()
        if inet_pton(AF_INET, string, &v4) == 1 {
            return withUnsafeBytes(of: &v4) { Array($0) }
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, string, &v6) == 1 {
            return withUnsafeBytes(of: &v6) { Array($0) }
        }
        return nil
    }
}
