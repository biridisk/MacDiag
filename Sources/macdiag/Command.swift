import Foundation

struct CommandResult {
    let status: Int32
    let stdout: Data
    let stderr: String
}

/// Los grupos de procesos de los `run` en curso, para matarlos si macdiag sale de golpe.
private let runningLock = NSLock()
private var running: Set<pid_t> = []

func killRunningCommands() {
    runningLock.withLock { running.forEach { kill(-$0, SIGKILL) } }
}

/// Lanza `argv` en un grupo de procesos propio (el Ctrl-C de la terminal no le llega), sin entrada estándar y con
/// las señales en su estado normal: macdiag ignora algunas y los hijos lo heredarían. Sin descriptores de salida,
/// va a /dev/null.
private func spawn(_ argv: [String], stdout: Int32? = nil, stderr: Int32? = nil) throws -> pid_t {
    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    defer { posix_spawnattr_destroy(&attr) }
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF))
    posix_spawnattr_setpgroup(&attr, 0)
    var signals = sigset_t()
    sigemptyset(&signals)
    for number in [SIGINT, SIGTERM, SIGHUP, SIGPIPE] { sigaddset(&signals, number) }
    posix_spawnattr_setsigdefault(&attr, &signals)

    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
    for (target, source) in [(Int32(1), stdout), (Int32(2), stderr)] {
        if let source {
            posix_spawn_file_actions_adddup2(&actions, source, target)
        } else {
            posix_spawn_file_actions_addopen(&actions, target, "/dev/null", O_WRONLY, 0)
        }
    }

    let cArgs = argv.map { strdup($0) } + [nil]
    defer { cArgs.forEach { free($0) } }
    var pid: pid_t = 0
    let rc = posix_spawn(&pid, argv[0], &actions, &attr, cArgs, environ)
    guard rc == 0 else { throw ProbeError("no se pudo lanzar \(argv[0]): \(String(cString: strerror(rc)))") }
    return pid
}

/// Lanza `argv` y espera su final. Al vencer el plazo mata el grupo entero y lanza un error; al terminar también lo
/// mata, para que no quede vivo ningún descendiente.
func run(_ argv: [String], timeout: TimeInterval) throws -> CommandResult {
    let outPipe = Pipe()
    let errPipe = Pipe()
    let pid = try spawn(argv, stdout: outPipe.fileHandleForWriting.fileDescriptor,
                        stderr: errPipe.fileHandleForWriting.fileDescriptor)
    _ = runningLock.withLock { running.insert(pid) }
    defer { _ = runningLock.withLock { running.remove(pid) } }
    try? outPipe.fileHandleForWriting.close()  // si no, la lectura nunca vería el fin de archivo
    try? errPipe.fileHandleForWriting.close()

    var stdout = Data()
    var stderr = Data()
    let reads = DispatchGroup()
    DispatchQueue.global().async(group: reads) { stdout = outPipe.fileHandleForReading.readDataToEndOfFile() }
    DispatchQueue.global().async(group: reads) { stderr = errPipe.fileHandleForReading.readDataToEndOfFile() }

    var waitStatus: Int32 = 0
    let exited = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        while waitpid(pid, &waitStatus, 0) == -1 && errno == EINTR {}
        exited.signal()
    }

    var reaped = exited.wait(timeout: .now() + timeout) == .success
    let timedOut = !reaped
    if timedOut {
        kill(-pid, SIGTERM)
        reaped = exited.wait(timeout: .now() + 1) == .success
        if !reaped {
            kill(-pid, SIGKILL)
            reaped = exited.wait(timeout: .now() + 5) == .success
        }
    }
    kill(-pid, SIGKILL)  // descendientes que sigan vivos con las tuberías abiertas
    // Un proceso de root (sudo) no se puede matar desde aquí: se avisa con su PID en vez de esperar sin fin.
    guard reaped, reads.wait(timeout: .now() + 5) == .success else {
        throw ProbeError("\(argv[0]) (PID \(pid)) no termina: hay que matarlo a mano")
    }
    guard !timedOut else {
        throw ProbeError("\(argv[0]) superó el plazo de \(Int(timeout)) s")
    }

    let signal = waitStatus & 0x7f
    let status = signal == 0 ? (waitStatus >> 8) & 0xff : 128 + signal
    return CommandResult(status: status, stdout: stdout, stderr: String(decoding: stderr, as: UTF8.self))
}

/// Lanza `argv` sin esperarlo ni leer su salida. Un hilo recoge su final para que no quede como zombi.
func spawnDetached(_ argv: [String]) throws {
    let pid = try spawn(argv)
    DispatchQueue.global().async {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
    }
}
