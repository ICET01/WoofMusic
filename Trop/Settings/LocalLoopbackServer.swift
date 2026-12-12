//
//  LocalLoopbackServer.swift
//  Trop
//

import Foundation
import Network
import UIKit

/// Ephemeral HTTP server on `127.0.0.1` that streams a decrypted `.ipa`
/// to SideStore (`sidestore://install?url=...`) while holding a background task.
@MainActor
final class LocalLoopbackServer {
    static let shared = LocalLoopbackServer()

    private var listener: NWListener?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var shutdownTask: Task<Void, Never>?

    private init() {}

    /// Serves `fileURL` at `http://127.0.0.1:<port>/WoofMusic.ipa` for 90 seconds.
    func serve(fileURL: URL) async throws -> URL {
        stop()

        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)

        let newListener = try NWListener(using: params)
        self.listener = newListener

        beginBackgroundKeepAlive()

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            newListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if !resumed, let assigned = newListener.port?.rawValue {
                        resumed = true
                        continuation.resume(returning: assigned)
                    }
                case .failed(let error):
                    if !resumed {
                        resumed = true
                        continuation.resume(throwing: error)
                    }
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { connection in
                Self.handle(connection: connection, fileURL: fileURL, fileSize: fileSize)
            }
            newListener.start(queue: .global(qos: .userInitiated))
        }

        shutdownTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(90))
            self?.stop()
        }

        return URL(string: "http://127.0.0.1:\(port)/WoofMusic.ipa")!
    }

    func stop() {
        shutdownTask?.cancel()
        shutdownTask = nil
        listener?.cancel()
        listener = nil
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    private func beginBackgroundKeepAlive() {
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "WoofMusicLoopbackOTA") { [weak self] in
            Task { @MainActor in
                self?.stop()
            }
        }
    }

    nonisolated private static func handle(connection: NWConnection, fileURL: URL, fileSize: Int64) {
        connection.start(queue: .global(qos: .userInitiated))
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, error in
            guard error == nil, let data, let request = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let firstLine = request.split(separator: "\r\n", maxSplits: 1).first ?? ""
            let isHead = firstLine.hasPrefix("HEAD ")
            let headers = [
                "HTTP/1.1 200 OK",
                "Content-Type: application/octet-stream",
                "Content-Disposition: attachment; filename=\"WoofMusic.ipa\"",
                "Content-Length: \(fileSize)",
                "Connection: close",
                "\r\n"
            ].joined(separator: "\r\n")

            connection.send(content: Data(headers.utf8), completion: .contentProcessed { sendErr in
                if sendErr != nil || isHead {
                    connection.cancel()
                    return
                }
                guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
                    connection.cancel()
                    return
                }
                streamChunks(handle: handle, connection: connection)
            })
        }
    }

    nonisolated private static func streamChunks(handle: FileHandle, connection: NWConnection) {
        let chunk = (try? handle.read(upToCount: 262_144)) ?? Data()
        if chunk.isEmpty {
            try? handle.close()
            connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }
        connection.send(content: chunk, completion: .contentProcessed { err in
            if err != nil {
                try? handle.close()
                connection.cancel()
                return
            }
            streamChunks(handle: handle, connection: connection)
        })
    }
}
