import Foundation

extension HostOS {
    /// Comando remoto de detección: `/etc/os-release` en Linux, `uname` como respaldo.
    public static let probeCommand = "cat /etc/os-release 2>/dev/null; uname -s 2>/dev/null"

    /// Interpreta la salida de `probeCommand`. `nil` si no se reconoce.
    public static func detect(fromProbeOutput output: String) -> HostOS? {
        var fields: [String: String] = [:]
        var kernel: String?
        for line in output.split(whereSeparator: \.isNewline) {
            if let eq = line.firstIndex(of: "=") {
                let value = line[line.index(after: eq)...].trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                fields[String(line[..<eq])] = value.lowercased()
            } else {
                kernel = line.trimmingCharacters(in: .whitespaces).lowercased()
            }
        }

        let ids = [fields["ID"]] + (fields["ID_LIKE"]?.split(separator: " ").map { String($0) } ?? [])
        for id in ids.compactMap({ $0 }) {
            switch id {
            case "ubuntu": return .ubuntu
            case "debian": return .debian
            case "centos": return .centos
            case "rhel", "fedora", "rocky", "almalinux": return .redhat
            case "alpine": return .alpine
            default: continue
            }
        }
        if !fields.isEmpty || kernel == "linux" { return .linux }
        if kernel == "darwin" { return .macos }
        return nil
    }
}
