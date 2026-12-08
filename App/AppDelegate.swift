//
//  AppDelegate.swift
//  Menu bar shell: shows what the camera sees, lets the user pick a camera, manages the extension.
//

import AVFoundation
import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
	private let capture = CameraCapture()
	private let watcher = ClientWatcher()
	private let installer = ExtensionInstaller()
	private let panel = StatusPanel()
	private var statusItem: NSStatusItem!
	private var cameras: [AVCaptureDevice] = []
	private var rescanTimer: Timer?
	private var preferredDeviceID: String?
	private var stopWorkItem: DispatchWorkItem?
	private var activationRetries = 0
	private var nextActivationRetry = Date.distantPast
	private var popoverClosedAt = Date.distantPast

	private lazy var popover: NSPopover = {
		let actions = StatusPanelActions(
			selectCamera: { [weak self] id in self?.selectCamera(id) },
			showLog: { [weak self] in self?.showLog() },
			restart: { [weak self] in self?.restartEverything() },
			openCameraPrivacy: { [weak self] in self?.openCameraPrivacy() },
			openExtensionSettings: { [weak self] in self?.openExtensionSettings() },
			installExtension: { [weak self] in self?.installer.install() }
		)
		let controller = NSHostingController(
			rootView: StatusPanelView(panel: panel, actions: actions)
		)
		controller.sizingOptions = [.preferredContentSize]

		let popover = NSPopover()
		popover.behavior = .transient
		popover.contentViewController = controller
		popover.delegate = self
		return popover
	}()

	func applicationDidFinishLaunching(_ notification: Notification) {
		camfeedLog("app: launched")

		statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
		statusItem.button?.image = NSImage(systemSymbolName: "video.fill", accessibilityDescription: "Camfeed")
		statusItem.button?.image?.isTemplate = true
		statusItem.button?.target = self
		statusItem.button?.action = #selector(statusItemClicked(_:))
		statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

		capture.onStateChange = { [weak self] in
			self?.updateStatusIcon()
			self?.pollCameras()
		}
		installer.onStateChange = { [weak self] in
			self?.updateStatusIcon()
		}
		capture.onSessionChange = { [weak self] session in
			self?.panel.session = session
		}
		watcher.onChange = { [weak self] active in
			guard let self else { return }
			if active {
				capture.allowRetry()
			}
			syncCaptureToViewers()
		}
		watcher.onDeviceListChange = { [weak self] in
			self?.pollCameras()
		}
		watcher.start()

		refreshCameras()
		installer.install()
		updateStatusIcon()

		rescanTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
			self?.pollCameras()
		}
	}

	func applicationWillTerminate(_ notification: Notification) {
		capture.stop()
	}

	private func pollCameras() {
		let previous = cameras.map(\.uniqueID)
		refreshCameras()
		if cameras.map(\.uniqueID) != previous {
			camfeedLog("app: cameras are \(cameras.map(\.localizedName).joined(separator: ", "))")
		}
		capture.clearPermissionFailure()

		if let runningID = capture.runningDeviceID, !cameras.contains(where: { $0.uniqueID == runningID }) {
			camfeedLog("app: \(runningID) went away")
			capture.stop()
		}
		watcher.refresh()
		syncCaptureToViewers()
		retryActivationIfNeeded()
		refreshPanel()
	}

	/// Replacing the extension races the CMIO daemon: activation reports success while launchd removes
	/// the job it just tried to submit, and the extension then never starts. Asking again once that is
	/// over rebuilds the job.
	private func retryActivationIfNeeded() {
		if watcher.hasDevice {
			activationRetries = 0
			return
		}
		guard installer.state == .active, activationRetries < 4 else { return }
		let now = Date()
		guard now >= nextActivationRetry else { return }
		activationRetries += 1
		nextActivationRetry = now.addingTimeInterval(4)
		camfeedLog("extension: no devices found, asking again (\(activationRetries))")
		installer.install()
	}

	/// The iPhone link is only held while something is watching: a client of the camera extension, or
	/// the popover showing the preview. The grace period rides out a client restarting its stream.
	private func syncCaptureToViewers() {
		capture.setFeedsExtension(watcher.isActive)
		if watcher.isActive || popover.isShown {
			stopWorkItem?.cancel()
			stopWorkItem = nil
			startPreferredCameraIfNeeded()
			return
		}
		guard capture.runningDeviceID != nil, stopWorkItem == nil else { return }
		let work = DispatchWorkItem { [weak self] in
			guard let self else { return }
			stopWorkItem = nil
			guard !watcher.isActive, !popover.isShown else { return }
			camfeedLog("capture: no viewer, releasing the camera")
			capture.stop()
		}
		stopWorkItem = work
		DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
	}

	private func refreshCameras() {
		cameras = CameraCapture.availableCameras()
	}

	private func startPreferredCameraIfNeeded() {
		guard capture.runningDeviceID == nil else { return }
		switch capture.state {
		case .running, .needsPermission:
			return
		case .idle, .failed:
			break
		}
		guard let device = cameras.first(where: { $0.uniqueID == preferredDeviceID }) ?? cameras.first else {
			return
		}
		capture.start(device)
	}

	private func updateStatusIcon() {
		let symbol: String
		switch capture.state {
		case .running:
			symbol = "video.fill"
		case .idle:
			symbol = "video"
		case .needsPermission, .failed:
			symbol = "video.slash"
		}
		statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Camfeed")
		statusItem.button?.image?.isTemplate = true
		refreshPanel()
	}

	private func refreshPanel() {
		if panel.captureState != capture.state {
			panel.captureState = capture.state
		}
		if panel.runningCameraID != capture.runningDeviceID {
			panel.runningCameraID = capture.runningDeviceID
		}
		if panel.extensionState != installer.state {
			panel.extensionState = installer.state
		}
		let listed = cameras.map { StatusPanel.Camera(id: $0.uniqueID, name: $0.localizedName) }
		if panel.cameras != listed {
			panel.cameras = listed
		}
	}

	// MARK: - Menu bar

	@objc private func statusItemClicked(_ sender: NSStatusBarButton) {
		guard NSApp.currentEvent?.type == .rightMouseUp else {
			togglePopover()
			return
		}
		let menu = NSMenu()
		add(to: menu, "Restart Camfeed", #selector(restartEverything))
		menu.addItem(.separator())
		add(to: menu, "Show Log", #selector(showLog))
		let quit = menu.addItem(withTitle: "Quit Camfeed", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
		quit.target = NSApp
		menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
	}

	private func add(to menu: NSMenu, _ title: String, _ action: Selector) {
		let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
		item.target = self
	}

	/// Everything the app holds can go stale: the capture session, the extension's device and the
	/// listeners on it. This drops all of it and starts again, without quitting.
	@objc private func restartEverything() {
		stopWorkItem?.cancel()
		stopWorkItem = nil
		activationRetries = 0
		nextActivationRetry = .distantPast
		camfeedLog("app: restarting everything")
		watcher.restart()
		installer.install()
		capture.restart { [weak self] in
			self?.pollCameras()
		}
	}

	// MARK: - Popover

	private func togglePopover() {
		if popover.isShown {
			popover.performClose(nil)
			return
		}
		// A transient popover closes on the click that would reopen it, so a click landing right after
		// a close is taken as the close it already was.
		guard Date().timeIntervalSince(popoverClosedAt) > 0.2 else { return }
		guard let button = statusItem.button else { return }
		refreshPanel()
		resizePopoverToFit()
		// An accessory app is not active while its icon is clicked, and a transient popover only
		// dismisses on an outside click once its window can become key.
		NSApplication.shared.activate(ignoringOtherApps: true)
		popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
		button.highlight(true)
		capture.refreshPreviewSession()
		syncCaptureToViewers()
	}

	/// The popover takes its size from the hosting controller, which has nothing measured until its view
	/// is laid out, so the first show would otherwise open at the size of an empty view.
	private func resizePopoverToFit() {
		guard let view = popover.contentViewController?.view else { return }
		let size = view.fittingSize
		guard size.width > 0, size.height > 0 else { return }
		popover.contentSize = size
	}

	func popoverDidClose(_ notification: Notification) {
		popoverClosedAt = Date()
		statusItem.button?.highlight(false)
		syncCaptureToViewers()
	}

	private func selectCamera(_ id: String) {
		guard let device = cameras.first(where: { $0.uniqueID == id }) else { return }
		camfeedLog("app: selected \(device.localizedName)")
		preferredDeviceID = id
		capture.start(device, force: true)
	}

	private func openExtensionSettings() {
		open("x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
	}

	private func openCameraPrivacy() {
		open("x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")
	}

	@objc private func showLog() {
		guard let container = FileManager.default
			.containerURL(forSecurityApplicationGroupIdentifier: camfeedGroupIdentifier) else { return }
		NSWorkspace.shared.open(container)
	}

	private func open(_ urlString: String) {
		guard let url = URL(string: urlString) else { return }
		NSWorkspace.shared.open(url)
	}
}
