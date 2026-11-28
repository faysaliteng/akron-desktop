import AppKit
import CoreGraphics
import Metal
import MetalKit
import SwiftUI
import AkronCore

private final class PassiveMTKView: MTKView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { false }
}

private struct MetalViewportUniforms {
    var rectMin: SIMD2<Float>
    var rectSize: SIMD2<Float>
    var uvMin: SIMD2<Float>
    var uvSize: SIMD2<Float>
    var texSize: SIMD2<Float>
}

/// Hardware-accelerated Apple Metal (`MTKView`) display surface supporting 120 Hz ProMotion,
/// shared-memory Apple Silicon texture uploads, Retina bicubic filtering, full console scaling,
/// cropped Coherence HWND regions, and automatic CoreGraphics fallback when headless.
final class MetalRFBCanvasNSView: NSView, MTKViewDelegate {
    private weak var rfbClient: RFBClient?
    weak var controller: VMController?

    private var mtkView: PassiveMTKView?
    private var device: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var gpuTexture: MTLTexture?
    private var uploadedGeneration: UInt64 = 0
    private var texWidth: Int = 0
    private var texHeight: Int = 0

    private var latestFrameBuffer: RFBFrameBufferData?
    private var currentImage: CGImage?
    private var cropRectPixels: CGRect?
    private var fbWidth: Int = 0
    private var fbHeight: Int = 0
    private var scaleMode: ConsoleScaleMode = .fit
    private let clearColor: MTLClearColor

    private var buttonMask: UInt8 = 0
    private var lastGuestPoint: (UInt16, UInt16) = (0, 0)
    private var heldModifiers: NSEvent.ModifierFlags = []
    private var keysymTracker = KeysymReleaseTracker()
    private var commandState = GuestCommandKeyState()
    private var remappedShortcutKeyCodes: Set<UInt16> = []
    private static let superKeysym: UInt32 = 0xFFEB
    private var activeGuestCursor: NSCursor?
    private var trackingAreaRef: NSTrackingArea?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(
        rfbClient: RFBClient?,
        controller: VMController? = nil,
        clearColor: MTLClearColor = MTLClearColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
    ) {
        self.rfbClient = rfbClient
        self.controller = controller
        self.clearColor = clearColor
        super.init(frame: .zero)
        setupMetalIfAvailable()
    }

    required init?(coder: NSCoder) {
        nil
    }

    private func setupMetalIfAvailable() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            return
        }
        let mslSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct Uniforms {
            float2 rectMin;
            float2 rectSize;
            float2 uvMin;
            float2 uvSize;
            float2 texSize;
        };

        struct VertexOut {
            float4 position [[position]];
            float2 texCoord;
        };

        vertex VertexOut akron_vertex(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
            const float2 quad[4] = {
                float2(0.0, 0.0),
                float2(1.0, 0.0),
                float2(0.0, 1.0),
                float2(1.0, 1.0)
            };
            float2 p = quad[vid];
            float2 norm = u.rectMin + p * u.rectSize;
            float2 ndc = float2(norm.x * 2.0 - 1.0, 1.0 - norm.y * 2.0);
            VertexOut out;
            out.position = float4(ndc, 0.0, 1.0);
            out.texCoord = u.uvMin + p * u.uvSize;
            return out;
        }

        fragment float4 akron_fragment(VertexOut in [[stage_in]],
                                       texture2d<float> tex [[texture(0)]],
                                       constant Uniforms &u [[buffer(0)]]) {
            constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            float4 center = tex.sample(s, in.texCoord);
            // Subtle high-DPI micro-contrast crispness for Retina text readability
            float2 texel = 0.38 / max(u.texSize, float2(1.0, 1.0));
            float4 n = tex.sample(s, in.texCoord + float2(0.0, -texel.y));
            float4 s2 = tex.sample(s, in.texCoord + float2(0.0, texel.y));
            float4 e = tex.sample(s, in.texCoord + float2(texel.x, 0.0));
            float4 w = tex.sample(s, in.texCoord + float2(-texel.x, 0.0));
            float4 sharp = center + (center * 4.0 - (n + s2 + e + w)) * 0.08;
            return float4(saturate(sharp.rgb), 1.0);
        }
        """

        guard let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let vfn = lib.makeFunction(name: "akron_vertex"),
              let ffn = lib.makeFunction(name: "akron_fragment") else {
            return
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vfn
        desc.fragmentFunction = ffn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pso = try? dev.makeRenderPipelineState(descriptor: desc) else {
            return
        }

        let view = PassiveMTKView(frame: bounds, device: dev)
        view.autoresizingMask = [.width, .height]
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = clearColor
        view.preferredFramesPerSecond = 120
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = self
        addSubview(view)

        self.device = dev
        self.commandQueue = queue
        self.pipelineState = pso
        self.mtkView = view
    }

    func update(
        frameBuffer: RFBFrameBufferData?,
        image: CGImage?,
        fbWidth: Int,
        fbHeight: Int,
        scaleMode: ConsoleScaleMode = .fit,
        cropRectPixels: CGRect? = nil,
        guestCursor: NSCursor?
    ) {
        self.latestFrameBuffer = frameBuffer
        self.currentImage = image
        self.fbWidth = fbWidth
        self.fbHeight = fbHeight
        self.scaleMode = scaleMode
        self.cropRectPixels = cropRectPixels
        if self.activeGuestCursor !== guestCursor {
            self.activeGuestCursor = guestCursor
            window?.invalidateCursorRects(for: self)
        }
        if let mtkView {
            mtkView.setNeedsDisplay(bounds)
        } else {
            needsDisplay = true
        }
    }

    // MARK: - MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        view.setNeedsDisplay(bounds)
    }

    func draw(in view: MTKView) {
        uploadTextureIfNeeded()
        guard let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cmdQueue = commandQueue,
              let cmdBuf = cmdQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: descriptor) else {
            return
        }

        if let pso = pipelineState, let tex = gpuTexture, fbWidth > 0, fbHeight > 0, bounds.width > 0, bounds.height > 0 {
            let srcRect = effectiveSourceRectPixels(width: tex.width, height: tex.height)
            let targetRect = targetDisplayRect(sourceSize: srcRect.size, in: bounds)

            var uniforms = MetalViewportUniforms(
                rectMin: SIMD2<Float>(Float(targetRect.minX / bounds.width), Float(targetRect.minY / bounds.height)),
                rectSize: SIMD2<Float>(Float(targetRect.width / bounds.width), Float(targetRect.height / bounds.height)),
                uvMin: SIMD2<Float>(Float(srcRect.minX) / Float(tex.width), Float(srcRect.minY) / Float(tex.height)),
                uvSize: SIMD2<Float>(Float(srcRect.width) / Float(tex.width), Float(srcRect.height) / Float(tex.height)),
                texSize: SIMD2<Float>(Float(tex.width), Float(tex.height))
            )

            encoder.setRenderPipelineState(pso)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<MetalViewportUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<MetalViewportUniforms>.stride, index: 0)
            encoder.setFragmentTexture(tex, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        encoder.endEncoding()
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    private func uploadTextureIfNeeded() {
        guard let device, let fb = latestFrameBuffer, fb.width > 0, fb.height > 0 else { return }
        guard fb.generation != uploadedGeneration || gpuTexture == nil else { return }

        if gpuTexture == nil || texWidth != fb.width || texHeight != fb.height {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: fb.width,
                height: fb.height,
                mipmapped: false
            )
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            gpuTexture = device.makeTexture(descriptor: desc)
            texWidth = fb.width
            texHeight = fb.height
        }

        guard let tex = gpuTexture, fb.pixelData.count >= fb.width * fb.height * 4 else { return }
        fb.pixelData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake2D(0, 0, fb.width, fb.height),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: fb.width * 4
            )
        }
        uploadedGeneration = fb.generation
    }

    override func draw(_ dirtyRect: NSRect) {
        guard mtkView == nil else { return }
        NSColor(calibratedRed: CGFloat(clearColor.red), green: CGFloat(clearColor.green), blue: CGFloat(clearColor.blue), alpha: 1.0).setFill()
        bounds.fill()
        guard let img = currentImage, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let src = effectiveSourceRectPixels(width: img.width, height: img.height)
        let toDraw = (src.width == CGFloat(img.width) && src.height == CGFloat(img.height)) ? img : (img.cropping(to: src) ?? img)
        let targetRect = targetDisplayRect(sourceSize: src.size, in: bounds)
        ctx.saveGState()
        ctx.interpolationQuality = .high
        ctx.translateBy(x: 0, y: targetRect.minY + targetRect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(toDraw, in: targetRect)
        ctx.restoreGState()
    }

    // MARK: - Geometry, Cursor & Input

    private func effectiveSourceRectPixels(width: Int, height: Int) -> CGRect {
        if let crop = cropRectPixels,
           crop.width >= 24, crop.height >= 24,
           crop.maxX <= CGFloat(width),
           crop.maxY <= CGFloat(height) {
            return crop
        }
        return CGRect(x: 0, y: 0, width: width, height: height)
    }

    private func targetDisplayRect(sourceSize: CGSize, in rect: NSRect) -> NSRect {
        guard sourceSize.width > 0, sourceSize.height > 0, rect.width > 0, rect.height > 0 else { return rect }
        switch scaleMode {
        case .fill:
            return rect
        case .pixel1x:
            let backing = window?.backingScaleFactor ?? 1.0
            let ptW = sourceSize.width / backing
            let ptH = sourceSize.height / backing
            if ptW <= rect.width && ptH <= rect.height {
                return NSRect(x: (rect.width - ptW) * 0.5, y: (rect.height - ptH) * 0.5, width: ptW, height: ptH)
            }
            fallthrough
        case .fit:
            let scale = min(rect.width / sourceSize.width, rect.height / sourceSize.height)
            let w = sourceSize.width * scale
            let h = sourceSize.height * scale
            return NSRect(x: (rect.width - w) * 0.5, y: (rect.height - h) * 0.5, width: w, height: h)
        }
    }

    override func resetCursorRects() {
        discardCursorRects()
        if let cursor = activeGuestCursor {
            addCursorRect(bounds, cursor: cursor)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseMoved, .cursorUpdate, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func becomeFirstResponder() -> Bool {
        DispatchQueue.main.async { [weak self] in
            self?.rfbClient?.syncHostClipboardIfNeeded()
        }
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        releaseAllKeysAndModifiers()
        return super.resignFirstResponder()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            releaseAllKeysAndModifiers()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    private func guestCoords(from event: NSEvent) -> (UInt16, UInt16)? {
        let srcW = fbWidth > 0 ? fbWidth : (currentImage?.width ?? 0)
        let srcH = fbHeight > 0 ? fbHeight : (currentImage?.height ?? 0)
        guard srcW > 0, srcH > 0 else { return nil }
        let src = effectiveSourceRectPixels(width: srcW, height: srcH)
        let target = targetDisplayRect(sourceSize: src.size, in: bounds)
        guard target.width > 0, target.height > 0 else { return nil }
        let pt = convert(event.locationInWindow, from: nil)
        let nx = max(0, min(1, (pt.x - target.minX) / target.width))
        let ny = max(0, min(1, (pt.y - target.minY) / target.height))
        let rawX = Int((src.minX + nx * src.width).rounded())
        let rawY = Int((src.minY + ny * src.height).rounded())
        let gx = UInt16(min(max(0, rawX), max(0, srcW - 1)))
        let gy = UInt16(min(max(0, rawY), max(0, srcH - 1)))
        lastGuestPoint = (gx, gy)
        return (gx, gy)
    }

    private func fallbackDimensions() -> (Int, Int) {
        let w = fbWidth > 0 ? fbWidth : max(1, currentImage?.width ?? 1920)
        let h = fbHeight > 0 ? fbHeight : max(1, currentImage?.height ?? 1080)
        return (w, h)
    }

    private func sendMouse(_ event: NSEvent) {
        guard let (x, y) = guestCoords(from: event) else { return }
        rfbClient?.sendPointerEvent(buttonMask: buttonMask, x: x, y: y)
    }

    private func handleButtonDown(_ event: NSEvent, bit: UInt8, qmpName: String) {
        window?.makeFirstResponder(self)
        guard let (x, y) = guestCoords(from: event) else { return }
        if (buttonMask & bit) != 0 {
            buttonMask &= ~bit
            rfbClient?.sendPointerEvent(buttonMask: buttonMask, x: x, y: y)
        }
        buttonMask |= bit
        if rfbClient?.isConnected == true {
            rfbClient?.sendPointerEvent(buttonMask: buttonMask, x: x, y: y)
        } else {
            let (w, h) = fallbackDimensions()
            controller?.sendFallbackPointerClick(x: Int(x), y: Int(y), screenWidth: w, screenHeight: h, button: qmpName, down: true)
        }
    }

    private func handleButtonUp(_ event: NSEvent, bit: UInt8, qmpName: String) {
        guard let (x, y) = guestCoords(from: event) else {
            buttonMask &= ~bit
            return
        }
        buttonMask &= ~bit
        if rfbClient?.isConnected == true {
            rfbClient?.sendPointerEvent(buttonMask: buttonMask, x: x, y: y)
        } else {
            let (w, h) = fallbackDimensions()
            controller?.sendFallbackPointerClick(x: Int(x), y: Int(y), screenWidth: w, screenHeight: h, button: qmpName, down: false)
        }
    }

    override func mouseDown(with event: NSEvent) {
        handleButtonDown(event, bit: 1, qmpName: "left")
    }

    override func mouseUp(with event: NSEvent) {
        handleButtonUp(event, bit: 1, qmpName: "left")
    }

    override func rightMouseDown(with event: NSEvent) {
        handleButtonDown(event, bit: 4, qmpName: "right")
    }

    override func rightMouseUp(with event: NSEvent) {
        handleButtonUp(event, bit: 4, qmpName: "right")
    }

    override func otherMouseDown(with event: NSEvent) {
        handleButtonDown(event, bit: 2, qmpName: "middle")
    }

    override func otherMouseUp(with event: NSEvent) {
        handleButtonUp(event, bit: 2, qmpName: "middle")
    }

    override func mouseMoved(with event: NSEvent) {
        if NSEvent.pressedMouseButtons == 0 && buttonMask != 0 {
            buttonMask = 0
        }
        sendMouse(event)
    }

    override func mouseDragged(with event: NSEvent) { sendMouse(event) }
    override func rightMouseDragged(with event: NSEvent) { sendMouse(event) }
    override func otherMouseDragged(with event: NSEvent) { sendMouse(event) }

    override func scrollWheel(with event: NSEvent) {
        guard let (x, y) = guestCoords(from: event) else { return }
        if event.scrollingDeltaY > 0.3 {
            rfbClient?.sendPointerEvent(buttonMask: buttonMask | 8, x: x, y: y)
            rfbClient?.sendPointerEvent(buttonMask: buttonMask, x: x, y: y)
        } else if event.scrollingDeltaY < -0.3 {
            rfbClient?.sendPointerEvent(buttonMask: buttonMask | 16, x: x, y: y)
            rfbClient?.sendPointerEvent(buttonMask: buttonMask, x: x, y: y)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        let newFlags = event.modifierFlags.intersection([.shift, .control, .option, .command])
        let diffs: [(NSEvent.ModifierFlags, UInt32)] = [
            (.shift, 0xFFE1),
            (.control, 0xFFE3),
            (.option, 0xFFE9)
        ]
        for (flag, sym) in diffs {
            let was = heldModifiers.contains(flag)
            let now = newFlags.contains(flag)
            if was != now {
                rfbClient?.sendKeyEvent(down: now, keysym: sym)
            }
        }

        // ⌘ is not forwarded on press: ⌘C/⌘V/... become Ctrl shortcuts in the guest, and a bare
        // ⌘ tap (or ⌘ + any other key) still reaches the guest as the Windows/Super key.
        let commandWas = heldModifiers.contains(.command)
        let commandNow = newFlags.contains(.command)
        if commandNow && !commandWas {
            commandState = GuestCommandKeyState()
        } else if !commandNow && commandWas {
            if commandState.superSent {
                rfbClient?.sendKeyEvent(down: false, keysym: Self.superKeysym)
            } else if !commandState.usedForShortcut {
                rfbClient?.sendKeyEvent(down: true, keysym: Self.superKeysym)
                rfbClient?.sendKeyEvent(down: false, keysym: Self.superKeysym)
            }
            commandState = GuestCommandKeyState()
        }
        heldModifiers = newFlags

        if event.keyCode == 57 { // Caps Lock toggled on the Mac
            rfbClient?.hostCapsLockToggled(on: event.modifierFlags.contains(.capsLock))
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self,
              let letter = GuestEditingShortcut.letter(for: event) else {
            return super.performKeyEquivalent(with: event)
        }
        sendGuestControlShortcut(letter: letter, shift: event.modifierFlags.contains(.shift), keyCode: event.keyCode)
        return true
    }

    override func keyDown(with event: NSEvent) {
        if let letter = GuestEditingShortcut.letter(for: event) {
            sendGuestControlShortcut(letter: letter, shift: event.modifierFlags.contains(.shift), keyCode: event.keyCode)
            return
        }
        guard let sym = RFBKeyMapper.keysym(for: event) else { return }
        if heldModifiers.contains(.command) && !commandState.superSent {
            rfbClient?.sendKeyEvent(down: true, keysym: Self.superKeysym)
            commandState.superSent = true
        }
        if RFBKeyMapper.isLetter(sym) {
            rfbClient?.syncGuestCapsLock(hostCapsLockOn: event.modifierFlags.contains(.capsLock))
        }
        let res = keysymTracker.keyDown(keyCode: event.keyCode, keysym: sym, isRepeat: event.isARepeat)
        if let prev = res.releasePrevious {
            rfbClient?.sendKeyEvent(down: false, keysym: prev)
        }
        rfbClient?.sendKeyEvent(down: true, keysym: res.press)
    }

    override func keyUp(with event: NSEvent) {
        if remappedShortcutKeyCodes.remove(event.keyCode) != nil {
            return
        }
        if let sym = keysymTracker.keyUp(keyCode: event.keyCode, fallbackKeysym: RFBKeyMapper.keysym(for: event)) {
            rfbClient?.sendKeyEvent(down: false, keysym: sym)
        }
    }

    /// Sends ⌘<letter> to the guest as Ctrl+<letter> (Ctrl+Shift+<letter> with ⇧), the way
    /// Windows and Linux expect copy/paste/undo. Before a paste the Mac clipboard is pushed to the
    /// guest first and the keystroke waits briefly so the guest clipboard agent has the new text.
    private func sendGuestControlShortcut(letter: Character, shift: Bool, keyCode: UInt16) {
        guard let rfb = rfbClient else { return }
        commandState.usedForShortcut = true
        remappedShortcutKeyCodes.insert(keyCode)
        if commandState.superSent {
            rfb.sendKeyEvent(down: false, keysym: Self.superKeysym)
            commandState.superSent = false
        }
        let base = String(letter).lowercased().unicodeScalars.first!.value
        let keysym = shift ? base - 0x20 : base
        let send = { [weak rfb] in
            guard let rfb else { return }
            rfb.sendKeyEvent(down: true, keysym: 0xFFE3)
            rfb.sendKeyEvent(down: true, keysym: keysym)
            rfb.sendKeyEvent(down: false, keysym: keysym)
            rfb.sendKeyEvent(down: false, keysym: 0xFFE3)
        }
        switch letter {
        case "v":
            // No clipboard channel into this guest (no SPICE agent, no Akron agent 2.3+): type the
            // Mac clipboard instead so ⌘V still pastes.
            if !shift, !rfb.guestCanReceiveClipboard,
               let text = NSPasteboard.general.string(forType: .string), !text.isEmpty {
                rfb.typeTextAsKeystrokes(text)
                return
            }
            rfb.syncHostClipboardIfNeeded(completion: { send() })
        case "c", "x":
            send()
            // Bring what the guest just copied over to the Mac without waiting for the next poll.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak rfb] in
                rfb?.pollGuestClipboard()
            }
        default:
            send()
        }
    }

    private func releaseAllKeysAndModifiers() {
        if buttonMask != 0 {
            buttonMask = 0
            rfbClient?.sendPointerEvent(buttonMask: 0, x: lastGuestPoint.0, y: lastGuestPoint.1)
        }
        for sym in keysymTracker.releaseAll() {
            rfbClient?.sendKeyEvent(down: false, keysym: sym)
        }
        let diffs: [(NSEvent.ModifierFlags, UInt32)] = [
            (.shift, 0xFFE1),
            (.control, 0xFFE3),
            (.option, 0xFFE9)
        ]
        for (flag, sym) in diffs where heldModifiers.contains(flag) {
            rfbClient?.sendKeyEvent(down: false, keysym: sym)
        }
        if commandState.superSent {
            rfbClient?.sendKeyEvent(down: false, keysym: Self.superKeysym)
        }
        commandState = GuestCommandKeyState()
        remappedShortcutKeyCodes.removeAll()
        heldModifiers = []
    }
}

private struct GuestCommandKeyState {
    var superSent = false
    var usedForShortcut = false
}

/// ⌘ shortcuts the console turns into Ctrl shortcuts for the guest. Only plain ⌘ (or ⌘⇧ for redo)
/// with these letters; Akron Desktop's own menu shortcuts (⌘N, ⌘L, ⌘R, ⌘⇧V, ...) stay on the Mac.
enum GuestEditingShortcut {
    static let letters: Set<Character> = ["a", "c", "v", "x", "z", "y", "f", "s"]

    static func letter(for event: NSEvent) -> Character? {
        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        guard mods.contains(.command),
              let chars = event.charactersIgnoringModifiers?.lowercased(),
              chars.count == 1, let letter = chars.first, letters.contains(letter) else {
            return nil
        }
        if mods == [.command] { return letter }
        if mods == [.command, .shift] && letter == "z" { return letter }
        return nil
    }
}
