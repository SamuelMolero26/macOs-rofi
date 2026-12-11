import CoreServices
import Foundation
import RofiAppKit
import RofiCore
import os

// ADR 0003: `rofi -resident` keeps AppKit warm, and `rofi -show` hands it
// the run over a Unix socket. The server runs each request as its client:
// the client's stdio, cwd and environment become its own until it replies
// with the exit status. -dmenu always runs in-process.

/// `ROFI_RESIDENT_SOCKET`, else `rofi.sock` in the per-user temporary
/// directory, which only this user can enter.
func residentSocketPath() -> String {
    if let path = ProcessInfo.processInfo.environment["ROFI_RESIDENT_SOCKET"] { return path }
    var directory = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard confstr(_CS_DARWIN_USER_TEMP_DIR, &directory, directory.count) > 0 else {
        return NSTemporaryDirectory() + "rofi.sock"
    }
    return directory.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } + "rofi.sock"
}

/// This executable's resolved path and modification time.
func residentIdentity() -> [UInt8] {
    guard let executable = Bundle.main.executablePath, let resolved = realpath(executable, nil) else { return [] }
    defer { free(resolved) }
    var info = stat()
    guard stat(resolved, &info) == 0 else { return [] }
    let modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
    return Array("\(String(cString: resolved))@\(modified)".utf8)
}

/// Hands `argv` to the resident server and returns the exit status it
/// replies, or nil to run in-process: no server, or one from another build.
/// Ctrl-C kills this client as it would rofi; the server sees the hang-up.
func forwardToResident(_ argv: [[UInt8]]) -> Int32? {
    let connection = socket(AF_UNIX, SOCK_STREAM, 0)
    guard connection >= 0 else { return nil }
    defer { close(connection) }
    var noSignal: Int32 = 1
    setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
    guard withSocketAddress(residentSocketPath(), { connect(connection, $0, $1) }) == 0 else { return nil }
    let directory = getcwd(nil, 0).map { path in
        defer { free(path) }
        return bytes(of: path)
    }
    let payload = ResidentRequest(
        identity: residentIdentity(), directory: directory ?? [], argv: argv, environment: environmentEntries()
    ).payload
    let length = withUnsafeBytes(of: UInt32(payload.count).bigEndian, Array.init)
    // Writes fail only once the server hung up, and a busy server answers
    // before reading the request, so its answer is read even then.
    if sendDescriptors(connection, length, [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO]) {
        _ = writeAll(connection, payload)
    }
    guard let reply = readExactly(connection, 1) else { return nil }
    return Int32(reply[0])
}

/// `rofi -resident`: serves `-show` requests one at a time until killed.
@MainActor func runResident() -> Never {
    signal(SIGPIPE, SIG_IGN)
    let path = residentSocketPath()
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    // A server that died leaves its socket behind.
    unlink(path)
    guard listener >= 0, withSocketAddress(path, { bind(listener, $0, $1) }) == 0, listen(listener, 8) == 0 else {
        fail("cannot listen on \(path): \(String(cString: strerror(errno)))")
    }
    let identity = residentIdentity()
    let ownStdio = [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO].map { dup($0) }
    let serving = OSAllocatedUnfairLock(initialState: false)
    startResidentApplication()
    residentDiscovery = DiscoveryCache(watch: watchWithFSEvents)
    Thread.detachNewThread {
        while true {
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { continue }
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard getpeereid(connection, &uid, &gid) == 0, uid == getuid() else {
                close(connection)
                continue
            }
            let busy = serving.withLock { busy in
                defer { busy = true }
                return busy
            }
            // A -show while a panel is open closes it, as Esc would, so the
            // same hotkey toggles rofi; the request itself exits 1, the way a
            // second upstream rofi gives up.
            guard !busy else {
                _ = writeAll(connection, [1])
                close(connection)
                DispatchQueue.main.async { MainActor.assumeIsolated { cancelResidentPanel() } }
                continue
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    pendingConnections.append(connection)
                    wakeResidentApplication()
                }
            }
        }
    }
    while true {
        if pendingConnections.isEmpty { runResidentIdle() }
        guard !pendingConnections.isEmpty else { continue }
        let connection = pendingConnections.removeFirst()
        serve(connection, identity: identity, ownStdio: ownStdio)
        close(connection)
        serving.withLock { $0 = false }
    }
}

@MainActor private var pendingConnections: [Int32] = []

/// Discovery kept between shows; nil outside a resident server.
@MainActor var residentDiscovery: DiscoveryCache?

/// FSEvents over `directories` and everything below them. `changed` runs on
/// a private queue. A watch that cannot start reports a change at once, so
/// nothing is kept unwatched.
@Sendable func watchWithFSEvents(_ directories: [String], _ changed: @escaping @Sendable () -> Void)
    -> @Sendable () -> Void
{
    final class Handler {
        let changed: @Sendable () -> Void
        init(_ changed: @escaping @Sendable () -> Void) { self.changed = changed }
    }
    var context = FSEventStreamContext(
        version: 0, info: Unmanaged.passRetained(Handler(changed)).toOpaque(), retain: nil,
        release: { Unmanaged<Handler>.fromOpaque($0!).release() }, copyDescription: nil)
    let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
        Unmanaged<Handler>.fromOpaque(info!).takeUnretainedValue().changed()
    }
    guard
        let stream = FSEventStreamCreate(
            nil, callback, &context, directories as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.1,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagNone))
    else {
        changed()
        return {}
    }
    let queue = DispatchQueue(label: "rofi.discovery-watch")
    FSEventStreamSetDispatchQueue(stream, queue)
    FSEventStreamStart(stream)
    nonisolated(unsafe) let started = stream
    return {
        queue.async {
            FSEventStreamStop(started)
            FSEventStreamInvalidate(started)
            FSEventStreamRelease(started)
        }
    }
}

@MainActor private func serve(_ connection: Int32, identity: [UInt8], ownStdio: [Int32]) {
    guard let (header, stdio) = receiveDescriptors(connection, count: 3) else { return }
    // Closed before the reply, so the client's pipes end when it gets it.
    var unclosed = stdio
    defer { for descriptor in unclosed { close(descriptor) } }
    let length = header.reduce(0) { $0 << 8 | Int($1) }
    guard stdio.count == 3, length <= 1 << 24, let payload = readExactly(connection, length),
        let request = ResidentRequest(payload: payload)
    else { return }
    guard request.identity == identity else {
        // When this server's own binary changed, quit for launchd to start
        // the new one; the client runs in-process meanwhile.
        if residentIdentity() != identity { exit(EXIT_SUCCESS) }
        return
    }
    for (descriptor, target) in zip(stdio, [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO]) { dup2(descriptor, target) }
    chdir(cString(request.directory))
    replaceEnvironment(with: request.environment)
    // The client sends nothing more, so a readable socket is its hang-up.
    // ponytail: the server quits with the panel and launchd restarts it;
    // a -show in the next ~0.2s runs in-process. Close only the panel if
    // those restarts are ever felt.
    let hangUp = DispatchSource.makeReadSource(fileDescriptor: connection, queue: .main)
    hangUp.setEventHandler { exit(EXIT_SUCCESS) }
    hangUp.resume()
    let status = showCommand(Arguments(rawArgv: request.argv))
    hangUp.cancel()
    for (descriptor, target) in zip(ownStdio, [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO]) { dup2(descriptor, target) }
    for descriptor in stdio { close(descriptor) }
    unclosed = []
    _ = writeAll(connection, [UInt8(truncatingIfNeeded: status)])
}

/// `environ` as raw `NAME=value` entries.
private func environmentEntries() -> [[UInt8]] {
    var entries: [[UInt8]] = []
    var entry = environ
    while let pointer = entry.pointee {
        entries.append(bytes(of: pointer))
        entry += 1
    }
    return entries
}

private func bytes(of string: UnsafePointer<CChar>) -> [UInt8] {
    Array(
        UnsafeBufferPointer(start: UnsafeRawPointer(string).assumingMemoryBound(to: UInt8.self), count: strlen(string)))
}

private func replaceEnvironment(with entries: [[UInt8]]) {
    for entry in environmentEntries() {
        unsetenv(cString(Array(entry.prefix { $0 != UInt8(ascii: "=") })))
    }
    for entry in entries {
        guard let equals = entry.firstIndex(of: UInt8(ascii: "=")), equals > 0 else { continue }
        setenv(cString(Array(entry[..<equals])), cString(Array(entry[(equals + 1)...])), 1)
    }
}

private func withSocketAddress(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
    var address = sockaddr_un()
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return -1 }
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
    return withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
}

/// Sends `data` with `descriptors` attached (SCM_RIGHTS).
private func sendDescriptors(_ socket: Int32, _ data: [UInt8], _ descriptors: [Int32]) -> Bool {
    var control = controlBuffer(count: descriptors.count)
    control.withUnsafeMutableBytes { raw in
        raw.storeBytes(
            of: cmsghdr(cmsg_len: socklen_t(raw.count), cmsg_level: SOL_SOCKET, cmsg_type: SCM_RIGHTS), as: cmsghdr.self
        )
        for (index, descriptor) in descriptors.enumerated() {
            raw.storeBytes(of: descriptor, toByteOffset: MemoryLayout<cmsghdr>.size + index * 4, as: Int32.self)
        }
    }
    var data = data
    return transfer(&data, &control) { sendmsg(socket, $0, 0) } == data.count
}

/// Receives `count` bytes and the descriptors sent with them.
private func receiveDescriptors(_ socket: Int32, count: Int) -> (data: [UInt8], descriptors: [Int32])? {
    var data = [UInt8](repeating: 0, count: 4)
    var control = controlBuffer(count: count)
    let received = transfer(&data, &control) { recvmsg(socket, $0, MSG_WAITALL) }
    let header = control.withUnsafeBytes { $0.load(as: cmsghdr.self) }
    let descriptors =
        header.cmsg_level == SOL_SOCKET && header.cmsg_type == SCM_RIGHTS
        ? (0..<(Int(header.cmsg_len) - MemoryLayout<cmsghdr>.size) / 4).map { index in
            control.withUnsafeBytes { $0.load(fromByteOffset: MemoryLayout<cmsghdr>.size + index * 4, as: Int32.self) }
        } : []
    guard received == data.count else {
        for descriptor in descriptors { close(descriptor) }
        return nil
    }
    return (data, descriptors)
}

private func controlBuffer(count: Int) -> [UInt8] {
    [UInt8](repeating: 0, count: MemoryLayout<cmsghdr>.size + count * 4)
}

private func transfer(
    _ data: inout [UInt8], _ control: inout [UInt8], _ call: (UnsafeMutablePointer<msghdr>) -> Int
) -> Int {
    data.withUnsafeMutableBytes { data in
        control.withUnsafeMutableBytes { control in
            var vector = iovec(iov_base: data.baseAddress, iov_len: data.count)
            return withUnsafeMutablePointer(to: &vector) { vector in
                var message = msghdr(
                    msg_name: nil, msg_namelen: 0, msg_iov: vector, msg_iovlen: 1, msg_control: control.baseAddress,
                    msg_controllen: socklen_t(control.count), msg_flags: 0)
                return call(&message)
            }
        }
    }
}

private func readExactly(_ descriptor: Int32, _ count: Int) -> [UInt8]? {
    var bytes = [UInt8](repeating: 0, count: count)
    var offset = 0
    while offset < count {
        let read = bytes.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress! + offset, count - offset) }
        guard read > 0 else { return nil }
        offset += read
    }
    return bytes
}

private func writeAll(_ descriptor: Int32, _ bytes: [UInt8]) -> Bool {
    var offset = 0
    while offset < bytes.count {
        let written = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress! + offset, bytes.count - offset) }
        guard written > 0 else { return false }
        offset += written
    }
    return true
}
