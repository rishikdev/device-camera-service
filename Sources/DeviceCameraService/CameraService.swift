// The Swift Programming Language
// https://docs.swift.org/swift-book

import AVFoundation
import SwiftUI
import UIKit

/// A hardware-accelerated service responsible for managing physical iOS camera devices.
/// Handles virtual lens abstraction, automatic focus coordination, and thread-safe session execution.
@MainActor
@Observable
public class CameraService: NSObject {
    
    /// The underlying AVFoundation pipeline coordinating the hardware.
    public let session = AVCaptureSession()
    
    /// The most recently captured full-resolution image.
    public var capturedImage: UIImage? = nil
    
    /// A dynamically generated array of optical lenses available on the current physical device.
    public private(set) var availableLenses: [VirtualLens] = []
    
    /// The currently active optical lens.
    public var activeLens: VirtualLens?
    
    /// The flash mode applied to the next photo capture.
    public var flashMode: CameraFlashMode = .auto
    
    /// The current exact hardware zoom multiplier.
    public var currentZoomFactor: CGFloat = 1.0
    
    /// The hardware zoom multiplier that corresponds to the standard "1x" wide lens.
    public private(set) var baseZoomFactor: CGFloat = 1.0
    
    private var gestureZoomFactor: CGFloat = 1.0
    private var absoluteMaxZoom: CGFloat = 10.0
    
    private var videoInput: AVCaptureDeviceInput?
    private let photoOutput = AVCapturePhotoOutput()
    private var currentPosition: AVCaptureDevice.Position = .back
    
    /// Serialises every call on `session` (configuring, starting and stopping it), so they can never interleave.
    /// AVFoundation throws if `startRunning()` runs while a configuration is still open.
    private let sessionQueue = DispatchQueue(label: "DeviceCameraService.session")
    
    // Rotation handling: keeps the preview and captured photos level as the device or window rotates.
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservations: [NSKeyValueObservation] = []
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var captureRotationAngle: CGFloat = 0
    
    public override init() { super.init() }
    
    /// Requests user permissions and configures the physical hardware session.
    /// - Throws: `CameraError` if permissions are denied or hardware cannot be locked.
    public func startCamera() async throws {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        if status == .notDetermined {
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard granted else { throw CameraError.permissionDenied }
        } else if status != .authorized {
            throw CameraError.permissionDenied
        }
        
        try await configureSession()
    }
    
    /// Safely powers down the camera hardware and releases background threads.
    /// This should be called when the camera view disappears to preserve battery.
    public func stopCamera() {
        let work = SessionWork(session: session, photoOutput: photoOutput)
        sessionQueue.async {
            work.stop()
        }
    }
    
    private func configureSession() async throws {
        let device = try findBestCamera(for: currentPosition)
        
        guard let input = try? AVCaptureDeviceInput(device: device) else {
            throw CameraError.deviceUnavailable
        }
        
        let work = SessionWork(session: session, photoOutput: photoOutput, oldInput: videoInput, newInput: input)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sessionQueue.async {
                continuation.resume(with: Result { try work.configureAndStart() })
            }
        }
        self.videoInput = input
        
        mapVirtualLenses(for: device)
        startObservingRotation(for: device)
    }
    
    private func findBestCamera(for position: AVCaptureDevice.Position) throws -> AVCaptureDevice {
        if position == .front {
            guard let front = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) else {
                throw CameraError.deviceUnavailable
            }
            return front
        }
        
        let deviceTypes: [AVCaptureDevice.DeviceType] = [
            .builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera
        ]
        
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: deviceTypes, mediaType: .video, position: .back)
        guard let bestDevice = discovery.devices.first else {
            throw CameraError.deviceUnavailable
        }
        return bestDevice
    }
    
    private func mapVirtualLenses(for device: AVCaptureDevice) {
        var lenses: [VirtualLens] = []
        
        if device.deviceType == .builtInTripleCamera || device.deviceType == .builtInDualWideCamera {
            lenses.append(VirtualLens(name: "0.5x", zoomFactor: 1.0))
            let switchovers = device.virtualDeviceSwitchOverVideoZoomFactors
            if switchovers.count > 0 {
                lenses.append(VirtualLens(name: "1x", zoomFactor: CGFloat(switchovers[0].floatValue)))
            }
            if switchovers.count > 1 {
                let teleRatio = Int(round(switchovers[1].floatValue / switchovers[0].floatValue))
                lenses.append(VirtualLens(name: "\(teleRatio)x", zoomFactor: CGFloat(switchovers[1].floatValue)))
            }
        } else if device.deviceType == .builtInDualCamera {
            lenses.append(VirtualLens(name: "1x", zoomFactor: 1.0))
            let switchovers = device.virtualDeviceSwitchOverVideoZoomFactors
            if switchovers.count > 0 {
                let teleRatio = Int(round(switchovers[0].floatValue))
                lenses.append(VirtualLens(name: "\(teleRatio)x", zoomFactor: CGFloat(switchovers[0].floatValue)))
            }
        } else {
            lenses.append(VirtualLens(name: "1x", zoomFactor: 1.0))
        }
        
        self.availableLenses = lenses
        let default1x = lenses.first(where: { $0.name == "1x" }) ?? lenses.first
        self.baseZoomFactor = default1x?.zoomFactor ?? 1.0
        
        self.activeLens = default1x
        self.currentZoomFactor = self.baseZoomFactor
        self.gestureZoomFactor = self.baseZoomFactor
        
        let oemMaxUserZoom: CGFloat = 5.0
        self.absoluteMaxZoom = min(oemMaxUserZoom * self.baseZoomFactor, device.activeFormat.videoMaxZoomFactor)
        
        try? setHardwareZoom(to: self.currentZoomFactor)
    }
    
    /// Triggers the active hardware to capture a high-resolution photo.
    public func takePhoto() {
        if let connection = photoOutput.connection(with: .video),
           connection.isVideoRotationAngleSupported(captureRotationAngle) {
            connection.videoRotationAngle = captureRotationAngle
        }
        
        let settings = AVCapturePhotoSettings()
        if photoOutput.supportedFlashModes.contains(flashMode.avFlashMode) {
            settings.flashMode = flashMode.avFlashMode
        }
        photoOutput.capturePhoto(with: settings, delegate: self)
    }
    
    /// Cycles the current flash mode (Auto -> On -> Off).
    public func toggleFlash() {
        switch flashMode {
        case .auto: flashMode = .on
        case .on: flashMode = .off
        case .off: flashMode = .auto
        }
    }
    
    /// Toggles the hardware session between the front and rear camera modules.
    public func switchCamera() throws {
        let newPosition: AVCaptureDevice.Position = currentPosition == .back ? .front : .back
        // Fail straight away if there's no camera to switch to; the session itself is reconfigured on its queue.
        _ = try findBestCamera(for: newPosition)
        currentPosition = newPosition
        Task {
            try? await configureSession()
        }
    }
    
    /// Seamlessly jumps to the next available physical optical lens.
    public func cycleLens() throws {
        guard availableLenses.count > 1, let active = activeLens, let currentIndex = availableLenses.firstIndex(of: active) else { return }
        let nextIndex = (currentIndex + 1) % availableLenses.count
        let nextLens = availableLenses[nextIndex]
        self.gestureZoomFactor = nextLens.zoomFactor
        try setHardwareZoom(to: nextLens.zoomFactor)
    }
    
    /// Applies a continuous digital zoom delta, factoring in magnetic snap physics for optical thresholds.
    /// - Parameter factor: The pinch magnification delta to apply.
    public func zoom(with factor: CGFloat) throws {
        gestureZoomFactor = max(1.0, min(gestureZoomFactor * factor, absoluteMaxZoom))
        var hardwareZoomToApply = gestureZoomFactor
        
        for lens in availableLenses {
            let lowerBound = lens.zoomFactor * 0.97
            let upperBound = lens.zoomFactor * 1.03
            if gestureZoomFactor >= lowerBound && gestureZoomFactor <= upperBound {
                hardwareZoomToApply = lens.zoomFactor
                break
            }
        }
        try setHardwareZoom(to: hardwareZoomToApply)
    }
    
    private func setHardwareZoom(to factor: CGFloat) throws {
        guard let device = videoInput?.device else { return }
        do {
            try device.lockForConfiguration()
            device.videoZoomFactor = factor
            currentZoomFactor = factor
            if let matchedLens = availableLenses.last(where: { factor >= $0.zoomFactor }) {
                activeLens = matchedLens
            }
            device.unlockForConfiguration()
        } catch {
            throw CameraError.configurationLockFailed(error.localizedDescription)
        }
    }
    
    /// Directs the physical optical lens to focus and expose on a specific sensor coordinate.
    /// - Parameter point: A normalised coordinate (0.0 to 1.0) relative to the sensor geometry.
    public func focus(at point: CGPoint) throws {
        guard let device = videoInput?.device else { return }
        do {
            try device.lockForConfiguration()
            if device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.autoFocus) {
                device.focusPointOfInterest = point
                device.focusMode = .autoFocus
            }
            if device.isExposurePointOfInterestSupported && device.isExposureModeSupported(.autoExpose) {
                device.exposurePointOfInterest = point
                device.exposureMode = .autoExpose
            }
            device.isSubjectAreaChangeMonitoringEnabled = true
            device.unlockForConfiguration()
        } catch {
            throw CameraError.configurationLockFailed(error.localizedDescription)
        }
    }
}

// MARK: - Session queue
/// The session work that runs on `CameraService.sessionQueue`. AVFoundation's objects aren't `Sendable`,
/// so this carries them to the queue; they're only touched there while it runs.
private final class SessionWork: @unchecked Sendable {
    let session: AVCaptureSession
    let photoOutput: AVCapturePhotoOutput
    let oldInput: AVCaptureDeviceInput?
    let newInput: AVCaptureDeviceInput?
    
    init(session: AVCaptureSession, photoOutput: AVCapturePhotoOutput,
         oldInput: AVCaptureDeviceInput? = nil, newInput: AVCaptureDeviceInput? = nil) {
        self.session = session
        self.photoOutput = photoOutput
        self.oldInput = oldInput
        self.newInput = newInput
    }
    
    func configureAndStart() throws {
        session.beginConfiguration()
        
        if session.canSetSessionPreset(.photo) {
            session.sessionPreset = .photo
        }
        
        if let oldInput {
            session.removeInput(oldInput)
        }
        
        guard let newInput, session.canAddInput(newInput) else {
            // Put the previous camera back so the session stays usable.
            if let oldInput, session.canAddInput(oldInput) {
                session.addInput(oldInput)
            }
            session.commitConfiguration()
            throw CameraError.configurationFailed
        }
        session.addInput(newInput)
        
        if session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
        }
        
        session.commitConfiguration()
        
        // Only once the configuration is committed, and on the same queue, so the two can't overlap.
        if !session.isRunning {
            session.startRunning()
        }
    }
    
    func stop() {
        if session.isRunning {
            session.stopRunning()
        }
    }
}

// MARK: - Rotation
extension CameraService {
    /// Called by `CameraPreview` so the preview angle accounts for where the layer sits in the interface.
    func attachPreviewLayer(_ layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        if let device = videoInput?.device {
            startObservingRotation(for: device)
        }
    }
    
    /// A coordinator binds to one device, so this creates a new one whenever the camera changes.
    private func startObservingRotation(for device: AVCaptureDevice) {
        rotationObservations.forEach { $0.invalidate() }
        rotationObservations.removeAll()
        
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        rotationCoordinator = coordinator
        
        // Apply the current angles; key-value observation only reports later changes.
        applyPreviewRotation(coordinator.videoRotationAngleForHorizonLevelPreview)
        captureRotationAngle = coordinator.videoRotationAngleForHorizonLevelCapture
        
        // The coordinator delivers its updates on the main queue.
        rotationObservations.append(
            coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: .new) { [weak self] _, change in
                guard let angle = change.newValue else { return }
                MainActor.assumeIsolated { self?.applyPreviewRotation(angle) }
            }
        )
        rotationObservations.append(
            coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: .new) { [weak self] _, change in
                guard let angle = change.newValue else { return }
                MainActor.assumeIsolated { self?.captureRotationAngle = angle }
            }
        )
    }
    
    private func applyPreviewRotation(_ angle: CGFloat) {
        guard let connection = previewLayer?.connection,
              connection.isVideoRotationAngleSupported(angle) else { return }
        connection.videoRotationAngle = angle
    }
}

extension CameraService: AVCapturePhotoCaptureDelegate {
    nonisolated public func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let data = photo.fileDataRepresentation(), let image = UIImage(data: data) {
            Task { @MainActor [weak self] in self?.capturedImage = image }
        }
    }
}
