import Cocoa
import OpenGL.GL3
import QuartzCore

final class MpvOpenGLLayer: CAOpenGLLayer {
    weak var engine: MpvEngine?
    private let redrawLock = NSLock()
    private var redrawPending = false
    private var pendingMpvFrame = false

    override init() {
        super.init()
        isAsynchronous = false // draw only when mpv has a new frame
        isOpaque = true
        needsDisplayOnBoundsChange = true
        if let p3 = CGColorSpace(name: CGColorSpace.displayP3) {
            colorspace = p3
        }
    }

    override init(layer: Any) {
        super.init(layer: layer)
        if let other = layer as? MpvOpenGLLayer {
            self.engine = other.engine
        }
        isAsynchronous = false // draw only when mpv has a new frame
        isOpaque = true
        needsDisplayOnBoundsChange = true
        if let p3 = CGColorSpace(name: CGColorSpace.displayP3) {
            colorspace = p3
        }
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj {
        let attrs: [CGLPixelFormatAttribute] = [
            kCGLPFADoubleBuffer,
            kCGLPFAAccelerated,
            kCGLPFAAllowOfflineRenderers,
            kCGLPFAColorSize, CGLPixelFormatAttribute(32),
            kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue),
            CGLPixelFormatAttribute(0)
        ]
        var pix: CGLPixelFormatObj?
        var num: GLint = 0
        let err = CGLChoosePixelFormat(attrs, &pix, &num)
        if err == kCGLNoError, let pix {
            return pix
        }
        return super.copyCGLPixelFormat(forDisplayMask: mask)
    }

    override func copyCGLContext(forPixelFormat pixelFormat: CGLPixelFormatObj) -> CGLContextObj {
        let ctx = super.copyCGLContext(forPixelFormat: pixelFormat)
        CGLSetCurrentContext(ctx)
        _ = engine?.attachRenderContext { [weak self] in
            self?.scheduleRedraw()
        }
        return ctx
    }

    override func canDraw(inCGLContext ctx: CGLContextObj, pixelFormat pf: CGLPixelFormatObj, forLayerTime t: CFTimeInterval, displayTime ts: UnsafePointer<CVTimeStamp>?) -> Bool {
        return true
    }

    override func draw(inCGLContext ctx: CGLContextObj, pixelFormat pf: CGLPixelFormatObj, forLayerTime t: CFTimeInterval, displayTime ts: UnsafePointer<CVTimeStamp>?) {
        CGLSetCurrentContext(ctx)
        let scale = max(1.0, contentsScale)
        let w = Int32((bounds.width * scale).rounded())
        let h = Int32((bounds.height * scale).rounded())
        if let engine {
            redrawLock.lock()
            let hadPending = pendingMpvFrame
            pendingMpvFrame = false
            redrawLock.unlock()
            let shouldReportSwap = hadPending || engine.checkNeedsFrameUpdate()
            engine.renderFrame(width: w, height: h, reportSwap: shouldReportSwap)
        } else {
            movistx_clear_black()
        }
    }

    override func releaseCGLContext(_ ctx: CGLContextObj) {
        CGLSetCurrentContext(ctx)
        engine?.detachRenderContext()
        super.releaseCGLContext(ctx)
    }

    func scheduleRedraw() {
        redrawLock.lock()
        if redrawPending {
            redrawLock.unlock()
            return
        }
        redrawPending = true
        redrawLock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.redrawLock.lock()
            self.redrawPending = false
            self.redrawLock.unlock()
            if self.engine?.checkNeedsFrameUpdate() == true {
                self.redrawLock.lock()
                self.pendingMpvFrame = true
                self.redrawLock.unlock()
                self.setNeedsDisplay()
            }
        }
    }
}

protocol VideoLayerViewDelegate: AnyObject {
    func videoViewDidSingleClick()
    func videoViewDidDoubleClick()
    func videoViewDidReceiveMedia(_ target: String)
    func videoViewDidReceiveSubtitle(_ path: String)
    func videoViewMouseMoved()
    func videoViewDidScrollVolume(delta: Double)
}

final class VideoLayerView: NSView {
    weak var interactionDelegate: VideoLayerViewDelegate?
    let glLayer = MpvOpenGLLayer()

    private var trackingArea: NSTrackingArea?
    private var clickWorkItem: DispatchWorkItem?
    private var dragStartWindowOrigin: NSPoint = .zero
    private var dragStartMouseLocation: NSPoint = .zero
    private var isWindowDragging = false

    private static let subtitleExtensions: Set<String> = ["srt", "ass", "ssa", "vtt", "sub", "smi", "idx"]

    init(engine: MpvEngine) {
        super.init(frame: .zero)
        glLayer.engine = engine
        wantsLayer = true
        layer = glLayer
        layerContentsRedrawPolicy = .duringViewResize
        registerForDraggedTypes([.fileURL, .URL, .string])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateBackingScale()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateBackingScale()
    }

    private func updateBackingScale() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        glLayer.contentsScale = scale
        glLayer.setNeedsDisplay()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        interactionDelegate?.videoViewMouseMoved()
    }

    override func mouseDown(with event: NSEvent) {
        dragStartMouseLocation = NSEvent.mouseLocation
        dragStartWindowOrigin = window?.frame.origin ?? .zero
        isWindowDragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        let cur = NSEvent.mouseLocation
        let dx = cur.x - dragStartMouseLocation.x
        let dy = cur.y - dragStartMouseLocation.y
        if !isWindowDragging && hypot(dx, dy) >= 5 {
            isWindowDragging = true
        }
        if isWindowDragging {
            window.setFrameOrigin(NSPoint(x: dragStartWindowOrigin.x + dx, y: dragStartWindowOrigin.y + dy))
        }
    }

    override func mouseUp(with event: NSEvent) {
        if isWindowDragging {
            isWindowDragging = false
            return
        }
        if event.clickCount == 2 {
            clickWorkItem?.cancel()
            clickWorkItem = nil
            interactionDelegate?.videoViewDidDoubleClick()
        } else if event.clickCount == 1 {
            clickWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.interactionDelegate?.videoViewDidSingleClick()
            }
            clickWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: item)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaY) > 1.5 {
            let step = event.scrollingDeltaY > 0 ? 3.0 : -3.0
            interactionDelegate?.videoViewDidScrollVolume(delta: step)
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let pb = sender.draggingPasteboard
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: nil) as? [URL], let first = urls.first {
            if first.isFileURL {
                let ext = first.pathExtension.lowercased()
                if Self.subtitleExtensions.contains(ext) {
                    interactionDelegate?.videoViewDidReceiveSubtitle(first.path)
                } else {
                    interactionDelegate?.videoViewDidReceiveMedia(first.path)
                }
                return true
            } else {
                interactionDelegate?.videoViewDidReceiveMedia(first.absoluteString)
                return true
            }
        }
        if let str = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty {
            interactionDelegate?.videoViewDidReceiveMedia(str)
            return true
        }
        return false
    }
}
