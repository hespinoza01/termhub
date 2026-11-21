import Darwin
import Foundation

/// Pruebas de puertos TCP de este Mac, para los túneles `-L`/`-D`.
public enum PortProbe {
    /// `true` si se podría escuchar en `bind:port` ahora mismo. Usa `SO_REUSEADDR`, como
    /// ssh: un puerto en `TIME_WAIT` cuenta como libre. Un nombre que no es IP literal
    /// (salvo `localhost` y `*`) no se puede probar sin resolverlo: se toma como libre y
    /// decide ssh.
    public static func isFree(bind: String, port: Int) -> Bool {
        guard let address = SocketAddress(bind: bind, port: port) else { return true }
        let fd = socket(address.family, SOCK_STREAM, 0)
        guard fd >= 0 else { return true }
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        // Solo "en uso" cuenta como ocupado; otro error (p. ej. puerto <1024 sin permiso) lo informa ssh.
        return address.withSockaddr { Darwin.bind(fd, $0, $1) } == 0 || errno != EADDRINUSE
    }

    /// `true` si algo acepta conexiones en `host:port` (IP literal o `localhost`).
    public static func accepts(host: String, port: Int) -> Bool {
        guard let address = SocketAddress(bind: host, port: port, connecting: true) else { return false }
        let fd = socket(address.family, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var no: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &no, socklen_t(MemoryLayout<Int32>.size))
        // Un bind a una IP filtrada no cuelga el sondeo.
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return address.withSockaddr { connect(fd, $0, $1) } == 0
    }

    /// Quién escucha en el puerto, p. ej. `nc (pid 4321)`, según `lsof`. `nil` si no se
    /// sabe (lsof no está, tardó más de 3 s o no ve el proceso).
    public static func listener(port: Int) -> String? {
        guard (1...65535).contains(port) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fpc"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if process.isRunning { process.terminate() } }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        var pid: String?, command: String?
        for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
            if line.hasPrefix("p"), pid == nil { pid = String(line.dropFirst()) }
            if line.hasPrefix("c"), command == nil { command = String(line.dropFirst()) }
        }
        guard let pid else { return nil }
        return "\(command ?? "proceso") (pid \(pid))"
    }

    /// Dirección para conectarse a un túnel que escucha en `bind`: las comodines se
    /// prueban por loopback.
    public static func connectHost(forBind bind: String) -> String {
        switch bind.lowercased() {
        case "*", "0.0.0.0", "localhost": "127.0.0.1"
        case "::": "::1"
        default: bind
        }
    }

    struct SocketAddress {
        var family: Int32
        var storage = sockaddr_storage()

        init?(bind: String, port: Int, connecting: Bool = false) {
            guard (1...65535).contains(port) else { return nil }
            let host = bind.lowercased()
            if host.contains(":") {
                var address = sockaddr_in6()
                address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                address.sin6_family = sa_family_t(AF_INET6)
                address.sin6_port = in_port_t(UInt16(port).bigEndian)
                guard inet_pton(AF_INET6, host, &address.sin6_addr) == 1 else { return nil }
                family = AF_INET6
                withUnsafeMutableBytes(of: &storage) { $0.copyBytes(from: withUnsafeBytes(of: address) { Array($0) }) }
            } else {
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = in_port_t(UInt16(port).bigEndian)
                switch host {
                case "*", "0.0.0.0": address.sin_addr.s_addr = connecting ? inet_addr("127.0.0.1") : INADDR_ANY
                case "localhost": address.sin_addr.s_addr = inet_addr("127.0.0.1")
                default: guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { return nil }
                }
                family = AF_INET
                withUnsafeMutableBytes(of: &storage) { $0.copyBytes(from: withUnsafeBytes(of: address) { Array($0) }) }
            }
        }

        func withSockaddr<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
            var copy = storage
            let length = socklen_t(family == AF_INET6 ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
            return withUnsafePointer(to: &copy) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, length) } }
        }
    }
}
