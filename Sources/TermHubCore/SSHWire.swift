import Foundation

/// Codificación binaria de SSH (RFC 4251 §5): `uint32` big-endian, `string` con
/// prefijo de largo y `mpint` en complemento a dos. La usan las llaves, el formato
/// `openssh-key-v1` y el protocolo del agente.
public enum SSHWireError: Error, Equatable {
    case truncated
    case invalid
}

public struct SSHWireReader {
    private let data: Data
    public private(set) var offset: Int

    public init(_ data: Data) {
        self.data = Data(data)
        offset = 0
    }

    public var isAtEnd: Bool { offset == data.count }
    public var remaining: Data { data.subdata(in: offset..<data.count) }

    public mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, count <= data.count - offset else { throw SSHWireError.truncated }
        defer { offset += count }
        return data.subdata(in: offset..<offset + count)
    }

    public mutating func uint8() throws -> UInt8 {
        try bytes(1)[0]
    }

    public mutating func uint32() throws -> UInt32 {
        try bytes(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// El largo se valida contra lo que queda antes de reservar memoria.
    public mutating func string() throws -> Data {
        try bytes(Int(uint32()))
    }

    public mutating func text() throws -> String {
        guard let text = String(data: try string(), encoding: .utf8) else { throw SSHWireError.invalid }
        return text
    }

    /// Magnitud sin signo y sin ceros a la izquierda (cero = vacío). Rechaza negativos.
    public mutating func mpint() throws -> Data {
        let raw = try string()
        if let first = raw.first, first & 0x80 != 0 { throw SSHWireError.invalid }
        return Data(raw.drop { $0 == 0 })
    }
}

public struct SSHWireWriter {
    public private(set) var data = Data()

    public init() {}

    public mutating func uint8(_ value: UInt8) {
        data.append(value)
    }

    public mutating func uint32(_ value: UInt32) {
        data.append(contentsOf: [UInt8(value >> 24), UInt8(value >> 16 & 0xff), UInt8(value >> 8 & 0xff), UInt8(value & 0xff)])
    }

    public mutating func bytes(_ value: Data) {
        data.append(value)
    }

    public mutating func string(_ value: Data) {
        uint32(UInt32(value.count))
        data.append(value)
    }

    public mutating func string(_ value: String) {
        string(Data(value.utf8))
    }

    /// `magnitude` es big-endian sin signo; se le agrega un 0 si el bit alto queda encendido.
    public mutating func mpint(_ magnitude: Data) {
        var value = Data(magnitude.drop { $0 == 0 })
        if let first = value.first, first & 0x80 != 0 { value.insert(0, at: 0) }
        string(value)
    }
}
