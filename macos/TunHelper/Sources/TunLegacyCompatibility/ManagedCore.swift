import os
import Foundation
import Darwin
import TunShared

public protocol ManagedCore: AnyObject {
    var pid: Int32 { get }
    var isRunning: Bool { get }
    var exitCode: Int32 { get }
    var exitSignal: Int32? { get }
    func terminate() -> Bool
    func forceKill()
}

public final class NativeCore: ManagedCore {
    private let lock = NSLock()
    private let stdout = Pipe()
    private let stderr = Pipe()
    private let stdin: FileHandle
    private var child: pid_t = 0
    private var running = true
    private var status: Int32 = 0
    public var pid: Int32 { child }
    public var isRunning: Bool { lock.lock(); defer { lock.unlock() }; reap(); return running }
    public var exitCode: Int32 {
        lock.lock(); defer { lock.unlock() }; reap()
        return status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
    }
    public var exitSignal: Int32? {
        lock.lock(); defer { lock.unlock() }; reap()
        let value = status & 0x7f
        return !running && value != 0 ? value : nil
    }

    public init(_ launch: PreparedLaunch, log: @escaping @Sendable (String) -> Void) throws {
        guard let nullIn = FileHandle(forReadingAtPath: "/dev/null") else {
            throw HelperFailure("spawn_stdin_failed_\(errno)")
        }
        stdin = nullIn
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        func checked(_ result: Int32, _ step: String) throws {
            if result != 0 { throw HelperFailure("spawn_" + step + "_failed_" + String(result)) }
        }
        try checked(posix_spawn_file_actions_init(&actions), "actions")
        defer { posix_spawn_file_actions_destroy(&actions) }
        try checked(posix_spawnattr_init(&attributes), "attributes")
        defer { posix_spawnattr_destroy(&attributes) }
        // Explicitly keep the Core in the launchd job's process group. launchd can
        // clean remaining members if the helper itself crashes or is unloaded.
        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
        try checked(posix_spawnattr_setflags(&attributes, flags), "flags")
        try checked(posix_spawnattr_setpgroup(&attributes, getpgrp()), "group")
        var defaults = sigset_t()
        var mask = sigset_t()
        sigemptyset(&defaults); sigemptyset(&mask)
        for value in [SIGTERM, SIGINT, SIGHUP, SIGPIPE] { sigaddset(&defaults, value) }
        try checked(posix_spawnattr_setsigdefault(&attributes, &defaults), "signals")
        try checked(posix_spawnattr_setsigmask(&attributes, &mask), "mask")
        try checked(posix_spawn_file_actions_addchdir_np(&actions, launch.directory.path), "directory")
        try checked(posix_spawn_file_actions_adddup2(&actions, stdin.fileDescriptor, STDIN_FILENO), "stdin")
        try checked(posix_spawn_file_actions_adddup2(&actions, stdout.fileHandleForWriting.fileDescriptor, STDOUT_FILENO), "stdout")
        try checked(posix_spawn_file_actions_adddup2(&actions, stderr.fileHandleForWriting.fileDescriptor, STDERR_FILENO), "stderr")
        let arguments = ([launch.executable.path] + launch.arguments).map { strdup($0) } + [nil]
        let environment = launch.environment.sorted(by: { $0.key < $1.key }).map { strdup($0.key + "=" + $0.value) } + [nil]
        defer { arguments.forEach { free($0) }; environment.forEach { free($0) } }
        let result = arguments.withUnsafeBufferPointer { argv in
            environment.withUnsafeBufferPointer { env in
                posix_spawn(&child, launch.executable.path, &actions, &attributes,
                            UnsafeMutablePointer(mutating: argv.baseAddress!), UnsafeMutablePointer(mutating: env.baseAddress!))
            }
        }
        guard result == 0 else { running = false; throw HelperFailure("core_spawn_failed_\(result)") }
        try? stdout.fileHandleForWriting.close(); try? stderr.fileHandleForWriting.close()
        for pipe in [stdout, stderr] {
            let lines = CoreLogLines()
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                for line in lines.append(data, end: data.isEmpty) { log(line) }
                if data.isEmpty { handle.readabilityHandler = nil }
            }
        }
    }
    private func reap() {
        if running && child > 0 {
            let result = waitpid(child, &status, WNOHANG)
            if result == child { running = false }
        }
    }
    @discardableResult private func signal(_ value: Int32) -> Bool {
        lock.lock(); defer { lock.unlock() }; reap()
        // Only this object reaps the owned child; a live/zombie child PID cannot be reused.
        return running && child > 0 && Darwin.kill(child, value) == 0
    }
    public func terminate() -> Bool { signal(SIGTERM) }
    public func forceKill() { signal(SIGKILL) }
    deinit {
        signal(SIGTERM)
        stdout.fileHandleForReading.readabilityHandler = nil
        stderr.fileHandleForReading.readabilityHandler = nil
    }
}
