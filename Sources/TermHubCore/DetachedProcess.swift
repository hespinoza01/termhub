import Darwin
import Foundation

/// Lanza un programa en una sesión nueva (`setsid`), sin terminal de control. Así nada de
/// lo que lance (git → ssh) puede abrir `/dev/tty` para pedir una contraseña y quedarse
/// esperando, aunque TermHub se haya abierto desde una terminal. `Process` no lo permite.
enum DetachedProcess {
    struct Result: Sendable {
        /// Código de salida, o 128 + señal si terminó por una señal (como en la shell).
        let status: Int32
        let stdout: Data
        let stderr: Data
    }

    /// Tras SIGTERM, cuánto se espera antes de SIGKILL (un hook o helper puede ignorarlo).
    static let killGrace: TimeInterval = 2

    /// Lanza `CancellationError` si se cancela la tarea y `FileSystemError` si vence `timeout`.
    static func run(_ executable: String, arguments: [String], input: Data,
                    timeout: TimeInterval) async throws -> Result {
        let state = State()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Hilos propios y no el pool de GCD: cada ejecución bloquea hasta tres hilos
                // (espera, escritura y stderr) y varias consultas a la vez lo agotarían.
                Thread.detachNewThread {
                    continuation.resume(with: Swift.Result(catching: {
                        try execute(executable, arguments: arguments, input: input, timeout: timeout, state: state)
                    }))
                }
            }
        } onCancel: {
            state.stop(cancelled: true)
        }
    }

    /// pid del proceso mientras se le pueden mandar señales, y por qué se detuvo.
    final class State: @unchecked Sendable {
        private let lock = NSLock()
        /// 0 cuando aún no arranca o ya terminó: nunca se manda una señal a un pid reutilizado.
        private var pid: pid_t = 0
        private var stopping = false
        private var cancelledFlag = false
        private var timedOutFlag = false

        var cancelled: Bool { lock.withLock { cancelledFlag } }
        var timedOut: Bool { lock.withLock { timedOutFlag } }

        func started(_ pid: pid_t) {
            let stopNow = lock.withLock {
                self.pid = pid
                return cancelledFlag
            }
            if stopNow { stop(cancelled: true) }
        }

        /// SIGTERM al grupo y, si sigue vivo tras `killGrace`, SIGKILL.
        func stop(cancelled: Bool) {
            let target: pid_t = lock.withLock {
                if cancelled { cancelledFlag = true } else if pid > 0 { timedOutFlag = true }
                guard pid > 0, !stopping else { return 0 }
                stopping = true
                // Con `setsid` el pid es también el del grupo: así cae el ssh hijo de git.
                _ = kill(-pid, SIGTERM)
                return pid
            }
            guard target > 0 else { return }
            DispatchQueue.global().asyncAfter(deadline: .now() + DetachedProcess.killGrace) { [self] in
                lock.withLock {
                    if pid == target { _ = kill(-pid, SIGKILL) }
                }
            }
        }

        /// El proceso terminó pero aún no se recoge (sigue zombi): su pid no se puede reutilizar
        /// hasta después de esto, así que ninguna señal posterior llega a otro proceso.
        func finished() { lock.withLock { pid = 0 } }
    }

    private static func execute(_ executable: String, arguments: [String], input: Data, timeout: TimeInterval,
                                state: State) throws -> Result {
        var stdinPipe: [Int32] = [0, 0], stdoutPipe: [Int32] = [0, 0], stderrPipe: [Int32] = [0, 0]
        guard pipe(&stdinPipe) == 0 else { throw failure(errno) }
        guard pipe(&stdoutPipe) == 0 else {
            close(stdinPipe[0]); close(stdinPipe[1])
            throw failure(errno)
        }
        guard pipe(&stderrPipe) == 0 else {
            for fd in stdinPipe + stdoutPipe { close(fd) }
            throw failure(errno)
        }
        // Escribir cuando el hijo ya cerró su entrada no debe matar la app con SIGPIPE.
        _ = fcntl(stdinPipe[1], F_SETNOSIGPIPE, 1)
        // Los extremos del padre quedan a cargo de FileHandle (se cierran al liberarse, también
        // si algo falla abajo).
        let writer = FileHandle(fileDescriptor: stdinPipe[1], closeOnDealloc: true)
        let reader = FileHandle(fileDescriptor: stdoutPipe[0], closeOnDealloc: true)
        let errorReader = FileHandle(fileDescriptor: stderrPipe[0], closeOnDealloc: true)
        let pid: pid_t
        do {
            defer { close(stdinPipe[0]); close(stdoutPipe[1]); close(stderrPipe[1]) }
            pid = try spawn(executable, arguments: arguments,
                            stdin: stdinPipe[0], stdout: stdoutPipe[1], stderr: stderrPipe[1])
        }
        // Los extremos del hijo ya se cerraron aquí (si no, nunca llegaría el fin de archivo).
        state.started(pid)
        let limit = timeout.isFinite ? max(0, min(timeout, 86_400)) : 86_400
        DispatchQueue.global().asyncAfter(deadline: .now() + limit) { state.stop(cancelled: false) }

        // Entrada y stderr en paralelo con stdout: si un pipe se llena, el hijo se bloquea.
        let errorOutput = DataBox()
        let group = DispatchGroup()
        group.enter()
        Thread.detachNewThread {
            // Si el hijo ya terminó, escribir da EPIPE: se ignora y se reporta su salida.
            try? writer.write(contentsOf: input)
            try? writer.close()
            group.leave()
        }
        group.enter()
        Thread.detachNewThread {
            errorOutput.data = (try? errorReader.readToEnd()) ?? Data()
            group.leave()
        }
        let stdout = (try? reader.readToEnd()) ?? Data()
        group.wait()

        // Esperar sin recoger (WNOWAIT), marcar terminado y recién entonces recoger.
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1, errno == EINTR {}
        state.finished()
        var raw: Int32 = 0
        while waitpid(pid, &raw, 0) == -1, errno == EINTR {}

        if state.cancelled { throw CancellationError() }
        if state.timedOut { throw FileSystemError.failed("El comando no respondió a tiempo.") }
        // WIFEXITED / WEXITSTATUS / WTERMSIG son macros de C: no llegan a Swift.
        let signal = raw & 0x7f
        let status = signal == 0 ? (raw >> 8) & 0xff : 128 + signal
        return Result(status: status, stdout: stdout, stderr: errorOutput.data)
    }

    private static func spawn(_ executable: String, arguments: [String],
                              stdin: Int32, stdout: Int32, stderr: Int32) throws -> pid_t {
        var actions = posix_spawn_file_actions_t(nil as OpaquePointer?)
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw failure(errno) }
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes = posix_spawnattr_t(nil as OpaquePointer?)
        guard posix_spawnattr_init(&attributes) == 0 else { throw failure(errno) }
        defer { posix_spawnattr_destroy(&attributes) }

        var all = sigset_t(), none = sigset_t()
        sigfillset(&all)
        sigemptyset(&none)
        // Sesión nueva; el hijo hereda solo 0, 1 y 2, con señales por defecto y sin máscara.
        let flags = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF
                          | POSIX_SPAWN_SETSIGMASK)
        let setup = [
            posix_spawn_file_actions_adddup2(&actions, stdin, 0),
            posix_spawn_file_actions_adddup2(&actions, stdout, 1),
            posix_spawn_file_actions_adddup2(&actions, stderr, 2),
            posix_spawnattr_setflags(&attributes, flags),
            posix_spawnattr_setsigdefault(&attributes, &all),
            posix_spawnattr_setsigmask(&attributes, &none),
        ]
        if let error = setup.first(where: { $0 != 0 }) { throw failure(error) }

        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable, &actions, &attributes, argv, environ)
        guard result == 0 else { throw failure(result) }
        return pid
    }

    private static func failure(_ code: Int32) -> FileSystemError {
        .failed(String(cString: strerror(code)))
    }
}

private final class DataBox: @unchecked Sendable {
    var data = Data()
}
