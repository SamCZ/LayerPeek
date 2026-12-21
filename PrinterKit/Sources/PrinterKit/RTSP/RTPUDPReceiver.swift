import Foundation

/// The pair of UDP ports a camera sends RTP (even port) and RTCP (the next one) to.
/// Packets are handed to `handler` on `queue`.
final class RTPUDPReceiver {
    let rtpPort: UInt16
    var rtcpPort: UInt16 { rtpPort + 1 }

    private var rtpSocket: Int32
    private var rtcpSocket: Int32
    private var rtpSource: DispatchSourceRead?
    private var rtcpSource: DispatchSourceRead?

    init(queue: DispatchQueue, handler: @escaping (Data) -> Void) throws {
        var bound: (rtp: Int32, rtcp: Int32, port: UInt16)?
        for _ in 0..<64 {
            let port = UInt16.random(in: 10000..<30000) * 2 // even, 20000 ... 59998
            guard let rtp = RTPUDPReceiver.bind(port: port) else { continue }
            guard let rtcp = RTPUDPReceiver.bind(port: port + 1) else {
                close(rtp)
                continue
            }
            bound = (rtp, rtcp, port)
            break
        }
        guard let bound else { throw PrinterError("no free network port for the camera stream") }
        rtpSocket = bound.rtp
        rtcpSocket = bound.rtcp
        rtpPort = bound.port

        // A key frame arrives as a burst of a hundred packets or more; leave room for a few of them.
        var size: Int32 = 4 * 1024 * 1024
        setsockopt(rtpSocket, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))

        rtpSource = RTPUDPReceiver.makeSource(descriptor: rtpSocket, queue: queue, handler: handler)
        rtcpSource = RTPUDPReceiver.makeSource(descriptor: rtcpSocket, queue: queue, handler: { _ in }) // read and dropped
        rtpSource?.resume()
        rtcpSource?.resume()
    }

    deinit {
        stop()
    }

    func stop() {
        // The sockets are closed by the sources' cancel handlers, once no read can be under way.
        rtpSource?.cancel()
        rtcpSource?.cancel()
        rtpSource = nil
        rtcpSource = nil
    }

    private static func bind(port: UInt16) -> Int32? {
        let descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { return nil }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: INADDR_ANY)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else {
            close(descriptor)
            return nil
        }
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        return descriptor
    }

    private static func makeSource(descriptor: Int32, queue: DispatchQueue, handler: @escaping (Data) -> Void) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        var buffer = [UInt8](repeating: 0, count: 65536)
        source.setEventHandler {
            // Everything that has arrived, but not for ever: other work on the queue gets its turn.
            for _ in 0..<512 {
                let length = recv(descriptor, &buffer, buffer.count, 0)
                guard length > 0 else { break }
                handler(Data(buffer[0..<length]))
            }
        }
        source.setCancelHandler {
            close(descriptor)
        }
        return source
    }
}
