// SPDX-License-Identifier: MIT
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import UIKit

/// Renders wide-and-low high-contrast status frames (`MIC ON`, `MUTED`, `PAUSED`, `OFF`)
/// into bounded IOSurface-backed uncompressed `CMSampleBuffer` video frames (no audio track,
/// no hardware video decoder session, no `AVAudioSession` interaction).
public final class FloatingControlFrameRenderer {
    /// Wide and low 3:1 aspect ratio, 64-pixel aligned for optimal IOSurface stride and
    /// crisp legibility from the smallest PiP size (~190 pt wide) to the largest iPad PiP size.
    public static let frameWidth: Int = 960
    public static let frameHeight: Int = 320
    public static let aspectRatio: CGFloat = CGFloat(frameWidth) / CGFloat(frameHeight)

    /// Strict application-level cap on simultaneously outstanding 960×320 BGRA pixel buffers
    /// (~1.17 MiB each; 8 buffers ≈ 9.4 MiB maximum, leaving burst headroom for IOSurface
    /// display retention and asynchronous flush release). No standalone allocations bypass this limit.
    public static let defaultMaxOutstandingBuffers: Int = 8

    public let maxOutstandingBuffers: Int

    private var pixelBufferPool: CVPixelBufferPool?
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    public init(maxOutstandingBuffers: Int = FloatingControlFrameRenderer.defaultMaxOutstandingBuffers) {
        self.maxOutstandingBuffers = max(1, maxOutstandingBuffers)
        self.pixelBufferPool = Self.makePixelBufferPool(
            width: Self.frameWidth,
            height: Self.frameHeight,
            minimumBufferCount: min(3, self.maxOutstandingBuffers)
        )
    }

    /// Creates an uncompressed video-only `CMSampleBuffer` tagged for immediate display.
    /// Returns `nil` when the bounded pool reaches its allocation threshold (never bypasses the cap).
    public func makeSampleBuffer(
        for spec: FloatingFrameSpec,
        presentationTime: CMTime
    ) -> CMSampleBuffer? {
        guard let pixelBuffer = makePixelBuffer(for: spec) else {
            return nil
        }

        var formatDescription: CMVideoFormatDescription?
        let fmtStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard fmtStatus == noErr, let formatDescription else {
            return nil
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 5),
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else {
            return nil
        }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanFalse).toOpaque()
            )
        }

        return sampleBuffer
    }

    /// Renders `spec` into a `UIImage` at native 960×320 resolution (useful for tests and visual verification).
    public func makeImage(for spec: FloatingFrameSpec) -> UIImage? {
        let width = Self.frameWidth
        let height = Self.frameHeight
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        draw(spec, in: ctx, width: CGFloat(width), height: CGFloat(height))
        guard let cgImage = ctx.makeImage() else { return nil }
        return UIImage(cgImage: cgImage)
    }

    /// Renders `spec` at native 960×320 and scales it cleanly to `targetWidth`×`targetHeight`
    /// (matching how iPadOS PiP scales the IOSurface frame down to compact sizes such as 192×64).
    public func makeScaledImage(for spec: FloatingFrameSpec, width targetWidth: Int, height targetHeight: Int) -> UIImage? {
        guard targetWidth > 0, targetHeight > 0,
              let fullImage = makeImage(for: spec),
              let fullCG = fullImage.cgImage else {
            return nil
        }
        if targetWidth == Self.frameWidth && targetHeight == Self.frameHeight {
            return fullImage
        }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: targetWidth * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(fullCG, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        guard let scaledCG = ctx.makeImage() else { return nil }
        return UIImage(cgImage: scaledCG)
    }

    private func makePixelBuffer(for spec: FloatingFrameSpec) -> CVPixelBuffer? {
        guard let pool = pixelBufferPool else {
            return nil
        }

        var pixelBuffer: CVPixelBuffer?
        let auxAttrs: [String: Any] = [
            kCVPixelBufferPoolAllocationThresholdKey as String: maxOutstandingBuffers,
        ]
        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
            kCFAllocatorDefault,
            pool,
            auxAttrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else {
            return nil
        }

        let lockStatus = CVPixelBufferLockBaseAddress(buffer, [])
        guard lockStatus == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let ctx = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        draw(spec, in: ctx, width: CGFloat(width), height: CGFloat(height))
        return buffer
    }

    private static func makePixelBufferPool(
        width: Int,
        height: Int,
        minimumBufferCount: Int
    ) -> CVPixelBufferPool? {
        let poolAttrs: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: max(1, minimumBufferCount),
        ]
        let bufferAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            // IOSurface + CoreAnimation compatibility is required so AVSampleBufferDisplayLayer
            // can pass frames across processes into the system PiP hosted window.
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferIOSurfaceCoreAnimationCompatibilityKey as String: true,
        ]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            poolAttrs as CFDictionary,
            bufferAttrs as CFDictionary,
            &pool
        )
        return status == kCVReturnSuccess ? pool : nil
    }

    // MARK: - Vector Drawing

    private struct Palette {
        let background: UIColor
        let border: UIColor
        let accent: UIColor
        let iconForeground: UIColor
        let text: UIColor
        let emptySegmentFill: UIColor
        let emptySegmentStroke: UIColor?
    }

    private static func palette(for state: FloatingDisplayState) -> Palette {
        switch state {
        case .micOn:
            return Palette(
                background: UIColor(red: 0.04, green: 0.17, blue: 0.10, alpha: 1.0),
                border: UIColor(red: 0.12, green: 0.85, blue: 0.43, alpha: 1.0),
                accent: UIColor(red: 0.12, green: 0.85, blue: 0.43, alpha: 1.0),
                iconForeground: UIColor(red: 0.03, green: 0.13, blue: 0.07, alpha: 1.0),
                text: .white,
                emptySegmentFill: UIColor(white: 1.0, alpha: 0.16),
                emptySegmentStroke: nil
            )
        case .muted:
            return Palette(
                background: UIColor(red: 0.23, green: 0.05, blue: 0.07, alpha: 1.0),
                border: UIColor(red: 1.0, green: 0.31, blue: 0.31, alpha: 1.0),
                accent: UIColor(red: 0.94, green: 0.24, blue: 0.25, alpha: 1.0),
                iconForeground: .white,
                text: .white,
                emptySegmentFill: UIColor(red: 1.0, green: 0.31, blue: 0.31, alpha: 0.14),
                emptySegmentStroke: UIColor(red: 1.0, green: 0.31, blue: 0.31, alpha: 0.38)
            )
        case .paused:
            return Palette(
                background: UIColor(red: 0.21, green: 0.14, blue: 0.03, alpha: 1.0),
                border: UIColor(red: 1.0, green: 0.70, blue: 0.13, alpha: 1.0),
                accent: UIColor(red: 1.0, green: 0.70, blue: 0.13, alpha: 1.0),
                iconForeground: UIColor(red: 1.0, green: 0.70, blue: 0.13, alpha: 1.0),
                text: .white,
                emptySegmentFill: UIColor(red: 1.0, green: 0.70, blue: 0.13, alpha: 0.14),
                emptySegmentStroke: UIColor(red: 1.0, green: 0.70, blue: 0.13, alpha: 0.32)
            )
        case .off:
            return Palette(
                background: UIColor(red: 0.10, green: 0.11, blue: 0.13, alpha: 1.0),
                border: UIColor(red: 0.45, green: 0.48, blue: 0.54, alpha: 1.0),
                accent: UIColor(red: 0.62, green: 0.66, blue: 0.72, alpha: 1.0),
                iconForeground: UIColor(red: 0.74, green: 0.78, blue: 0.84, alpha: 1.0),
                text: UIColor(red: 0.86, green: 0.88, blue: 0.91, alpha: 1.0),
                emptySegmentFill: UIColor(white: 1.0, alpha: 0.09),
                emptySegmentStroke: nil
            )
        }
    }

    private func draw(_ spec: FloatingFrameSpec, in ctx: CGContext, width: CGFloat, height: CGFloat) {
        ctx.saveGState()
        // Flip into UIKit top-left origin coordinates.
        ctx.translateBy(x: 0, y: height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        let palette = Self.palette(for: spec.displayState)

        // 1. Solid background fill across full canvas so rounded PiP corners never bleed.
        ctx.setFillColor(palette.background.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // 1b. Quiet background voice sound waves on MIC ON only (short real-level history, flat when silent).
        if spec.displayState == .micOn {
            drawBackgroundSoundWaves(history: spec.waveformHistory, in: ctx, width: width, height: height)
        }

        // 2. State-distinct outer frame border (solid / double / dashed / thin).
        drawOuterBorder(for: spec.displayState, palette: palette, in: ctx, width: width, height: height)

        if let subtitle = spec.subtitle {
            // Compact top icon & MUTED label with a bold, high-contrast full-width prompt line below,
            // legible both at 960×320 and downscaled to 192×64.
            let iconRect = CGRect(x: 56, y: 38, width: 146, height: 146)
            drawStateIcon(for: spec.displayState, palette: palette, in: ctx, rect: iconRect)

            let labelRect = CGRect(x: 234, y: 34, width: width - 284, height: 150)
            drawStatusLabel(spec.displayState.label, color: palette.text, maxFontSize: 122, in: ctx, rect: labelRect)

            let bannerRect = CGRect(x: 46, y: 202, width: width - 92, height: 80)
            drawTapAgainBanner(subtitle, in: ctx, rect: bannerRect)
        } else {
            // 3. Large state-distinct geometric icon on the left.
            let iconRect = CGRect(x: 56, y: 46, width: 156, height: 156)
            drawStateIcon(for: spec.displayState, palette: palette, in: ctx, rect: iconRect)

            // 4. Giant plain-word status label on the right of the icon.
            let labelRect = CGRect(x: 244, y: 42, width: width - 296, height: 164)
            drawStatusLabel(spec.displayState.label, color: palette.text, maxFontSize: 128, in: ctx, rect: labelRect)

            // 5. Simple segmented input level bar along the bottom.
            let barRect = CGRect(x: 56, y: 232, width: width - 112, height: 46)
            drawLevelBar(for: spec, palette: palette, in: ctx, rect: barRect)
        }

        ctx.restoreGState()
    }

    private func drawBackgroundSoundWaves(
        history: [UInt8],
        in ctx: CGContext,
        width: CGFloat,
        height: CGFloat
    ) {
        ctx.saveGState()

        // Clip cleanly inside the outer border.
        let innerRect = CGRect(x: 24, y: 24, width: width - 48, height: height - 48)
        let clipPath = UIBezierPath(roundedRect: innerRect, cornerRadius: 24).cgPath
        ctx.addPath(clipPath)
        ctx.clip()

        let leftX: CGFloat = 32
        let rightX: CGFloat = width - 32
        let span = rightX - leftX
        let centerY: CGFloat = 124
        let maxAmplitude: CGFloat = 78

        let samples = history.isEmpty
            ? Array(repeating: UInt8(0), count: FloatingFrameSpec.waveformSampleCount)
            : history
        let count = samples.count

        // Quiet baseline centerline — stays completely flat when silent.
        ctx.setStrokeColor(UIColor(red: 0.14, green: 0.86, blue: 0.46, alpha: 0.16).cgColor)
        ctx.setLineWidth(2.5)
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: leftX, y: centerY))
        ctx.addLine(to: CGPoint(x: rightX, y: centerY))
        ctx.strokePath()

        guard count >= 2, samples.contains(where: { $0 > 0 }) else {
            ctx.restoreGState()
            return
        }

        let maxLevel = CGFloat(FloatingFrameSpec.maxLevelSegments)
        let xCoords: [CGFloat] = (0..<count).map { idx in
            leftX + span * CGFloat(idx) / CGFloat(count - 1)
        }
        let amplitudes: [CGFloat] = samples.map { sample in
            guard sample > 0 else { return 0 }
            let norm = min(max(CGFloat(sample) / maxLevel, 0), 1)
            return max(6.0, norm * maxAmplitude)
        }

        // Outer smooth mirrored sound-wave ribbon (quiet translucent green).
        let outerWave = makeSymmetricWavePath(xCoords: xCoords, amplitudes: amplitudes, centerY: centerY, scale: 1.0)
        ctx.setFillColor(UIColor(red: 0.12, green: 0.85, blue: 0.43, alpha: 0.14).cgColor)
        ctx.addPath(outerWave)
        ctx.fillPath()

        // Inner harmonic layer for gentle depth without competing with the foreground text.
        let innerWave = makeSymmetricWavePath(xCoords: xCoords, amplitudes: amplitudes, centerY: centerY, scale: 0.56)
        ctx.setFillColor(UIColor(red: 0.22, green: 0.92, blue: 0.52, alpha: 0.12).cgColor)
        ctx.addPath(innerWave)
        ctx.fillPath()

        // Subtle crisp wave crest strokes along top and bottom envelopes.
        let topEdge = makeSingleWaveEdgePath(xCoords: xCoords, amplitudes: amplitudes, centerY: centerY, sign: -1.0)
        let bottomEdge = makeSingleWaveEdgePath(xCoords: xCoords, amplitudes: amplitudes, centerY: centerY, sign: 1.0)
        ctx.setStrokeColor(UIColor(red: 0.24, green: 0.94, blue: 0.54, alpha: 0.28).cgColor)
        ctx.setLineWidth(3.0)
        ctx.setLineJoin(.round)
        ctx.setLineCap(.round)
        ctx.addPath(topEdge)
        ctx.addPath(bottomEdge)
        ctx.strokePath()

        ctx.restoreGState()
    }

    private func makeSymmetricWavePath(
        xCoords: [CGFloat],
        amplitudes: [CGFloat],
        centerY: CGFloat,
        scale: CGFloat
    ) -> CGPath {
        let count = xCoords.count
        let path = CGMutablePath()
        let topPoints = (0..<count).map { CGPoint(x: xCoords[$0], y: centerY - amplitudes[$0] * scale) }
        let bottomPoints = (0..<count).map { CGPoint(x: xCoords[$0], y: centerY + amplitudes[$0] * scale) }

        path.move(to: topPoints[0])
        appendSmoothCurve(points: topPoints, to: path)
        path.addLine(to: bottomPoints[count - 1])
        appendSmoothCurve(points: Array(bottomPoints.reversed()), to: path)
        path.closeSubpath()
        return path
    }

    private func makeSingleWaveEdgePath(
        xCoords: [CGFloat],
        amplitudes: [CGFloat],
        centerY: CGFloat,
        sign: CGFloat
    ) -> CGPath {
        let points = (0..<xCoords.count).map { CGPoint(x: xCoords[$0], y: centerY + sign * amplitudes[$0]) }
        let path = CGMutablePath()
        path.move(to: points[0])
        appendSmoothCurve(points: points, to: path)
        return path
    }

    private func appendSmoothCurve(points: [CGPoint], to path: CGMutablePath) {
        guard points.count >= 2 else { return }
        if points.count == 2 {
            path.addLine(to: points[1])
            return
        }
        for i in 1..<(points.count - 1) {
            let mid = CGPoint(
                x: (points[i].x + points[i + 1].x) * 0.5,
                y: (points[i].y + points[i + 1].y) * 0.5
            )
            path.addQuadCurve(to: mid, control: points[i])
        }
        path.addLine(to: points[points.count - 1])
    }

    private func drawOuterBorder(
        for state: FloatingDisplayState,
        palette: Palette,
        in ctx: CGContext,
        width: CGFloat,
        height: CGFloat
    ) {
        let inset: CGFloat = 14
        let borderRect = CGRect(x: inset, y: inset, width: width - inset * 2, height: height - inset * 2)
        let cornerRadius: CGFloat = 32
        let path = UIBezierPath(roundedRect: borderRect, cornerRadius: cornerRadius).cgPath

        ctx.saveGState()
        ctx.setStrokeColor(palette.border.cgColor)

        switch state {
        case .micOn:
            ctx.setLineWidth(12)
            ctx.addPath(path)
            ctx.strokePath()

        case .muted:
            // Distinct double-line frame border for muted.
            ctx.setLineWidth(10)
            ctx.addPath(path)
            ctx.strokePath()
            let innerRect = borderRect.insetBy(dx: 12, dy: 12)
            let innerPath = UIBezierPath(roundedRect: innerRect, cornerRadius: 22).cgPath
            ctx.setStrokeColor(palette.border.withAlphaComponent(0.55).cgColor)
            ctx.setLineWidth(4)
            ctx.addPath(innerPath)
            ctx.strokePath()

        case .paused:
            // Distinct bold dashed border for paused.
            ctx.setLineWidth(10)
            ctx.setLineDash(phase: 0, lengths: [32, 18])
            ctx.setLineCap(.round)
            ctx.addPath(path)
            ctx.strokePath()

        case .off:
            // Thin muted frame for off.
            ctx.setLineWidth(6)
            ctx.addPath(path)
            ctx.strokePath()
        }

        ctx.restoreGState()
    }

    private func drawStateIcon(
        for state: FloatingDisplayState,
        palette: Palette,
        in ctx: CGContext,
        rect: CGRect
    ) {
        ctx.saveGState()
        switch state {
        case .micOn:
            // Distinct shape 1: Solid filled circle + solid microphone glyph.
            ctx.setFillColor(palette.accent.cgColor)
            ctx.fillEllipse(in: rect)
            drawMicrophoneGlyph(in: ctx, center: CGPoint(x: rect.midX, y: rect.midY), scale: 1.0, color: palette.iconForeground)

        case .muted:
            // Distinct shape 2: Solid stop-sign octagon + crossed microphone with bold diagonal slash.
            let octagon = octagonPath(in: rect)
            ctx.setFillColor(palette.accent.cgColor)
            ctx.addPath(octagon)
            ctx.fillPath()
            drawMicrophoneGlyph(in: ctx, center: CGPoint(x: rect.midX, y: rect.midY), scale: 0.92, color: palette.iconForeground)

            // Contrast halo behind slash so the slash cuts unmistakably through the mic.
            let slashInset: CGFloat = 28
            let start = CGPoint(x: rect.minX + slashInset, y: rect.minY + slashInset)
            let end = CGPoint(x: rect.maxX - slashInset, y: rect.maxY - slashInset)
            ctx.setLineCap(.round)
            ctx.setStrokeColor(palette.accent.cgColor)
            ctx.setLineWidth(24)
            ctx.move(to: start)
            ctx.addLine(to: end)
            ctx.strokePath()

            ctx.setStrokeColor(palette.iconForeground.cgColor)
            ctx.setLineWidth(14)
            ctx.move(to: start)
            ctx.addLine(to: end)
            ctx.strokePath()

        case .paused:
            // Distinct shape 3: Hollow rounded square with two bold solid vertical pause bars.
            let boxRect = rect.insetBy(dx: 6, dy: 6)
            let boxPath = UIBezierPath(roundedRect: boxRect, cornerRadius: 26).cgPath
            ctx.setStrokeColor(palette.accent.cgColor)
            ctx.setLineWidth(11)
            ctx.addPath(boxPath)
            ctx.strokePath()

            let barWidth: CGFloat = 24
            let barHeight: CGFloat = 76
            let barGap: CGFloat = 22
            let topY = rect.midY - barHeight / 2
            let leftBar = CGRect(x: rect.midX - barGap / 2 - barWidth, y: topY, width: barWidth, height: barHeight)
            let rightBar = CGRect(x: rect.midX + barGap / 2, y: topY, width: barWidth, height: barHeight)
            ctx.setFillColor(palette.iconForeground.cgColor)
            ctx.addPath(UIBezierPath(roundedRect: leftBar, cornerRadius: 8).cgPath)
            ctx.addPath(UIBezierPath(roundedRect: rightBar, cornerRadius: 8).cgPath)
            ctx.fillPath()

        case .off:
            // Distinct shape 4: Thin hollow ring containing a chunky power-off symbol.
            let ringRect = rect.insetBy(dx: 8, dy: 8)
            ctx.setStrokeColor(palette.accent.cgColor)
            ctx.setLineWidth(8)
            ctx.strokeEllipse(in: ringRect)

            let center = CGPoint(x: rect.midX, y: rect.midY + 4)
            let powerRadius: CGFloat = 38
            ctx.setStrokeColor(palette.iconForeground.cgColor)
            ctx.setLineWidth(12)
            ctx.setLineCap(.round)
            // Open arc at the top (from -52 deg to +232 deg in flipped coordinates).
            ctx.addArc(
                center: center,
                radius: powerRadius,
                startAngle: -CGFloat.pi / 2 + 0.62,
                endAngle: CGFloat.pi * 1.5 - 0.62,
                clockwise: false
            )
            ctx.strokePath()

            ctx.move(to: CGPoint(x: center.x, y: center.y - powerRadius - 10))
            ctx.addLine(to: CGPoint(x: center.x, y: center.y - 4))
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private func drawMicrophoneGlyph(in ctx: CGContext, center: CGPoint, scale: CGFloat, color: UIColor) {
        ctx.saveGState()
        ctx.translateBy(x: center.x, y: center.y)
        ctx.scaleBy(x: scale, y: scale)

        // Capsule head.
        let capsuleWidth: CGFloat = 36
        let capsuleHeight: CGFloat = 62
        let capsuleRect = CGRect(x: -capsuleWidth / 2, y: -50, width: capsuleWidth, height: capsuleHeight)
        ctx.setFillColor(color.cgColor)
        ctx.addPath(UIBezierPath(roundedRect: capsuleRect, cornerRadius: capsuleWidth / 2).cgPath)
        ctx.fillPath()

        // U-shaped cradle around the bottom half of the capsule.
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(11)
        ctx.setLineCap(.round)
        let cradleRadius: CGFloat = 31
        let cradleCenterY: CGFloat = -6
        ctx.addArc(
            center: CGPoint(x: 0, y: cradleCenterY),
            radius: cradleRadius,
            startAngle: 0,
            endAngle: CGFloat.pi,
            clockwise: false
        )
        ctx.strokePath()

        // Vertical stem and base.
        ctx.move(to: CGPoint(x: 0, y: cradleCenterY + cradleRadius))
        ctx.addLine(to: CGPoint(x: 0, y: 46))
        ctx.strokePath()

        ctx.move(to: CGPoint(x: -24, y: 46))
        ctx.addLine(to: CGPoint(x: 24, y: 46))
        ctx.strokePath()

        ctx.restoreGState()
    }

    private func octagonPath(in rect: CGRect) -> CGPath {
        let inset: CGFloat = 2
        let r = rect.insetBy(dx: inset, dy: inset)
        let cut = r.width * 0.28
        let path = CGMutablePath()
        path.move(to: CGPoint(x: r.minX + cut, y: r.minY))
        path.addLine(to: CGPoint(x: r.maxX - cut, y: r.minY))
        path.addLine(to: CGPoint(x: r.maxX, y: r.minY + cut))
        path.addLine(to: CGPoint(x: r.maxX, y: r.maxY - cut))
        path.addLine(to: CGPoint(x: r.maxX - cut, y: r.maxY))
        path.addLine(to: CGPoint(x: r.minX + cut, y: r.maxY))
        path.addLine(to: CGPoint(x: r.minX, y: r.maxY - cut))
        path.addLine(to: CGPoint(x: r.minX, y: r.minY + cut))
        path.closeSubpath()
        return path
    }

    private func drawStatusLabel(
        _ text: String,
        color: UIColor,
        maxFontSize: CGFloat = 128,
        in ctx: CGContext,
        rect: CGRect
    ) {
        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineBreakMode = .byClipping

        var fontSize: CGFloat = maxFontSize
        var attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .black),
            .foregroundColor: color,
            .paragraphStyle: paragraph,
            .kern: 2.0,
        ]

        var measured = (text as NSString).size(withAttributes: attributes)
        while measured.width > rect.width && fontSize > 60 {
            fontSize -= 4
            attributes[.font] = UIFont.systemFont(ofSize: fontSize, weight: .black)
            measured = (text as NSString).size(withAttributes: attributes)
        }

        let drawRect = CGRect(
            x: rect.minX,
            y: rect.midY - measured.height / 2,
            width: rect.width,
            height: measured.height
        )
        (text as NSString).draw(in: drawRect, withAttributes: attributes)
    }

    private func drawTapAgainBanner(_ text: String, in ctx: CGContext, rect: CGRect) {
        ctx.saveGState()
        let bannerPath = UIBezierPath(roundedRect: rect, cornerRadius: 18).cgPath
        ctx.setFillColor(UIColor(red: 1.0, green: 0.85, blue: 0.24, alpha: 1.0).cgColor)
        ctx.addPath(bannerPath)
        ctx.fillPath()

        ctx.setStrokeColor(UIColor(red: 1.0, green: 0.95, blue: 0.70, alpha: 0.95).cgColor)
        ctx.setLineWidth(4)
        ctx.addPath(bannerPath)
        ctx.strokePath()
        ctx.restoreGState()

        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byClipping

        let horizontalPadding: CGFloat = 20
        let maxTextWidth = rect.width - horizontalPadding * 2
        var fontSize: CGFloat = 62
        var attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .black),
            .foregroundColor: UIColor(red: 0.14, green: 0.02, blue: 0.03, alpha: 1.0),
            .paragraphStyle: paragraph,
            .kern: 1.5,
        ]

        var measured = (text as NSString).size(withAttributes: attributes)
        while measured.width > maxTextWidth && fontSize > 34 {
            fontSize -= 2
            attributes[.font] = UIFont.systemFont(ofSize: fontSize, weight: .black)
            measured = (text as NSString).size(withAttributes: attributes)
        }

        let drawRect = CGRect(
            x: rect.minX + horizontalPadding,
            y: rect.midY - measured.height / 2,
            width: maxTextWidth,
            height: measured.height
        )
        (text as NSString).draw(in: drawRect, withAttributes: attributes)
    }

    private func drawLevelBar(for spec: FloatingFrameSpec, palette: Palette, in ctx: CGContext, rect: CGRect) {
        let count = FloatingFrameSpec.maxLevelSegments
        let gap: CGFloat = 12
        let segmentWidth = (rect.width - gap * CGFloat(count - 1)) / CGFloat(count)
        let cornerRadius: CGFloat = 10

        for i in 0..<count {
            let x = rect.minX + CGFloat(i) * (segmentWidth + gap)
            let segRect = CGRect(x: x, y: rect.minY, width: segmentWidth, height: rect.height)
            let segPath = UIBezierPath(roundedRect: segRect, cornerRadius: cornerRadius).cgPath

            let isLit = (spec.displayState == .micOn) && (i < spec.levelSegments)
            if isLit {
                let fill: UIColor
                if i >= count - 2 {
                    fill = UIColor(red: 1.0, green: 0.33, blue: 0.28, alpha: 1.0)
                } else if i >= count - 4 {
                    fill = UIColor(red: 1.0, green: 0.76, blue: 0.15, alpha: 1.0)
                } else {
                    fill = UIColor(red: 0.13, green: 0.90, blue: 0.44, alpha: 1.0)
                }
                ctx.setFillColor(fill.cgColor)
                ctx.addPath(segPath)
                ctx.fillPath()
            } else {
                ctx.setFillColor(palette.emptySegmentFill.cgColor)
                ctx.addPath(segPath)
                ctx.fillPath()
                if let stroke = palette.emptySegmentStroke {
                    ctx.setStrokeColor(stroke.cgColor)
                    ctx.setLineWidth(2.5)
                    ctx.addPath(segPath)
                    ctx.strokePath()
                }
            }
        }
    }
}
