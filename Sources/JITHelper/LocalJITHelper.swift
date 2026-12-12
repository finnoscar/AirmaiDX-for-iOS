import Foundation
import StikJIT
import Synchronization

/// Debugging must happen in a different process from the game host.
@objc(AirmaiJITHelperHandler)
final class AirmaiJITHelperHandler: NSObject, NSExtensionRequestHandling {
    private static let queue = DispatchQueue(label: "com.airmai.local-jit")
    func beginRequest(with context: NSExtensionContext) {
        let data = (context.inputItems.first as? NSExtensionItem)?.userInfo?[LocalJITRequest.requestKey] as? Data
        Self.queue.async {
            let response: LocalJITRequest.Response
            let lastStage = Mutex(LocalJITRequest.Stage.helper)
            do {
                guard let data else { throw CocoaError(.fileReadCorruptFile) }
                let request = try JSONDecoder().decode(LocalJITRequest.self, from: data)
                guard request.pid > 0, !request.pairing.isEmpty, !request.script.isEmpty else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let root = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("AirmaiJIT", isDirectory: true)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                let pairing = root.appendingPathComponent(UUID().uuidString + ".plist")
                try request.pairing.write(to: pairing, options: [.atomic, .completeFileProtection])
                defer { try? FileManager.default.removeItem(at: pairing) }
                let configuration: StikJIT.Configuration = request.remotePairingPort.map { .init(rsdPort: $0, automaticallyDiscoverRSDPort: false) } ?? .default
                try StikJIT.enableJIT(targetPID: request.pid, pairingFile: pairing,
                    ddiPaths: DDIPaths.default(in: root), configuration: configuration,
                    script: .customBase64(request.script), forceScript: true,
                    preparationProgress: { stage in
                        lastStage.withLock { current in
                            switch stage {
                            case .checkingReachability: current = .checkingReachability
                            case .checkingDDI: current = .checkingDDI
                            case .downloadingDDI: current = .downloadingDDI
                            case .mountingDDI: current = .mountingDDI
                            case .verifyingDDI: current = .verifyingDDI
                            case .ready: current = .connectingDebugger
                            @unknown default: current = .helper
                            }
                        }
                        NSLog("[AirmaiJIT] %@", String(describing: stage))
                    }, progress: { NSLog("[AirmaiJIT] %@", $0) })
                response = .init(success: true, message: "Debugger detached")
            } catch {
                let category = Self.category(error)
                // Only the host can validate a fresh route before trying again.
                // Once preparation completes, the debugger could have started the script.
                var stage = lastStage.withLock { $0 }
                if stage == .checkingDDI {
                    let reason = error.localizedDescription
                    if reason.contains("failed to create RSD tunnel") {
                        stage = .creatingRSDTunnel
                    } else if reason.contains("failed to query installed DDI cryptex") {
                        stage = .queryingInstalledDDI
                    }
                }
                if stage == .connectingDebugger {
                    let reason = error.localizedDescription
                    if reason.contains("failed to connect remote server") {
                        stage = .connectingRemoteServer
                    } else if reason.contains("failed to connect debug proxy") {
                        stage = .connectingDebugProxy
                    }
                }
                // Rediscovering the pairing port cannot repair a service on an established tunnel.
                let canRetry = category == .connection && (stage == .checkingReachability || stage == .creatingRSDTunnel)
                response = .init(success: false, message: error.localizedDescription,
                                 failure: category, canRetryConnection: canRetry, stage: stage)
            }
            let item = NSExtensionItem()
            item.userInfo = [LocalJITRequest.responseKey: (try? JSONEncoder().encode(response)) ?? Data()]
            context.completeRequest(returningItems: [item])
        }
    }

    private static func category(_ error: Error) -> LocalJITRequest.Failure {
        guard let error = error as? StikJITError else { return .helper }
        switch error {
        case .pairingFile: return .pairing
        case .ddiDownload, .ddiFilesMissing, .ddiNotMounted: return .developerImage
        case .debugProxyUnavailable, .scriptUnavailable, .customScript, .scriptExecution, .txmDetectionUnavailable:
            return .debugger
        case .device, .deviceNotReady:
            let reason = error.localizedDescription.lowercased()
            if ["invalidhostid", "invalid host id", "pairing rejected", "invalid pairing", "pair verification"].contains(where: reason.contains) {
                return .pairing
            }
            if ["connection refused", "connectionrefused", "connection reset", "connectionreset",
                "timed out", "timedout", "network unreachable", "networkunreachable",
                "host unreachable", "hostunreachable", "no route", "early eof"].contains(where: reason.contains) {
                return .connection
            }
            return .debugger
        @unknown default: return .helper
        }
    }
}
