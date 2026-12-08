import Darwin
import Foundation

enum DriverTools {
    static let bin = Bundle.main.bundleURL.appendingPathComponent("Contents/bin")
    static let driver = bin.appendingPathComponent("tx50uh")
    static let usb = bin.appendingPathComponent("tx50uh-usb")

    struct Result {
        var status: Int32
        var output: String
    }

    static func run(_ executable: URL, _ arguments: [String], separateErrors: Bool = false) async -> Result {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let output = Pipe()
                process.executableURL = executable
                process.arguments = arguments
                process.standardOutput = output
                process.standardError = separateErrors ? FileHandle.nullDevice : output
                do {
                    try process.run()
                    let data = output.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    continuation.resume(returning: Result(
                        status: process.terminationStatus, output: String(decoding: data, as: UTF8.self)))
                } catch {
                    continuation.resume(returning: Result(status: -1, output: error.localizedDescription))
                }
            }
        }
    }

    static func authorization(_ executable: URL, _ arguments: [String]) -> [String] {
        // Only launch fixed bundled tools. Neither SSID nor password crosses the script boundary.
        let script = """
        on run argv
            set commandLine to "exec /usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin"
            repeat with part in argv
                set commandLine to commandLine & " " & quoted form of (contents of part)
            end repeat
            do shell script commandLine with administrator privileges
        end run
        """
        return ["-e", script, "--", executable.path] + arguments
    }

    // A root process started by osascript has no audit user, so macOS cannot show the Removable
    // Volumes consent dialog and denies access. Run the switch in the logged-in user's session.
    static func authorizationInUserSession(_ executable: URL, _ arguments: [String]) -> [String] {
        authorization(URL(fileURLWithPath: "/bin/launchctl"),
                      ["asuser", String(getuid()), executable.path] + arguments)
    }

    static let osascript = URL(fileURLWithPath: "/usr/bin/osascript")
}

@MainActor
final class DriverSession {
    enum Event {
        case message(String)
        case finished(Int32, String)
    }

    private let notify: (Event) -> Void
    private var listener: DispatchSourceRead?
    private var socket: FileHandle?
    private var process: Process?
    private var directory: String?
    private var input = Data()
    private var pendingOutput = Data()

    init(_ notify: @escaping (Event) -> Void) { self.notify = notify }

    func start(ssid: String, password: String, open: Bool, preferred: Bool) throws {
        let name = Array(ssid.utf8)
        let key = Array(password.utf8)
        let safe: (UInt8) -> Bool = { $0 >= 32 && $0 != 127 }
        guard (1...32).contains(name.count), name.allSatisfy(safe),
              (open ? key.isEmpty : (8...63).contains(key.count) && key.allSatisfy(safe)) else {
            throw CocoaError(.validationStringPatternMatching)
        }
        input = Data([(open ? 1 : 0) | (preferred ? 2 : 0), UInt8(name.count), UInt8(key.count)])
        input.append(contentsOf: name)
        input.append(contentsOf: key)

        var template = Array("/tmp/tx50uh-ui.XXXXXXXX".utf8CString)
        guard let directory = template.withUnsafeMutableBufferPointer({ buffer in
            mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
        }) else { throw posixError() }
        self.directory = directory
        let path = directory + "/driver"
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw posixError() }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = path.utf8CString
        let pathLength = pathBytes.count - 1
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: pathBytes.map { UInt8(bitPattern: $0) })
        }
        let size = MemoryLayout<sockaddr_un>.offset(of: \.sun_path)! + pathLength
        address.sun_len = UInt8(size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 1) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) != -1, fcntl(fd, F_SETFD, FD_CLOEXEC) != -1 else {
            let error = posixError()
            Darwin.close(fd)
            throw error
        }

        let listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        self.listener = listener
        listener.setEventHandler { [weak self] in self?.acceptPeer(from: fd) }
        listener.setCancelHandler { Darwin.close(fd) }
        listener.resume()

        let process = Process()
        let log = Pipe()
        process.executableURL = DriverTools.osascript
        process.arguments = DriverTools.authorization(DriverTools.driver, ["gui-session", path, String(getuid())])
        process.standardOutput = log
        process.standardError = log
        self.process = process
        do {
            try process.run()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let output = log.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.process === process else { return }
                    self.finish(status: process.terminationStatus, output: String(decoding: output, as: UTF8.self))
                }
            }
        } catch {
            closeSocket()
            self.process = nil
            throw error
        }
    }

    private func acceptPeer(from fd: Int32) {
        let peer = Darwin.accept(fd, nil, nil)
        guard peer >= 0 else { return }
        var uid: uid_t = 1
        var gid: gid_t = 0
        var enabled: Int32 = 1
        guard getpeereid(peer, &uid, &gid) == 0, uid == 0,
              fcntl(peer, F_SETFD, FD_CLOEXEC) != -1,
              setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            Darwin.close(peer)
            return
        }

        let handle = FileHandle(fileDescriptor: peer, closeOnDealloc: true)
        socket = handle
        listener?.cancel()
        listener = nil
        removeDirectory()
        defer {
            input.resetBytes(in: 0..<input.count)
            input.removeAll()
        }
        do {
            try handle.write(contentsOf: input)
            handle.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                DispatchQueue.main.async { self?.receive(data, from: handle) }
            }
        } catch {
            closeSocket()
        }
    }

    private func receive(_ data: Data, from handle: FileHandle) {
        guard socket === handle else { return }
        if data.isEmpty {
            handle.readabilityHandler = nil
            return
        }
        pendingOutput.append(data)
        while let newline = pendingOutput.firstIndex(of: 10) {
            let message = String(decoding: pendingOutput[..<newline], as: UTF8.self)
            pendingOutput.removeSubrange(...newline)
            notify(.message(message))
        }
        if pendingOutput.count > 1024 { closeSocket() }
    }

    func setPreferred(_ enabled: Bool) -> Bool {
        guard let socket else { return false }
        do {
            try socket.write(contentsOf: Data([enabled ? 49 : 48]))
            return true
        } catch {
            return false
        }
    }

    func stop(online: Bool) {
        if online, let socket, (try? socket.write(contentsOf: Data([81]))) != nil { return }
        closeSocket()
        if process?.isRunning == true, !online { process?.terminate() }
    }

    private func finish(status: Int32, output: String) {
        closeSocket()
        process = nil
        notify(.finished(status, output))
    }

    private func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private func removeDirectory() {
        if let directory {
            try? FileManager.default.removeItem(atPath: directory)
            self.directory = nil
        }
    }

    func closeSocket() {
        listener?.cancel()
        listener = nil
        socket?.readabilityHandler = nil
        try? socket?.close()
        socket = nil
        input.resetBytes(in: 0..<input.count)
        input.removeAll()
        removeDirectory()
    }
}
