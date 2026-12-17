// Native macOS recording island (NSPanel) inside dictait-helper.
// Replaces the always-resident transparent Electron HUD BrowserWindow so idle Dictait uses
// zero Chromium renderer/GPU processes when the main window is closed.
import AppKit
import QuartzCore

private let kHudWidths: [String: CGFloat] = [
    "recording": 360, "microphone": 340, "transcribing": 340, "cleaning": 340,
    "preparing": 320, "done": 340, "copied": 380, "cancelled": 220,
    "empty": 320, "failed": 380, "info": 300
]
private let kHudRow: CGFloat = 40
private let kHudLine: CGFloat = 22
private let kHudRadius: CGFloat = 18
private let kHudCanvasW: CGFloat = 520
private let kHudCanvasH: CGFloat = 180
private let kHoldToTalkMs: Double = 1200

private let kStatusGlyphs: [String: [String]] = [
    "done": [".....", "....#", "...#.", "#.#..", ".#..."],
    "copied": ["####.", "#..#.", "#.###", "###.#", "..###"],
    "cancelled": ["#...#", ".#.#.", "..#..", ".#.#.", "#...#"],
    "empty": [".....", ".....", "#####", ".....", "....."],
    "failed": ["..#..", "..#..", "..#..", ".....", "..#.."],
    "microphone": [".###.", ".###.", ".###.", "#.#.#", "..#.."],
    "info": ["..#..", ".....", "..#..", "..#..", "..#.."]
]

private final class NonActivatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct LevelSample {
    let time: CFTimeInterval
    let level: Float
}

private final class NativeHudView: NSView {
    var visible = false
    var kind = "info"
    var title = ""
    var detail = ""
    var startedAt: Double?
    var hasNotch = false
    var notchWidth: CGFloat = 0
    var notchHeight: CGFloat = 0
    var live = ""
    var note = ""
    var holding = false
    var holdStartedAt: Double?
    var editing = false
    var translating = false
    var micQuiet = false
    var microphone = ""
    var shortcut = "⌃ Space"
    var destApp = ""
    var destAppName = ""
    var destEditable: Bool?
    var destIcon: NSImage?
    var hintUntil: CFTimeInterval = 0
    var kindChangedAt: CFTimeInterval = 0
    var samples: [LevelSample] = []
    private var shown = [Float](repeating: 0, count: 60)

    // Current animated geometry
    var curWidth: CGFloat = 180
    var curHeight: CGFloat = 0
    var curAlpha: CGFloat = 0

    override var isFlipped: Bool { true }

    func targetGeometry() -> (width: CGFloat, height: CGFloat, top: CGFloat, alpha: CGFloat) {
        let top = hasNotch ? notchHeight : 0
        let recording = kind == "recording"
        let hasDetail = !recording && !detail.isEmpty
        let content = kHudRow + ((recording || hasDetail) ? kHudLine : 0) + (hasDetail && detail.count > 46 ? 14 : 0)
        if visible {
            let baseW = kHudWidths[kind] ?? 300
            let w = max(baseW, notchWidth + 120)
            return (w, top + content, top, 1)
        }
        return (hasNotch ? max(120, notchWidth) : 120, hasNotch ? top : 0, top, 0)
    }

    func resetLevels() {
        samples.removeAll(keepingCapacity: true)
        for i in 0..<shown.count { shown[i] = 0 }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard curAlpha > 0.01, curHeight > 1, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let now = CACurrentMediaTime()
        let w = curWidth
        let h = curHeight
        let x = (bounds.width - w) * 0.5
        let y: CGFloat = 0
        let r = min(visible ? kHudRadius : 10, h * 0.5, w * 0.5)
        let top = hasNotch ? notchHeight : 0

        ctx.saveGState()
        ctx.setAlpha(curAlpha)

        // Pill body (flat top, rounded bottom corners)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: x, y: y))
        path.addLine(to: CGPoint(x: x + w, y: y))
        path.addLine(to: CGPoint(x: x + w, y: y + h - r))
        path.addArc(tangent1End: CGPoint(x: x + w, y: y + h), tangent2End: CGPoint(x: x + w - r, y: y + h), radius: r)
        path.addLine(to: CGPoint(x: x + r, y: y + h))
        path.addArc(tangent1End: CGPoint(x: x, y: y + h), tangent2End: CGPoint(x: x, y: y + h - r), radius: r)
        path.closeSubpath()

        ctx.saveGState()
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.setShadow(offset: CGSize(width: 0, height: 10), blur: 20, color: NSColor(white: 0, alpha: 0.45).cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()

        // Inverse corner flares on notched screens
        if hasNotch && h > 10 {
            let f: CGFloat = 10
            ctx.setFillColor(NSColor.black.cgColor)
            let leftFlare = CGMutablePath()
            leftFlare.move(to: CGPoint(x: x, y: 0))
            leftFlare.addLine(to: CGPoint(x: x - f, y: 0))
            leftFlare.addArc(center: CGPoint(x: x - f, y: f), radius: f, startAngle: -.pi / 2, endAngle: 0, clockwise: false)
            leftFlare.closeSubpath()
            ctx.addPath(leftFlare)
            ctx.fillPath()

            let rightFlare = CGMutablePath()
            rightFlare.move(to: CGPoint(x: x + w, y: 0))
            rightFlare.addLine(to: CGPoint(x: x + w + f, y: 0))
            rightFlare.addArc(center: CGPoint(x: x + w + f, y: f), radius: f, startAngle: -.pi / 2, endAngle: -.pi, clockwise: true)
            rightFlare.closeSubpath()
            ctx.addPath(rightFlare)
            ctx.fillPath()
        }

        // Hairline rim
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        ctx.setStrokeColor(NSColor(white: 1, alpha: 0.10).cgColor)
        ctx.setLineWidth(1)
        ctx.addPath(path)
        ctx.strokePath()

        let contentAlpha = max(0, min(1, (curAlpha - 0.15) / 0.85))
        if contentAlpha > 0.02 {
            ctx.setAlpha(curAlpha * contentAlpha)
            let rect = CGRect(x: x, y: top, width: w, height: h - top)
            if kind == "recording" {
                drawRecording(ctx: ctx, rect: rect, now: now)
            } else {
                drawStatus(ctx: ctx, rect: rect, now: now)
            }
            if kind == "done" {
                let dt = now - kindChangedAt - 0.1
                if dt >= 0 && dt < 0.9 {
                    let p = CGFloat(dt / 0.9)
                    let px = x + 18
                    let pw = w - 36
                    let endX = px + pw * p
                    ctx.setFillColor(NSColor(white: 1, alpha: 0.45 * (1 - p)).cgColor)
                    var dotX = px
                    while dotX < endX {
                        ctx.fillEllipse(in: CGRect(x: dotX, y: y + h - 4.5, width: 1.6, height: 1.6))
                        dotX += 4
                    }
                }
            }
        }
        ctx.restoreGState()
        ctx.restoreGState()
    }

    private func drawRecording(ctx: CGContext, rect: CGRect, now: CFTimeInterval) {
        let padX: CGFloat = 18
        let rowY = rect.minY
        let centerY = rowY + kHudRow * 0.5

        // Microphone SF Symbol
        let micColor = NSColor(white: 1, alpha: editing ? 0.55 : 0.9)
        if let sym = NSImage(systemSymbolName: "mic", accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold).applying(.init(paletteColors: [micColor]))
            if let tinted = sym.withSymbolConfiguration(cfg) {
                tinted.draw(in: CGRect(x: rect.minX + padX, y: centerY - 7, width: 14, height: 14))
            }
        }

        // Elapsed timer
        let nowEpoch = Date().timeIntervalSince1970 * 1000
        let elapsed = startedAt.map { max(0, (nowEpoch - $0) / 1000.0) } ?? 0
        let mins = Int(elapsed) / 60
        let secs = Int(elapsed) % 60
        let timeStr = String(format: "%d:%02d", mins, secs)
        let timeColor = elapsed >= 1770 ? NSColor(red: 0.96, green: 0.71, blue: 0.27, alpha: 1) : NSColor(white: 1, alpha: 0.7)
        let timeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: timeColor
        ]
        let timeSize = (timeStr as NSString).size(withAttributes: timeAttrs)
        (timeStr as NSString).draw(at: CGPoint(x: rect.maxX - padX - timeSize.width, y: centerY - timeSize.height * 0.5), withAttributes: timeAttrs)

        // Dot-matrix waveform (quantized alpha buckets to minimize CGPath fills)
        let waveX = rect.minX + padX + 25
        let waveW = max(80, rect.maxX - padX - 46 - waveX)
        let pitch: CGFloat = 4
        let rows = 7
        let cols = min(shown.count, Int(waveW / pitch))
        let topY = centerY - CGFloat(rows - 1) * pitch * 0.5
        let speed: Double = Double(pitch) / 0.046
        let buckets = 10
        let paths = (0..<buckets).map { _ in CGMutablePath() }
        var sampleIdx = samples.count - 1
        for c in stride(from: cols - 1, through: 0, by: -1) {
            let cx = CGFloat(c) * pitch + pitch * 0.5
            let at = now - Double(waveW - cx) / speed
            while sampleIdx > 0 && samples[sampleIdx].time > at { sampleIdx -= 1 }
            let lvl: Float = (sampleIdx >= 0 && abs(samples[sampleIdx].time - at) < 0.14) ? samples[sampleIdx].level : 0
            let target = min(Float(1), powf(lvl, 0.9) * 1.25)
            shown[c] += (target - shown[c]) * 0.35
            let reach = CGFloat(shown[c]) * CGFloat(rows) * 0.5
            let fade = min(CGFloat(1), 0.12 + (CGFloat(c) / CGFloat(max(1, cols))) * 1.25)
            for r in 0..<rows {
                let dist = abs(CGFloat(r) - CGFloat(rows - 1) * 0.5)
                let lit = dist <= reach - 0.15
                let breath: CGFloat = dist == 0 ? 0.32 + 0.14 * CGFloat(sin(now / 0.38 - Double(c) / 5.0)) : 0
                let alpha = lit ? fade * (1 - dist * 0.1) : max(breath * fade, 0.09)
                let b = max(0, min(buckets - 1, Int(alpha * CGFloat(buckets - 1) + 0.5)))
                let rad: CGFloat = lit ? 1.45 : 1.3
                let cy = topY + CGFloat(r) * pitch
                paths[b].addEllipse(in: CGRect(x: waveX + cx - rad, y: cy - rad, width: rad * 2, height: rad * 2))
            }
        }
        for b in 0..<buckets where !paths[b].isEmpty {
            let a = max(0.08, CGFloat(b) / CGFloat(buckets - 1))
            ctx.setFillColor(NSColor(white: 1, alpha: a).cgColor)
            ctx.addPath(paths[b])
            ctx.fillPath()
        }

        // Subline
        let lineY = rowY + kHudRow - 4
        let early = now < hintUntil
        var text = ""
        var textColor = NSColor(white: 1, alpha: 0.55)
        var showDest = true
        var rightAlign = false
        var leftOffset: CGFloat = 0

        if holding {
            text = "Release \(shortcut) to finish"
            textColor = NSColor(white: 1, alpha: 0.82)
        } else if let hs = holdStartedAt {
            let progress = max(0, min(1, (nowEpoch - hs) / kHoldToTalkMs))
            let barRect = CGRect(x: rect.minX + padX, y: lineY + 6, width: 26, height: 2)
            ctx.setFillColor(NSColor(white: 1, alpha: 0.16).cgColor)
            ctx.fill(barRect)
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fill(CGRect(x: barRect.minX, y: barRect.minY, width: barRect.width * CGFloat(progress), height: 2))
            leftOffset = 32
            text = "Keep holding to talk"
            textColor = NSColor(white: 1, alpha: 0.82)
        } else if micQuiet {
            text = "Can’t hear you · \(microphone.isEmpty ? "check your microphone" : microphone)"
            textColor = NSColor(red: 0.96, green: 0.71, blue: 0.27, alpha: 1)
        } else if !live.isEmpty {
            text = String(live.suffix(120))
            textColor = NSColor(white: 1, alpha: 0.85)
            showDest = false
            rightAlign = true
        } else if translating {
            text = "Translating to English · \(shortcut) to finish"
            textColor = NSColor(white: 1, alpha: 0.82)
        } else if editing && early {
            text = "Editing selection · \(shortcut) to finish"
            textColor = NSColor(white: 1, alpha: 0.82)
        } else if early && !note.isEmpty {
            text = note
        } else if early {
            text = "\(shortcut) finish · esc cancel"
        } else {
            text = destAppName.isEmpty ? "Your focused text field" : (destEditable == false ? "No text box in \(destAppName)" : destAppName)
            if destEditable == false { textColor = NSColor(red: 0.96, green: 0.71, blue: 0.27, alpha: 1) }
            showDest = false
        }

        let destWidth: CGFloat = (showDest && !destAppName.isEmpty) ? min(130, CGFloat(destAppName.count) * 6.5 + 22) : 0
        let availW = rect.width - padX * 2 - leftOffset - (destWidth > 0 ? destWidth + 8 : 0)
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = rightAlign ? .byTruncatingHead : .byTruncatingTail
        para.alignment = rightAlign ? .right : .left
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .regular),
            .foregroundColor: textColor,
            .paragraphStyle: para
        ]
        (text as NSString).draw(in: CGRect(x: rect.minX + padX + leftOffset, y: lineY, width: max(20, availW), height: 16), withAttributes: subAttrs)

        if showDest && !destAppName.isEmpty {
            drawCompactDest(rect: rect, padX: padX, y: lineY, maxW: destWidth)
        }
    }

    private func drawStatus(ctx: CGContext, rect: CGRect, now: CFTimeInterval) {
        let padX: CGFloat = 18
        let centerY = rect.minY + kHudRow * 0.5
        let processing = (kind == "transcribing" || kind == "cleaning" || kind == "preparing")
        if processing {
            // 7x5 scanning dot matrix
            let gx = rect.minX + padX
            let gy = centerY - 6
            for x in 0..<7 {
                for y in 0..<5 {
                    let phase = fmod(now - Double(x) * 0.09 - Double(abs(y - 2)) * 0.045 + 10, 1.1) / 1.1
                    let alpha: CGFloat
                    if phase < 0.3 { alpha = 0.1 + 0.9 * CGFloat(phase / 0.3) }
                    else if phase < 0.6 { alpha = 1.0 - 0.9 * CGFloat((phase - 0.3) / 0.3) }
                    else { alpha = 0.1 }
                    ctx.setFillColor(NSColor(white: 1, alpha: alpha).cgColor)
                    ctx.fillEllipse(in: CGRect(x: gx + CGFloat(x) * 3, y: gy + CGFloat(y) * 3, width: 2.1, height: 2.1))
                }
            }
        } else {
            let pattern = kStatusGlyphs[kind] ?? kStatusGlyphs["info"]!
            let gx = rect.minX + padX + 3
            let gy = centerY - 6
            let litAlphaBase: CGFloat = kind == "cancelled" ? 0.6 : 1.0
            for (y, row) in pattern.enumerated() {
                for (x, ch) in row.enumerated() {
                    let lit = ch == "#"
                    ctx.setFillColor(NSColor(white: 1, alpha: lit ? litAlphaBase : 0.10).cgColor)
                    let d: CGFloat = lit ? 2.5 : 2.1
                    ctx.fillEllipse(in: CGRect(x: gx + CGFloat(x) * 3, y: gy + CGFloat(y) * 3, width: d, height: d))
                }
            }
        }

        let titleX = rect.minX + padX + 34
        let destW: CGFloat = (processing && !destAppName.isEmpty) ? 110 : 0
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor(white: 1, alpha: processing ? 0.82 : 0.96),
            .paragraphStyle: para
        ]
        let tSize = (title as NSString).size(withAttributes: titleAttrs)
        (title as NSString).draw(in: CGRect(x: titleX, y: centerY - tSize.height * 0.5, width: max(40, rect.maxX - padX - titleX - destW), height: tSize.height + 2), withAttributes: titleAttrs)

        if processing && !destAppName.isEmpty {
            drawCompactDest(rect: rect, padX: padX, y: centerY - 7, maxW: destW)
        }

        if !detail.isEmpty {
            let dPara = NSMutableParagraphStyle()
            dPara.lineBreakMode = .byTruncatingTail
            let dAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
                .foregroundColor: NSColor(white: 1, alpha: 0.5),
                .paragraphStyle: dPara
            ]
            (detail as NSString).draw(in: CGRect(x: titleX, y: rect.minY + kHudRow - 6, width: max(40, rect.maxX - padX - titleX), height: 32), withAttributes: dAttrs)
        }
    }

    private func drawCompactDest(rect: CGRect, padX: CGFloat, y: CGFloat, maxW: CGFloat) {
        let color = destEditable == false ? NSColor(red: 0.96, green: 0.71, blue: 0.27, alpha: 0.9) : NSColor(white: 1, alpha: 0.45)
        let label = destEditable == false ? "No text box" : destAppName
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        para.alignment = .right
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .regular),
            .foregroundColor: color,
            .paragraphStyle: para
        ]
        let measured = min(maxW - 18, (label as NSString).size(withAttributes: attrs).width + 2)
        let textX = rect.maxX - padX - measured
        (label as NSString).draw(in: CGRect(x: textX, y: y, width: measured, height: 15), withAttributes: attrs)
        if let icon = destIcon {
            icon.draw(in: CGRect(x: textX - 16, y: y + 1, width: 12, height: 12))
        }
    }
}

final class NativeHUD {
    static let shared = NativeHUD()
    private var panel: NonActivatingPanel?
    private let view = NativeHudView(frame: NSRect(x: 0, y: 0, width: kHudCanvasW, height: kHudCanvasH))
    private var timer: Timer?
    private var lastDisplayFrame: NSRect = .zero
    private var iconCache: [String: NSImage] = [:]

    private init() {
        view.wantsLayer = true
    }

    private func ensurePanel() -> NonActivatingPanel {
        if let panel { return panel }
        let p = NonActivatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: kHudCanvasW, height: kHudCanvasH),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.level = .screenSaver
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        p.contentView = view
        panel = p
        return p
    }

    func pushLevel(_ level: Float) {
        let now = CACurrentMediaTime()
        if Thread.isMainThread {
            appendLevel(level, now: now)
        } else {
            DispatchQueue.main.async { [weak self] in self?.appendLevel(level, now: now) }
        }
    }

    private func appendLevel(_ level: Float, now: CFTimeInterval) {
        view.samples.append(LevelSample(time: now, level: level))
        if view.samples.count > 240 {
            view.samples.removeFirst(view.samples.count - 240)
        }
    }

    func update(_ request: [String: Any]) {
        guard let state = request["state"] as? [String: Any] else { return }
        let wasVisible = view.visible
        let prevKind = view.kind
        let prevStarted = view.startedAt

        view.visible = (state["visible"] as? Bool) ?? false
        view.kind = (state["kind"] as? String) ?? "info"
        view.title = (state["title"] as? String) ?? ""
        view.detail = (state["detail"] as? String) ?? ""
        view.startedAt = state["startedAt"] as? Double
        view.live = (state["live"] as? String) ?? ""
        view.note = (state["note"] as? String) ?? ""
        view.holding = (state["holding"] as? Bool) ?? false
        view.holdStartedAt = state["holdStartedAt"] as? Double
        view.editing = (state["editing"] as? Bool) ?? false
        view.translating = (state["translating"] as? Bool) ?? false
        view.micQuiet = (state["micQuiet"] as? Bool) ?? false
        view.microphone = (state["microphone"] as? String) ?? ""
        view.shortcut = (state["shortcut"] as? String) ?? "⌃ Space"

        if let screen = state["screen"] as? [String: Any] {
            view.hasNotch = (screen["hasNotch"] as? Bool) ?? false
            view.notchWidth = CGFloat((screen["notchWidth"] as? Double) ?? 0)
            view.notchHeight = CGFloat((screen["notchHeight"] as? Double) ?? 0)
        }

        if let dest = state["destination"] as? [String: Any] {
            let prevApp = view.destApp
            view.destApp = (dest["app"] as? String) ?? ""
            view.destAppName = (dest["appName"] as? String) ?? ""
            view.destEditable = dest["editable"] as? Bool
            if let iconStr = dest["icon"] as? String, !iconStr.isEmpty {
                if let cached = iconCache[view.destApp] {
                    view.destIcon = cached
                } else if let comma = iconStr.firstIndex(of: ","),
                          let data = Data(base64Encoded: String(iconStr[iconStr.index(after: comma)...])),
                          let img = NSImage(data: data) {
                    if !view.destApp.isEmpty {
                        if iconCache.count >= 64, let oldest = iconCache.keys.first { iconCache.removeValue(forKey: oldest) }
                        iconCache[view.destApp] = img
                    }
                    view.destIcon = img
                }
            } else if view.destApp != prevApp {
                view.destIcon = iconCache[view.destApp]
            } else if view.destAppName.isEmpty {
                view.destIcon = nil
            }
        } else {
            view.destApp = ""
            view.destAppName = ""
            view.destEditable = nil
            view.destIcon = nil
        }

        let now = CACurrentMediaTime()
        if view.kind != prevKind || (view.kind == "recording" && view.startedAt != prevStarted) {
            view.kindChangedAt = now
            if view.kind == "recording" {
                view.hintUntil = now + 4.0
                if prevKind != "recording" || view.startedAt != prevStarted {
                    view.resetLevels()
                }
            }
        }

        let p = ensurePanel()
        if view.visible {
            position(p, request: request)
            if !wasVisible {
                let collapsed = (w: view.hasNotch ? max(120, view.notchWidth) : 120, h: view.hasNotch ? view.notchHeight : 0)
                view.curWidth = collapsed.w
                view.curHeight = collapsed.h
                view.curAlpha = 0
                p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
                p.orderFrontRegardless()
            } else if !p.isVisible {
                p.orderFrontRegardless()
            }
            startTimer()
            view.needsDisplay = true
        } else if wasVisible {
            startTimer()
        } else {
            p.orderOut(nil)
            stopTimer()
        }
    }

    func hide() {
        view.visible = false
        if panel?.isVisible == true {
            startTimer()
        } else {
            stopTimer()
        }
    }

    func reapplyWorkspacePolicy() {
        guard let p = panel else { return }
        p.collectionBehavior = [.ignoresCycle, .stationary]
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        p.level = .screenSaver
    }

    private func position(_ p: NSPanel, request: [String: Any]) {
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let screenFrame: NSRect
        if let dx = request["displayX"] as? Double, let dy = request["displayY"] as? Double,
           let dw = request["displayW"] as? Double, let dh = request["displayH"] as? Double, dw > 0, dh > 0 {
            screenFrame = NSRect(x: dx, y: primaryH - (dy + dh), width: dw, height: dh)
        } else {
            let mouse = NSEvent.mouseLocation
            screenFrame = (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens.first)?.frame ?? .zero
        }
        guard screenFrame != .zero else { return }
        let originX = round(screenFrame.minX + (screenFrame.width - kHudCanvasW) * 0.5)
        let originY = round(screenFrame.maxY - kHudCanvasH)
        let next = NSRect(x: originX, y: originY, width: kHudCanvasW, height: kHudCanvasH)
        if next != lastDisplayFrame {
            lastDisplayFrame = next
            p.setFrame(next, display: false)
        }
    }

    private func startTimer() {
        if timer != nil { return }
        let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        let target = view.targetGeometry()
        let speed: CGFloat = 0.28
        view.curWidth += (target.width - view.curWidth) * speed
        view.curHeight += (target.height - view.curHeight) * speed
        view.curAlpha += (target.alpha - view.curAlpha) * (view.visible ? 0.35 : 0.25)

        let settled = abs(target.width - view.curWidth) < 0.4 &&
                      abs(target.height - view.curHeight) < 0.4 &&
                      abs(target.alpha - view.curAlpha) < 0.015

        if settled {
            view.curWidth = target.width
            view.curHeight = target.height
            view.curAlpha = target.alpha
            if !view.visible {
                panel?.orderOut(nil)
                stopTimer()
                return
            }
        }
        view.needsDisplay = true

        let needsContinuous = view.kind == "recording" || view.kind == "transcribing" ||
                              view.kind == "cleaning" || view.kind == "preparing" ||
                              (view.kind == "done" && CACurrentMediaTime() - view.kindChangedAt < 1.1)
        if settled && !needsContinuous {
            stopTimer()
        }
    }
}
