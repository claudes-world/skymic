// SPDX-License-Identifier: MIT

import AVFoundation
import QuartzCore
import SwiftUI
import UIKit

/// UIKit view backed directly by `AVSampleBufferDisplayLayer` via `layerClass`.
public final class FloatingControlLayerHostUIView: UIView {
    public override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    public var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }

    var onWindowAttachmentChanged: ((_ attached: Bool, _ hasNonZeroBounds: Bool) -> Void)?
    var onLayoutReady: (() -> Void)?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        backgroundColor = UIColor(white: 0.08, alpha: 1.0)
        clipsToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        if window != nil && bounds.width > 0 && bounds.height > 0 {
            onLayoutReady?()
        }
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowAttachmentChanged?(window != nil, bounds.width > 0 && bounds.height > 0)
    }
}

/// SwiftUI bridge hosting the `AVSampleBufferDisplayLayer`-backed view inline.
public struct FloatingControlHostView: UIViewRepresentable {
    public let controller: FloatingControlController

    public init(controller: FloatingControlController) {
        self.controller = controller
    }

    public func makeUIView(context: Context) -> FloatingControlLayerHostUIView {
        controller.hostView
    }

    public func updateUIView(_ uiView: FloatingControlLayerHostUIView, context: Context) {}
}
