//
//  CameraPreview.swift
//  Shows what the capture session sees in the menu bar popover.
//

import AVFoundation
import SwiftUI

struct CameraPreview: NSViewRepresentable {
	let session: AVCaptureSession?

	func makeNSView(context: Context) -> PreviewLayerView {
		let view = PreviewLayerView()
		view.session = session
		return view
	}

	func updateNSView(_ view: PreviewLayerView, context: Context) {
		view.session = session
	}
}

final class PreviewLayerView: NSView {
	private let previewLayer = AVCaptureVideoPreviewLayer()

	/// The capture side builds a new session every time it recovers from a stall, so the layer follows
	/// the session it is given rather than holding on to the first one.
	var session: AVCaptureSession? {
		get { previewLayer.session }
		set {
			guard newValue !== previewLayer.session else { return }
			previewLayer.session = newValue
		}
	}

	init() {
		super.init(frame: .zero)
		previewLayer.videoGravity = .resizeAspectFill
		layer = previewLayer
		setAccessibilityElement(true)
		setAccessibilityRole(.image)
		setAccessibilityLabel("Camera preview")
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) {
		fatalError("init(coder:) is not used")
	}
}
