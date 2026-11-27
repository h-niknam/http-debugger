import Compression
import Foundation
import NIOHTTP1

enum HTTPUtilities {
    /// Headers that describe one connection and must not be copied to the next hop.
    static let hopByHop: Set<String> = [
        "connection", "proxy-connection", "keep-alive", "transfer-encoding", "te",
        "trailer", "upgrade", "proxy-authorization", "proxy-authenticate",
    ]

    static func fields(_ headers: HTTPHeaders) -> [HeaderField] {
        headers.map { HeaderField(name: $0.name, value: $0.value) }
    }

    /// Request headers to send upstream.
    static func upstreamRequestHeaders(from headers: HTTPHeaders) -> HTTPHeaders {
        var out = HTTPHeaders()
        let connectionTokens = Set(headers["connection"].flatMap { $0.split(separator: ",") }.map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        })
        for (name, value) in headers {
            let lower = name.lowercased()
            if hopByHop.contains(lower) || connectionTokens.contains(lower) || lower == "host" || lower == "content-length" {
                continue
            }
            if lower == "accept-encoding" {
                // Ask for plain bodies so they can be shown and edited.
                continue
            }
            out.add(name: name, value: value)
        }
        out.add(name: "Accept-Encoding", value: "identity")
        return out
    }

    /// Headers for a request we send ourselves (after rules or a breakpoint changed them).
    static func headersToSend(_ fields: [HeaderField]) -> HTTPHeaders {
        var out = HTTPHeaders()
        for field in fields {
            let lower = field.name.lowercased()
            if hopByHop.contains(lower) || lower == "host" || lower == "content-length" || field.name.isEmpty { continue }
            out.add(name: field.name, value: field.value)
        }
        return out
    }

    /// Response headers to send back to the device.
    static func downstreamResponseHeaders(from headers: HTTPHeaders) -> HTTPHeaders {
        var out = HTTPHeaders()
        for (name, value) in headers where !hopByHop.contains(name.lowercased()) {
            out.add(name: name, value: value)
        }
        return out
    }

    /// Body suitable for display: decompresses gzip/deflate when needed.
    static func displayBody(_ data: Data, contentEncoding: String?) -> Data {
        guard let encoding = contentEncoding?.lowercased(), !data.isEmpty else { return data }
        if encoding.contains("gzip") {
            return Inflate.gunzip(data) ?? data
        }
        if encoding.contains("deflate") {
            return Inflate.zlib(data) ?? Inflate.raw(data) ?? data
        }
        return data
    }
}

/// Small wrapper around Apple's Compression framework (raw DEFLATE).
enum Inflate {
    static func gunzip(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else { return nil }
        let flags = bytes[3]
        var index = 10
        if flags & 0x04 != 0 { // FEXTRA
            guard index + 2 <= bytes.count else { return nil }
            let length = Int(bytes[index]) | (Int(bytes[index + 1]) << 8)
            index += 2 + length
        }
        if flags & 0x08 != 0 { // FNAME
            while index < bytes.count, bytes[index] != 0 { index += 1 }
            index += 1
        }
        if flags & 0x10 != 0 { // FCOMMENT
            while index < bytes.count, bytes[index] != 0 { index += 1 }
            index += 1
        }
        if flags & 0x02 != 0 { index += 2 } // FHCRC
        guard index < bytes.count - 8 else { return nil }
        return raw(Data(bytes[index..<(bytes.count - 8)]))
    }

    static func zlib(_ data: Data) -> Data? {
        guard data.count > 6 else { return nil }
        return raw(data.subdata(in: 2..<(data.count - 4)))
    }

    static func raw(_ data: Data) -> Data? {
        guard !data.isEmpty else { return Data() }
        let bufferSize = 64 * 1024
        let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { destination.deallocate() }
        let streamPointer = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPointer.deallocate() }
        guard compression_stream_init(streamPointer, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(streamPointer) }
        var output = Data()
        let ok: Bool = data.withUnsafeBytes { (source: UnsafeRawBufferPointer) -> Bool in
            guard let base = source.bindMemory(to: UInt8.self).baseAddress else { return false }
            streamPointer.pointee.src_ptr = base
            streamPointer.pointee.src_size = source.count
            while true {
                streamPointer.pointee.dst_ptr = destination
                streamPointer.pointee.dst_size = bufferSize
                let status = compression_stream_process(streamPointer, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = bufferSize - streamPointer.pointee.dst_size
                output.append(destination, count: produced)
                switch status {
                case COMPRESSION_STATUS_OK:
                    if output.count > 50 * 1024 * 1024 { return false }
                    continue
                case COMPRESSION_STATUS_END:
                    return true
                default:
                    return false
                }
            }
        }
        return ok ? output : nil
    }
}
