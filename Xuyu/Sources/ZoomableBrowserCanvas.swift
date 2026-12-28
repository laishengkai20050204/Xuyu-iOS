import SwiftUI
import UIKit

// MARK: - 原生 UIKit 缩放与平移画布

final class BrowserZoomScrollView: UIScrollView {
    var onLayout: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}

enum BrowserDragPhase {
    case began
    case moved
    case ended
}

struct ZoomableBrowserCanvas: UIViewRepresentable {
    let image: UIImage
    let frameWidth: Int
    let frameHeight: Int
    let isKeyboardActive: Bool
    let isRemoteScrollMode: Bool
    let isDragMode: Bool
    let zoomRequestID: Int
    let requestedZoomScale: CGFloat
    let onDismissKeyboard: () -> Void
    let onTap: (_ u: CGFloat, _ v: CGFloat, _ localPoint: CGPoint) -> Void
    let onScroll: (_ u: CGFloat, _ v: CGFloat, _ dx: CGFloat, _ dy: CGFloat) -> Void
    let onDrag: (_ phase: BrowserDragPhase, _ u: CGFloat, _ v: CGFloat) -> Void
    let onDragCursor: (_ localPoint: CGPoint?) -> Void
    let onZoomChanged: (_ scale: CGFloat) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> BrowserZoomScrollView {
        let scrollView = BrowserZoomScrollView()
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 5.0
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.backgroundColor = .clear

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleToFill
        imageView.isUserInteractionEnabled = true
        scrollView.addSubview(imageView)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.cancelsTouchesInView = false
        scrollView.addGestureRecognizer(tap)

        let remotePan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleRemotePan(_:)))
        remotePan.maximumNumberOfTouches = 1
        remotePan.delegate = context.coordinator
        scrollView.addGestureRecognizer(remotePan)

        let coord = context.coordinator
        coord.scrollView = scrollView
        coord.imageView = imageView
        coord.remotePan = remotePan
        coord.lastZoomRequestID = zoomRequestID

        scrollView.onLayout = { [weak coord] in
            coord?.updateImageLayoutIfNeeded(force: false)
            coord?.centerImage()
        }

        scrollView.isScrollEnabled = false
        coord.updateImageLayoutIfNeeded(force: true)
        coord.centerImage()
        return scrollView
    }

    func updateUIView(_ scrollView: BrowserZoomScrollView, context: Context) {
        let coord = context.coordinator
        coord.parent = self
        if let imageView = coord.imageView, imageView.image !== image {
            imageView.image = image
        }
        coord.updateImageLayoutIfNeeded(force: false)
        scrollView.isScrollEnabled = scrollView.zoomScale > 1.02 && !isRemoteScrollMode && !isDragMode

        if coord.lastZoomRequestID != zoomRequestID {
            coord.lastZoomRequestID = zoomRequestID
            let clamped = min(max(requestedZoomScale, scrollView.minimumZoomScale), scrollView.maximumZoomScale)
            scrollView.setZoomScale(clamped, animated: true)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        var parent: ZoomableBrowserCanvas
        weak var scrollView: BrowserZoomScrollView?
        weak var imageView: UIImageView?
        weak var remotePan: UIPanGestureRecognizer?

        private var lastBoundsSize: CGSize = .zero
        private var lastImageSize: CGSize = .zero
        var lastZoomRequestID: Int = 0

        private var pendingDX: CGFloat = 0
        private var pendingDY: CGFloat = 0
        private var lastScrollSentAt: Date = .distantPast
        private var isDraggingPointer = false
        private var lastDragSentAt: Date = .distantPast
        private var lastDragViewportPt: CGPoint = .zero

        init(parent: ZoomableBrowserCanvas) {
            self.parent = parent
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            centerImage()
            scrollView.isScrollEnabled = scrollView.zoomScale > 1.02 && !parent.isRemoteScrollMode && !parent.isDragMode
            parent.onZoomChanged(scrollView.zoomScale)
        }

        func updateImageLayoutIfNeeded(force: Bool) {
            guard let scrollView, let imageView else { return }
            let bounds = scrollView.bounds.size
            let imgSize = parent.image.size
            guard bounds.width > 0, bounds.height > 0, imgSize.width > 0, imgSize.height > 0 else { return }

            if !force && bounds == lastBoundsSize && imgSize == lastImageSize {
                return
            }

            let prevZoom = scrollView.zoomScale
            lastBoundsSize = bounds
            lastImageSize = imgSize

            let scale = min(bounds.width / imgSize.width, bounds.height / imgSize.height)
            let fitSize = CGSize(width: imgSize.width * scale, height: imgSize.height * scale)

            scrollView.setZoomScale(1.0, animated: false)
            imageView.frame = CGRect(origin: .zero, size: fitSize)
            scrollView.contentSize = fitSize
            if prevZoom > 1.02 && !force {
                let restored = min(max(prevZoom, scrollView.minimumZoomScale), scrollView.maximumZoomScale)
                scrollView.setZoomScale(restored, animated: false)
            }
            centerImage()
            scrollView.isScrollEnabled = scrollView.zoomScale > 1.02 && !parent.isRemoteScrollMode && !parent.isDragMode
        }

        func centerImage() {
            guard let scrollView else { return }
            let bounds = scrollView.bounds.size
            let content = scrollView.contentSize
            let offsetX = max(0, (bounds.width - content.width) * 0.5)
            let offsetY = max(0, (bounds.height - content.height) * 0.5)
            scrollView.contentInset = UIEdgeInsets(top: offsetY, left: offsetX, bottom: offsetY, right: offsetX)
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === remotePan, let scrollView else { return true }
            return !parent.isKeyboardActive && (parent.isDragMode || scrollView.zoomScale <= 1.02 || parent.isRemoteScrollMode)
        }

        @objc func handleTap(_ gr: UITapGestureRecognizer) {
            guard gr.state == .ended, let scrollView, let imageView else { return }
            if parent.isKeyboardActive {
                parent.onDismissKeyboard()
                return
            }
            let pt = gr.location(in: imageView)
            guard imageView.bounds.width > 0, imageView.bounds.height > 0, imageView.bounds.contains(pt) else { return }
            let u = max(0, min(1, pt.x / imageView.bounds.width))
            let v = max(0, min(1, pt.y / imageView.bounds.height))
            let localPt = gr.location(in: scrollView)
            let viewportPt = CGPoint(x: localPt.x - scrollView.contentOffset.x, y: localPt.y - scrollView.contentOffset.y)
            parent.onTap(u, v, viewportPt)
        }

        @objc func handleRemotePan(_ gr: UIPanGestureRecognizer) {
            guard let scrollView, let imageView else { return }

            if parent.isDragMode || isDraggingPointer {
                let pt = gr.location(in: imageView)
                let u = max(0, min(1, pt.x / max(imageView.bounds.width, 1)))
                let v = max(0, min(1, pt.y / max(imageView.bounds.height, 1)))
                let localPt = gr.location(in: scrollView)
                let viewportPt = CGPoint(x: localPt.x - scrollView.contentOffset.x, y: localPt.y - scrollView.contentOffset.y)

                switch gr.state {
                case .began:
                    isDraggingPointer = true
                    lastDragSentAt = Date()
                    lastDragViewportPt = viewportPt
                    parent.onDragCursor(viewportPt)
                    parent.onDrag(.began, u, v)
                case .changed:
                    guard isDraggingPointer else { return }
                    parent.onDragCursor(viewportPt)
                    let now = Date()
                    let dist = hypot(viewportPt.x - lastDragViewportPt.x, viewportPt.y - lastDragViewportPt.y)
                    if now.timeIntervalSince(lastDragSentAt) >= 0.045 && dist >= 1.5 {
                        lastDragSentAt = now
                        lastDragViewportPt = viewportPt
                        parent.onDrag(.moved, u, v)
                    }
                case .ended, .cancelled, .failed:
                    if isDraggingPointer {
                        isDraggingPointer = false
                        parent.onDrag(.ended, u, v)
                        parent.onDragCursor(nil)
                    }
                default:
                    break
                }
                return
            }

            switch gr.state {
            case .began:
                pendingDX = 0
                pendingDY = 0
                gr.setTranslation(.zero, in: scrollView)
            case .changed:
                let step = gr.translation(in: scrollView)
                gr.setTranslation(.zero, in: scrollView)
                let shownW = max(imageView.frame.width, 1)
                let shownH = max(imageView.frame.height, 1)
                let scaleX = CGFloat(max(parent.frameWidth, 1)) / shownW
                let scaleY = CGFloat(max(parent.frameHeight, 1)) / shownH
                pendingDX += -step.x * scaleX
                pendingDY += -step.y * scaleY
                flushScroll(gr: gr, imageView: imageView, force: false)
            case .ended, .cancelled:
                flushScroll(gr: gr, imageView: imageView, force: true)
            default:
                break
            }
        }

        private func flushScroll(gr: UIPanGestureRecognizer, imageView: UIImageView, force: Bool) {
            let now = Date()
            guard force || now.timeIntervalSince(lastScrollSentAt) >= 0.08 else { return }
            let dx = pendingDX
            let dy = pendingDY
            guard abs(dx) >= 1.5 || abs(dy) >= 1.5 else { return }
            pendingDX = 0
            pendingDY = 0
            lastScrollSentAt = now
            let pt = gr.location(in: imageView)
            let u = max(0, min(1, pt.x / max(imageView.bounds.width, 1)))
            let v = max(0, min(1, pt.y / max(imageView.bounds.height, 1)))
            parent.onScroll(u, v, dx, dy)
        }
    }
}
