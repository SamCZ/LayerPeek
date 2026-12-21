import Foundation

/// Asks one printer who it is: "M99999" as a UDP datagram to port 3000, answered with a JSON description.
/// (Only ever sent to the one address the user set up; no broadcast, so no multicast entitlement is needed.)
public enum SDCPDiscovery {
    public static let port = 3000

    public static func identify(host: String, port: Int = SDCPDiscovery.port, attempts: Int = 3, waitMs: Int32 = 1200) async throws -> SDCPDevice {
        guard !host.isEmpty else { throw PrinterError("No printer address is set") }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    continuation.resume(returning: try identifyBlocking(host: host, port: port, attempts: attempts, waitMs: waitMs))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func identifyBlocking(host: String, port: Int, attempts: Int, waitMs: Int32) throws -> SDCPDevice {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &info) == 0, let target = info else {
            throw PrinterError("the address \"\(host)\" cannot be resolved")
        }
        defer { freeaddrinfo(info) }

        let descriptor = socket(target.pointee.ai_family, target.pointee.ai_socktype, target.pointee.ai_protocol)
        guard descriptor >= 0 else { throw PrinterError("no network socket") }
        defer { close(descriptor) }

        let question = Array(SDCPMessages.discoveryRequest.utf8)
        var buffer = [UInt8](repeating: 0, count: 8192)
        var sent = false
        for _ in 0..<max(attempts, 1) {
            let count = sendto(descriptor, question, question.count, 0, target.pointee.ai_addr, target.pointee.ai_addrlen)
            if count == question.count {
                sent = true
            }
            var deadline = Int32(waitMs)
            let started = DispatchTime.now()
            while deadline > 0 {
                var descriptorSet = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                let ready = poll(&descriptorSet, 1, deadline)
                if ready > 0 {
                    let length = recv(descriptor, &buffer, buffer.count, 0)
                    if length > 0, var device = SDCPMessages.parseDiscovery(Data(buffer[0..<length])) {
                        device.address = host // the way it was reached
                        return device
                    }
                }
                let elapsedMs = Int32((DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000)
                deadline = waitMs - elapsedMs
            }
        }
        if !sent {
            throw PrinterError("the address \(host) cannot be reached (is Local Network access allowed for this app?)")
        }
        throw PrinterError("nothing at \(host) answered like a printer (is it switched on and on this network?)")
    }
}
