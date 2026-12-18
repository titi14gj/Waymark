import Foundation
import UIKit
import UniformTypeIdentifiers

/// File categories selectable via the native UIKit `UIDocumentPickerViewController`.
enum DocumentImportKind: Sendable {
    case gpx
    case backupOrGPX

    var contentTypes: [UTType] {
        var types: [UTType] = []
        func appendUnique(_ type: UTType?) {
            guard let type, !types.contains(type) else { return }
            types.append(type)
        }
        switch self {
        case .gpx:
            appendUnique(.relocGPX)
            appendUnique(UTType(filenameExtension: "gpx"))
            appendUnique(.xml)
            appendUnique(.data)
        case .backupOrGPX:
            appendUnique(.json)
            appendUnique(UTType(filenameExtension: "json"))
            appendUnique(.relocGPX)
            appendUnique(UTType(filenameExtension: "gpx"))
            appendUnique(.xml)
            appendUnique(.data)
        }
        return types
    }
}

/// Presents native UIKit `UIDocumentPickerViewController(asCopy: true)` directly from the active
/// key window's topmost view controller, avoiding SwiftUI `.fileImporter` multi-modifier conflicts,
/// sheet dismissal races, and external security-scoped file read failures.
@MainActor
final class RelocDocumentPicker: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    private static var activeSession: RelocDocumentPicker?

    private let onPick: (URL) -> Void
    private let onCancel: (() -> Void)?

    private init(onPick: @escaping (URL) -> Void, onCancel: (() -> Void)?) {
        self.onPick = onPick
        self.onCancel = onCancel
        super.init()
    }

    static func present(
        kind: DocumentImportKind,
        onPick: @escaping (URL) -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        guard let presenter = topmostPresenter() else {
            onCancel?()
            return
        }

        // If a sheet (e.g. PlacesSheet) is mid-dismissal, wait for its transition to finish first.
        if let dismissing = presenter.presentedViewController, dismissing.isBeingDismissed {
            if let coordinator = dismissing.transitionCoordinator {
                coordinator.animate(alongsideTransition: nil) { _ in
                    Task { @MainActor in
                        Self.present(kind: kind, onPick: onPick, onCancel: onCancel)
                    }
                }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    Self.present(kind: kind, onPick: onPick, onCancel: onCancel)
                }
            }
            return
        }

        let session = RelocDocumentPicker(onPick: onPick, onCancel: onCancel)
        Self.activeSession = session

        let picker = UIDocumentPickerViewController(forOpeningContentTypes: kind.contentTypes, asCopy: true)
        picker.delegate = session
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.modalPresentationStyle = .formSheet
        picker.presentationController?.delegate = session

        presenter.present(picker, animated: true)
    }

    nonisolated func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let pickedURL = urls.first else {
            Task { @MainActor in
                Self.activeSession?.finishCancelled()
            }
            return
        }

        // Copy synchronously while the picker's `asCopy` temp file is guaranteed alive.
        let stagedURL = Self.stageTemporaryCopy(from: pickedURL) ?? pickedURL
        Task { @MainActor in
            guard let session = Self.activeSession else { return }
            Self.activeSession = nil
            // Wait for UIKit's picker dismissal animation to complete so any SwiftUI alert presents cleanly.
            if let coordinator = controller.transitionCoordinator {
                coordinator.animate(alongsideTransition: nil) { _ in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        session.onPick(stagedURL)
                    }
                }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.38) {
                    session.onPick(stagedURL)
                }
            }
        }
    }

    nonisolated func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        Task { @MainActor in
            Self.activeSession?.finishCancelled()
        }
    }

    nonisolated func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        Task { @MainActor in
            Self.activeSession?.finishCancelled()
        }
    }

    private func finishCancelled() {
        let cancel = onCancel
        if Self.activeSession === self {
            Self.activeSession = nil
        }
        cancel?()
    }

    private static func topmostPresenter() -> UIViewController? {
        let keyWindow = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
            ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first
        guard var top = keyWindow?.rootViewController else { return nil }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    private nonisolated static func stageTemporaryCopy(from sourceURL: URL) -> URL? {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("RelocImport", isDirectory: true)
        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            let originalName = sourceURL.lastPathComponent.isEmpty ? "imported_file" : sourceURL.lastPathComponent
            let destURL = stagingDir.appendingPathComponent("\(UUID().uuidString)_\(originalName)")
            if fm.fileExists(atPath: destURL.path) {
                try? fm.removeItem(at: destURL)
            }
            do {
                try fm.copyItem(at: sourceURL, to: destURL)
                return destURL
            } catch {
                // Coordinated read fallback for FileProvider / iCloud items.
                var coordError: NSError?
                var copied: URL?
                let coordinator = NSFileCoordinator()
                coordinator.coordinate(readingItemAt: sourceURL, options: [], error: &coordError) { readableURL in
                    do {
                        try fm.copyItem(at: readableURL, to: destURL)
                        copied = destURL
                    } catch {
                        if let data = try? Data(contentsOf: readableURL) {
                            do {
                                try data.write(to: destURL, options: .atomic)
                                copied = destURL
                            } catch {
                                copied = nil
                            }
                        }
                    }
                }
                return copied
            }
        } catch {
            return nil
        }
    }
}
