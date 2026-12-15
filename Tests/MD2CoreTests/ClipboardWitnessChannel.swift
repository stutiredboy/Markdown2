import Darwin
import Foundation

/// Optional bridge to the desktop supervisor. Each scope owns one connection;
/// the supervisor authenticates its kernel peer and controls all transitions.
enum ClipboardWitnessPhase: UInt8 {
    case acquire = 1
    case restored
    case untouched
    case verified
}

struct ClipboardWitnessFailure: Error {}

final class ClipboardWitnessChannel {
    static let environmentKey = "MD2_TEST_CLIPBOARD_WITNESS"
    let descriptor: Int32

    static func openIfRequested() throws -> ClipboardWitnessChannel? {
        guard let path = ProcessInfo.processInfo.environment[environmentKey] else { return nil }
        return try ClipboardWitnessChannel(path: path)
    }

    init(path: String) throws {
        guard path.hasPrefix("/") else { throw ClipboardWitnessFailure() }
        var address = sockaddr_un()
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw ClipboardWitnessFailure()
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map(UInt8.init(bitPattern:))) }
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { throw ClipboardWitnessFailure() }
        do {
            try Self.configure(socket)
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(socket, $0, socklen_t(addressLength))
                }
            }
            guard connected == 0 else { throw ClipboardWitnessFailure() }
        } catch {
            Darwin.close(socket)
            throw error
        }
        descriptor = socket
    }

    deinit { Darwin.close(descriptor) }

    func request(_ phase: ClipboardWitnessPhase) throws {
        try ensureLive()
        try Self.send(phase.rawValue, to: descriptor)
        guard try Self.receive(from: descriptor) == 1 else { throw ClipboardWitnessFailure() }
    }

    func ensureLive() throws {
        var state = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&state, 1, 0) == 0 else { throw ClipboardWitnessFailure() }
    }

    static func send(_ value: UInt8, to socket: Int32) throws {
        var byte = value
        guard Darwin.send(socket, &byte, 1, 0) == 1 else { throw ClipboardWitnessFailure() }
    }

    static func receive(from socket: Int32) throws -> UInt8 {
        var byte: UInt8 = 0
        guard recv(socket, &byte, 1, 0) == 1 else { throw ClipboardWitnessFailure() }
        return byte
    }

    static func configure(_ socket: Int32) throws {
        var noSignal: Int32 = 1
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        guard setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw ClipboardWitnessFailure()
        }
    }
}

private let addressLength = MemoryLayout<sockaddr_un>.size
