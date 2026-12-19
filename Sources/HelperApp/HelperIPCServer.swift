import AppKit
import Darwin
import Foundation

/// Multithreaded Unix Domain Socket JSON-RPC server running inside `JiestHelper.app`.
final class HelperIPCServer: @unchecked Sendable {
    private let socketPath: String
    private let acceptQueue = DispatchQueue(label: "com.jiest.helper.ipc.accept", qos: .userInitiated)
    private let clientQueue = DispatchQueue(label: "com.jiest.helper.ipc.client", qos: .userInitiated, attributes: .concurrent)
    private let engine = HelperCaptureEngine()

    private let lock = NSLock()
    private var serverFD: Int32 = -1
    private var isRunning = false

    init(socketPath: String) {
        self.socketPath = socketPath
    }

    func shutdown() async {
        await engine.shutdown()
    }

    func start() {
        lock.lock()
        if isRunning {
            lock.unlock()
            return
        }
        isRunning = true
        lock.unlock()

        let socketURL = URL(fileURLWithPath: socketPath)
        try? FileManager.default.createDirectory(
            at: socketURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        unlink(socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            Darwin.close(fd)
            return
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
            sunPathPtr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                for i in 0..<pathBytes.count {
                    dst[i] = pathBytes[i]
                }
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            Darwin.close(fd)
            return
        }

        chmod(socketPath, 0o600)
        guard Darwin.listen(fd, 32) == 0 else {
            Darwin.close(fd)
            unlink(socketPath)
            return
        }

        lock.lock()
        self.serverFD = fd
        lock.unlock()

        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
    }

    func stop() {
        lock.lock()
        isRunning = false
        let fd = serverFD
        serverFD = -1
        lock.unlock()

        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        unlink(socketPath)
    }

    private func acceptLoop(listenFD: Int32) {
        while true {
            var clientAddr = sockaddr()
            var addrLen = socklen_t(MemoryLayout<sockaddr>.size)
            let clientFD = Darwin.accept(listenFD, &clientAddr, &addrLen)
            if clientFD < 0 {
                if errno == EINTR { continue }
                lock.lock()
                let stillRunning = isRunning
                lock.unlock()
                if !stillRunning { break }
                continue
            }

            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            clientQueue.async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { Darwin.close(fd) }

        guard let reqData = HelperSocketFraming.readPacket(from: fd) else {
            return
        }

        let decoder = JSONDecoder()
        let encoder = JSONEncoder()

        let request: HelperIPCRequest
        do {
            request = try decoder.decode(HelperIPCRequest.self, from: reqData)
        } catch {
            let errResp = HelperIPCResponse(
                id: "",
                ok: false,
                errorCode: "invalid_request",
                errorMessage: error.localizedDescription
            )
            if let data = try? encoder.encode(errResp) {
                _ = HelperSocketFraming.writePacket(data, to: fd)
            }
            return
        }

        let semaphore = DispatchSemaphore(value: 0)
        let responseBox = LockedBox<HelperIPCResponse?>(nil)
        let engineRef = self.engine

        Task.detached(priority: .userInitiated) {
            let response = await engineRef.handle(request)
            responseBox.set(response)
            semaphore.signal()
        }

        semaphore.wait()
        let response = responseBox.get() ?? HelperIPCResponse(
            id: request.id,
            ok: false,
            errorCode: "internal_error",
            errorMessage: "Helper produced empty response."
        )

        if let data = try? encoder.encode(response) {
            _ = HelperSocketFraming.writePacket(data, to: fd)
        }

        if case .shutdown = request.command {
            Task { @MainActor in
                NSApp.terminate(nil)
            }
        }
    }
}

private final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) {
        self.value = value
    }

    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
