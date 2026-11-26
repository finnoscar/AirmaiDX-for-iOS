import Foundation
import StikJIT

/// Debugging must happen in a different process from the game host.
@objc(AirmaiJITHelperHandler)
final class AirmaiJITHelperHandler: NSObject, NSExtensionRequestHandling {
    private static let queue = DispatchQueue(label: "com.airmai.local-jit")
    func beginRequest(with context: NSExtensionContext) {
        let data = (context.inputItems.first as? NSExtensionItem)?.userInfo?[LocalJITRequest.requestKey] as? Data
        Self.queue.async {
            let response: LocalJITRequest.Response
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
                try StikJIT.enableJIT(targetPID: request.pid, pairingFile: pairing,
                    ddiPaths: DDIPaths.default(in: root), script: .customBase64(request.script), forceScript: true,
                    preparationProgress: { NSLog("[AirmaiJIT] %@", String(describing: $0)) },
                    progress: { NSLog("[AirmaiJIT] %@", $0) })
                response = .init(success: true, message: "Debugger detached")
            } catch {
                response = .init(success: false, message: error.localizedDescription)
            }
            let item = NSExtensionItem()
            item.userInfo = [LocalJITRequest.responseKey: (try? JSONEncoder().encode(response)) ?? Data()]
            context.completeRequest(returningItems: [item])
        }
    }
}
