import PhotosUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 顶层 UIViewController 原生拉起器（100% 绕开 SwiftUI Menu/safeAreaInset 吞弹窗问题）

struct PickedMediaItem: Sendable {
    let data: Data
    let filename: String
    let mime: String
    let isImage: Bool
}

final class NativeMediaPresenter: NSObject,
                                          PHPickerViewControllerDelegate,
                                          UINavigationControllerDelegate,
                                          UIImagePickerControllerDelegate,
                                          UIDocumentPickerDelegate {
    static let shared = NativeMediaPresenter()

    private var onPhotos: (([PickedMediaItem]) -> Void)?
    private var onCamera: ((UIImage) -> Void)?
    private var onFiles: (([URL]) -> Void)?
    private var onError: ((String) -> Void)?

    @MainActor
    func presentCamera(onCapture: @escaping (UIImage) -> Void, onError: @escaping (String) -> Void) {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            onError("当前设备无法使用相机。")
            return
        }
        self.onCamera = onCapture
        self.onError = onError
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.allowsEditing = false
        picker.delegate = self
        picker.modalPresentationStyle = .fullScreen
        presentWhenReady(picker)
    }

    @MainActor
    func presentPhotoPicker(maxSelectionCount: Int = 5,
                            onPick: @escaping ([PickedMediaItem]) -> Void,
                            onError: @escaping (String) -> Void) {
        self.onPhotos = onPick
        self.onError = onError
        var config = PHPickerConfiguration()
        config.selectionLimit = maxSelectionCount
        config.filter = .any(of: [.images, .videos])
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        presentWhenReady(picker)
    }

    @MainActor
    func presentFilePicker(onPick: @escaping ([URL]) -> Void, onError: @escaping (String) -> Void) {
        self.onFiles = onPick
        self.onError = onError
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = self
        presentWhenReady(picker)
    }

    @MainActor
    private func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let keyWindow = scenes
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first
        var top = keyWindow?.rootViewController
        while let next = top?.presentedViewController {
            if next.isBeingDismissed { break }
            top = next
        }
        return top
    }

    @MainActor
    private func presentWhenReady(_ vc: UIViewController, attempt: Int = 0) {
        guard let host = topViewController() else {
            if attempt < 8 {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 70_000_000)
                    self.presentWhenReady(vc, attempt: attempt + 1)
                }
            }
            return
        }
        let busy = host.isBeingDismissed
            || host.isBeingPresented
            || host.transitionCoordinator != nil
            || (host.presentedViewController?.isBeingDismissed ?? false)
        if busy && attempt < 12 {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 70_000_000)
                self.presentWhenReady(vc, attempt: attempt + 1)
            }
            return
        }
        host.present(vc, animated: true)
    }

    // MARK: PHPickerViewControllerDelegate

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        let callback = onPhotos
        let errCb = onError
        onPhotos = nil
        onError = nil
        guard !results.isEmpty, let callback else { return }
        Self.loadResults(results) { items, err in
            DispatchQueue.main.async {
                if !items.isEmpty { callback(items) }
                if let err { errCb?(err) }
            }
        }
    }

    private static func loadResults(_ results: [PHPickerResult],
                                    completion: @escaping ([PickedMediaItem], String?) -> Void) {
        let group = DispatchGroup()
        let lock = NSLock()
        var collected: [PickedMediaItem] = []
        var firstError: String?

        for (idx, res) in results.enumerated() {
            let provider = res.itemProvider
            let targetType: UTType
            if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                targetType = .movie
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                targetType = .image
            } else if let first = provider.registeredTypeIdentifiers.first, let ut = UTType(first) {
                targetType = ut
            } else {
                continue
            }

            group.enter()
            provider.loadFileRepresentation(forTypeIdentifier: targetType.identifier) { url, err in
                defer { group.leave() }
                if let err {
                    lock.lock()
                    if firstError == nil { firstError = "读取相册文件失败：\(err.localizedDescription)" }
                    lock.unlock()
                    return
                }
                guard let url else { return }
                do {
                    var data = try Data(contentsOf: url)
                    var ext = url.pathExtension.lowercased()
                    if ext.isEmpty {
                        ext = targetType.preferredFilenameExtension ?? (targetType.conforms(to: .movie) ? "mov" : "jpg")
                    }
                    let ut = UTType(filenameExtension: ext) ?? targetType
                    let isImage = ut.conforms(to: .image)
                    var mime = ut.preferredMIMEType ?? (isImage ? "image/jpeg" : "video/quicktime")
                    var filename = url.lastPathComponent
                    if filename.isEmpty {
                        filename = "Media_\(Int(Date().timeIntervalSince1970) % 100000)_\(idx).\(ext)"
                    }

                    // 将 iPhone HEIC/HEIF 自动转为通用 JPEG，确保多模态视觉模型 100% 可读
                    if isImage && !["jpg", "jpeg", "png", "gif", "webp"].contains(ext),
                       let uiImg = UIImage(data: data),
                       let jpg = uiImg.jpegData(compressionQuality: 0.88) {
                        data = jpg
                        ext = "jpg"
                        mime = "image/jpeg"
                        let stem = (filename as NSString).deletingPathExtension
                        filename = "\(stem.isEmpty ? "IMG_\(idx)" : stem).jpg"
                    }

                    lock.lock()
                    collected.append(PickedMediaItem(data: data, filename: filename, mime: mime, isImage: isImage))
                    lock.unlock()
                } catch {
                    lock.lock()
                    if firstError == nil { firstError = "读取相册文件失败：\(error.localizedDescription)" }
                    lock.unlock()
                }
            }
        }

        group.notify(queue: .global(qos: .userInitiated)) {
            completion(collected, firstError)
        }
    }

    // MARK: UIImagePickerControllerDelegate

    func imagePickerController(_ picker: UIImagePickerController,
                               didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        let image = (info[.editedImage] ?? info[.originalImage]) as? UIImage
        picker.dismiss(animated: true)
        let callback = onCamera
        onCamera = nil
        onError = nil
        if let image { callback?(image) }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true)
        onCamera = nil
        onError = nil
    }

    // MARK: UIDocumentPickerDelegate

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let callback = onFiles
        onFiles = nil
        onError = nil
        if !urls.isEmpty { callback?(urls) }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        onFiles = nil
        onError = nil
    }
}
