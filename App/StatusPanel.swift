//
//  StatusPanel.swift
//  The popover behind the menu bar icon: what the camera sees, and the controls that pick it.
//

import AVFoundation
import Combine
import Foundation
import SwiftUI

final class StatusPanel: ObservableObject {
	struct Camera: Identifiable, Equatable {
		let id: String
		let name: String
	}

	@Published var session: AVCaptureSession?
	@Published var captureState: CameraCapture.State = .idle
	@Published var cameras: [Camera] = []
	@Published var runningCameraID: String?
	@Published var extensionState: ExtensionInstaller.State = .unknown
}

struct StatusPanelActions {
	var selectCamera: (String) -> Void
	var showLog: () -> Void
	var restart: () -> Void
	var openCameraPrivacy: () -> Void
	var openExtensionSettings: () -> Void
	var installExtension: () -> Void
}

struct StatusPanelView: View {
	@ObservedObject var panel: StatusPanel
	let actions: StatusPanelActions

	private static let width: CGFloat = 320

	var body: some View {
		VStack(alignment: .leading, spacing: 0) {
			preview
			VStack(alignment: .leading, spacing: 10) {
				status
				cameraList
				extensionLine
				footer
			}
			.padding(12)
		}
		.frame(width: Self.width)
	}

	private var isCapturing: Bool {
		if case .running = panel.captureState { return true }
		return false
	}

	private var preview: some View {
		ZStack {
			CameraPreview(session: panel.session)
			if !isCapturing {
				Color.black
				Image(systemName: "video.slash")
					.font(.system(size: 26))
					.foregroundStyle(.white.opacity(0.35))
			}
		}
		.frame(width: Self.width, height: Self.width * 9 / 16)
		.clipped()
	}

	@ViewBuilder private var status: some View {
		VStack(alignment: .leading, spacing: 3) {
			switch panel.captureState {
			case let .running(name):
				Text("Publishing \(name)").font(.headline)
				detail("Apps see it as Camfeed Camera.")
			case .idle:
				if panel.cameras.isEmpty {
					Text("No iPhone camera found").font(.headline)
					detail("Keep an iPhone nearby and unlocked to use Continuity Camera.")
				} else {
					Text("Camera is off").font(.headline)
					detail("Camfeed turns the camera on when an app uses it.")
				}
			case .needsPermission:
				Text("Camera access denied").font(.headline)
				detail("Camfeed needs camera access to publish the iPhone camera.")
				Button("Open Camera Privacy Settings") { actions.openCameraPrivacy() }
			case let .failed(reason):
				Text("Capture failed").font(.headline)
				detail(reason)
			}
		}
	}

	@ViewBuilder private var cameraList: some View {
		if !panel.cameras.isEmpty {
			VStack(alignment: .leading, spacing: 3) {
				sectionTitle("Camera")
				ForEach(panel.cameras) { camera in
					let isRunning = camera.id == panel.runningCameraID
					Button {
						actions.selectCamera(camera.id)
					} label: {
						HStack(spacing: 6) {
							Image(systemName: isRunning ? "checkmark" : "circle")
								.font(.system(size: 10, weight: .bold))
								.foregroundStyle(isRunning ? Color.accentColor : Color.secondary.opacity(0.4))
								.frame(width: 12)
							Text(camera.name).font(.callout).foregroundStyle(.primary)
							Spacer(minLength: 0)
						}
						.contentShape(Rectangle())
					}
					.buttonStyle(.plain)
				}
			}
		}
	}

	@ViewBuilder private var extensionLine: some View {
		VStack(alignment: .leading, spacing: 4) {
			switch panel.extensionState {
			case .active:
				detail("Camera extension enabled")
			case .installing:
				detail("Installing the camera extension…")
			case .needsApproval:
				detail("Approve Camfeed in System Settings")
				Button("Open Camera Extensions Settings") { actions.openExtensionSettings() }
			case .willActivateAfterReboot:
				detail("The camera extension activates after a reboot")
			case let .failed(reason):
				detail("Camera extension failed: \(reason)")
				Button("Install the Camera Extension Again") { actions.installExtension() }
			case .unknown:
				Button("Enable the Camera Extension") { actions.installExtension() }
			}
		}
	}

	private var footer: some View {
		HStack(spacing: 8) {
			Button("Show Log") { actions.showLog() }
			Spacer(minLength: 0)
			Button("Restart Camfeed") { actions.restart() }
		}
	}

	private func sectionTitle(_ text: String) -> some View {
		Text(text)
			.font(.caption)
			.foregroundStyle(.secondary)
	}

	private func detail(_ text: String) -> some View {
		Text(text)
			.font(.callout)
			.foregroundStyle(.secondary)
			.fixedSize(horizontal: false, vertical: true)
	}
}
