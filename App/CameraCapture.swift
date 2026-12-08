//
//  CameraCapture.swift
//  Runs an AVCaptureSession on the iPhone camera and hands its frames to the camera extension.
//

import AVFoundation
import Foundation

final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
	enum State: Equatable {
		case idle
		case running(String)
		case needsPermission
		case failed(String)
	}

	/// A running session that has not produced a frame for this long is stalled, whatever it reports.
	private static let stallTimeout = 2.0
	/// The first frame of a start has the Continuity Camera link to bring up first.
	private static let firstFrameTimeout = 6.0
	private static let maxRestarts = 6

	private let queue = DispatchQueue(label: "dev.bgenc.camfeed.capture")
	private let sink = SinkWriter()
	private var session = AVCaptureSession()
	private var currentInput: AVCaptureDeviceInput?
	private var currentDevice: AVCaptureDevice?
	private var feedsExtension = true
	private var lastFrameTime = 0.0
	private var framesSinceStart = 0
	private var restarts = 0
	private var nextRestart = 0.0
	private var ladderDeviceID: String?
	private var stuckDeviceID: String?
	private var observers: [NSObjectProtocol] = []
	private var watchdog: DispatchSourceTimer?

	private(set) var state: State = .idle {
		didSet {
			guard state != oldValue else { return }
			DispatchQueue.main.async { self.onStateChange?() }
		}
	}

	var onStateChange: (() -> Void)?

	override init() {
		super.init()
		let timer = DispatchSource.makeTimerSource(queue: queue)
		timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(300))
		timer.setEventHandler { [weak self] in self?.checkForStall() }
		timer.resume()
		watchdog = timer
	}

	/// Observed per session, since every restart builds a new one.
	private func observe(_ session: AVCaptureSession) {
		removeObservers()
		let center = NotificationCenter.default
		observers = [
			center.addObserver(forName: .AVCaptureSessionRuntimeError, object: session, queue: .main) { [weak self] notification in
				guard let self, let error = notification.userInfo?[AVCaptureSessionErrorKey] as? Error else { return }
				let reason = error.localizedDescription
				camfeedLog("capture: runtime error: \(reason)")
				queue.async {
					self.tearDown()
					self.restarts += 1
					guard self.restarts < Self.maxRestarts else {
						self.stuckDeviceID = self.ladderDeviceID
						camfeedLog("capture: too many runtime errors, leaving the camera alone")
						self.state = .failed(reason)
						return
					}
					self.state = .failed(reason)
				}
			},
			center.addObserver(forName: .AVCaptureSessionWasInterrupted, object: session, queue: .main) { _ in
				camfeedLog("capture: interrupted")
			},
			center.addObserver(forName: .AVCaptureSessionInterruptionEnded, object: session, queue: .main) { _ in
				camfeedLog("capture: interruption ended")
			},
		]
	}

	private func removeObservers() {
		for observer in observers {
			NotificationCenter.default.removeObserver(observer)
		}
		observers = []
	}

	/// Camera access can be granted in System Settings while the app is running.
	func clearPermissionFailure() {
		if case .needsPermission = state, hasCameraPermission {
			state = .idle
		}
	}

	/// Continuity cameras first: those are what this app exists for. The extension's own device is
	/// filtered out, or picking it would feed the virtual camera into itself.
	static func availableCameras() -> [AVCaptureDevice] {
		let session = AVCaptureDevice.DiscoverySession(
			deviceTypes: [.continuityCamera, .external, .builtInWideAngleCamera, .deskViewCamera],
			mediaType: .video,
			position: .unspecified
		)
		return session.devices
			.filter { !Self.virtualCameraModels.contains($0.modelID) }
			.sorted { first, second in
				if first.isContinuityCamera != second.isContinuityCamera {
					return first.isContinuityCamera
				}
				return first.localizedName.localizedCompare(second.localizedName) == .orderedAscending
			}
	}

	static let virtualCameraModel = "Camfeed"
	static let virtualCameraModels: Set<String> = [virtualCameraModel, "CamfeedInput"]

	var runningDeviceID: String? { currentDevice?.uniqueID }

	/// The menu bar preview draws from the session instead of taking frames of its own, and every
	/// restart builds a new session, so it has to follow the one that exists now.
	var onSessionChange: ((AVCaptureSession) -> Void)? {
		didSet {
			guard onSessionChange != nil else { return }
			queue.async { [self] in publishSession() }
		}
	}

	/// The layer only draws the session it was handed, and the popover can open long after the session
	/// was built, so it is handed the current one again on every open.
	func refreshPreviewSession() {
		queue.async { [self] in publishSession() }
	}

	private func publishSession() {
		let current = session
		DispatchQueue.main.async { [weak self] in
			self?.onSessionChange?(current)
		}
	}

	/// Scaling a frame to 1920x1080 is the expensive part of a frame, and only a client of the camera
	/// extension needs it. The popover's preview alone does not.
	func setFeedsExtension(_ on: Bool) {
		queue.async { [self] in
			guard feedsExtension != on else { return }
			feedsExtension = on
			if !on {
				sink.stop()
			}
		}
	}

	/// True once the user has granted camera access, which they may do after the app asked.
	var hasCameraPermission: Bool {
		AVCaptureDevice.authorizationStatus(for: .video) == .authorized
	}

	/// `force` is for the user picking a camera: it retries a camera the watchdog gave up on.
	func start(_ device: AVCaptureDevice, force: Bool = false) {
		let status = AVCaptureDevice.authorizationStatus(for: .video)
		guard status == .authorized else {
			if status == .notDetermined {
				requestAccess { [weak self] granted in
					guard let self else { return }
					if granted {
						self.start(device, force: force)
					} else {
						self.state = .needsPermission
					}
				}
			} else {
				camfeedLog("capture: camera access is \(status == .restricted ? "restricted" : "denied")")
				state = .needsPermission
			}
			return
		}

		queue.async { [self] in
			if force {
				resetLadder()
			}
			startLocked(device)
		}
	}

	private func startLocked(_ device: AVCaptureDevice) {
		// The camera kept failing: leave it alone until the camera list changes or the user asks.
		guard stuckDeviceID != device.uniqueID else { return }
		if ladderDeviceID != device.uniqueID {
			ladderDeviceID = device.uniqueID
			restarts = 0
			nextRestart = 0
		}

		let now = Date.timeIntervalSinceReferenceDate
		let limit = framesSinceStart == 0 ? Self.firstFrameTimeout : Self.stallTimeout
		if currentDevice?.uniqueID == device.uniqueID, session.isRunning, now - lastFrameTime < limit {
			camfeedLog("capture: already running on \(device.localizedName)")
			state = .running(device.localizedName)
			return
		}

		camfeedLog("capture: starting \(device.localizedName)")
		tearDown()
		observe(session)

		session.beginConfiguration()
		if session.canSetSessionPreset(.high) {
			session.sessionPreset = .high
		}

		do {
			let input = try AVCaptureDeviceInput(device: device)
			guard session.canAddInput(input) else {
				session.commitConfiguration()
				state = .failed("\(device.localizedName) cannot be added")
				return
			}
			session.addInput(input)
			currentInput = input
			currentDevice = device
		} catch {
			session.commitConfiguration()
			state = .failed(error.localizedDescription)
			camfeedLog("capture: input failed: \(error.localizedDescription)")
			return
		}

		let output = AVCaptureVideoDataOutput()
		output.alwaysDiscardsLateVideoFrames = true
		output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
		output.setSampleBufferDelegate(self, queue: queue)
		guard session.canAddOutput(output) else {
			session.commitConfiguration()
			state = .failed("\(device.localizedName) cannot be added")
			return
		}
		session.addOutput(output)
		session.commitConfiguration()

		session.startRunning()
		guard session.isRunning else {
			state = .failed("\(device.localizedName) did not start")
			return
		}
		lastFrameTime = now
		camfeedLog("capture: running on \(device.localizedName)")
		state = .running(device.localizedName)
	}

	func stop() {
		queue.async { [self] in
			resetLadder()
			tearDown()
			state = .idle
		}
	}

	/// Drops everything that could be stale and starts over. The menu's restart uses this.
	func restart(then completion: (() -> Void)? = nil) {
		queue.async { [self] in
			resetLadder()
			tearDown()
			state = .idle
			DispatchQueue.main.async { completion?() }
		}
	}

	/// The ladder only ran out for the viewer that was watching then, not for a new one.
	func allowRetry() {
		queue.async { [self] in
			resetLadder()
		}
	}

	private func resetLadder() {
		restarts = 0
		nextRestart = 0
		stuckDeviceID = nil
	}

	private func tearDown() {
		if session.isRunning {
			session.stopRunning()
		}
		removeObservers()
		session = AVCaptureSession()
		publishSession()
		currentInput = nil
		currentDevice = nil
		sink.stop()
		lastFrameTime = 0
		framesSinceStart = 0
	}

	/// A session can report `isRunning` and deliver nothing, for good, after a Continuity Camera
	/// reconnects under it. Frames are the only honest signal, so restart on their absence.
	private func checkForStall() {
		guard case let .running(name) = state, let device = currentDevice else { return }
		let now = Date.timeIntervalSinceReferenceDate
		let limit = framesSinceStart == 0 ? Self.firstFrameTimeout : Self.stallTimeout
		guard now - lastFrameTime >= limit else {
			restarts = 0
			return
		}
		guard now >= nextRestart else { return }

		guard restarts < Self.maxRestarts else {
			stuckDeviceID = device.uniqueID
			camfeedLog("capture: \(name) gave no frame after \(Self.maxRestarts) restarts, leaving it alone")
			tearDown()
			state = .failed("\(name) is not sending frames")
			return
		}

		restarts += 1
		nextRestart = now + Double(1 << restarts)
		camfeedLog("capture: no frame from \(name) for \(Int(now - lastFrameTime)) s, restarting (\(restarts)/\(Self.maxRestarts))")
		restartSession(device)
	}

	/// A disconnected device never reconnects: the same camera comes back as a new instance, so the
	/// device has to be looked up again rather than reused.
	private func restartSession(_ previous: AVCaptureDevice) {
		let id = previous.uniqueID
		tearDown()
		let cameras = Self.availableCameras()
		guard let device = cameras.first(where: { $0.uniqueID == id }) ?? cameras.first else {
			state = .failed("no camera to start")
			return
		}
		startLocked(device)
	}

	private func requestAccess(_ completion: @escaping (Bool) -> Void) {
		camfeedLog("capture: asking for camera access")
		AVCaptureDevice.requestAccess(for: .video) { granted in
			camfeedLog("capture: camera access granted: \(granted)")
			completion(granted)
		}
	}

	func captureOutput(
		_ output: AVCaptureOutput,
		didOutput sampleBuffer: CMSampleBuffer,
		from connection: AVCaptureConnection
	) {
		guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
		lastFrameTime = Date.timeIntervalSinceReferenceDate
		framesSinceStart += 1
		guard feedsExtension, sink.startIfNeeded() else { return }
		sink.write(pixelBuffer)
	}
}
