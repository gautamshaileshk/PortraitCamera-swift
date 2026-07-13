import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit
import Vision

final class CameraController: NSObject, ObservableObject {

    enum Status {
        case idle
        case running
        case denied
        case unavailable
    }

    @Published var status: Status = .idle
    @Published var capturedImage: UIImage?
    @Published var isProcessing = false
    @Published var depthSupported = false
    @Published var portraitEnabled = true

    // Bokeh strength, 0 (subtle) … 1 (strong), driven by the UI slider.
    @Published var blurIntensity: Double = 0.5

    // Live radius is in preview pixels; the still radius scales with the photo
    // width so the effect looks the same at full resolution.
    private var liveBlurRadius: Double { 4 + blurIntensity * 26 }
    private func stillBlurRadius(for width: Double) -> Double {
        width * (0.002 + blurIntensity * 0.014)
    }

    let session = AVCaptureSession()

    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()

    private let sessionQueue = DispatchQueue(label: "in.4brains.portraitcamera.session")
    private let videoQueue = DispatchQueue(label: "in.4brains.portraitcamera.video")
    private let ciContext = CIContext()

    private var captureDevice: AVCaptureDevice?
    private var isFrontCamera = false
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?

    private let rotationLock = NSLock()
    private var _previewOrientation: CGImagePropertyOrientation = .up
    private var previewOrientation: CGImagePropertyOrientation {
        rotationLock.lock()
        defer { rotationLock.unlock() }
        return _previewOrientation
    }

    // Fallback only: on cameras without depth, isolate a single subject with
    // Vision instance segmentation so the effect still works.
    private let personRequest = VNGeneratePersonInstanceMaskRequest()

    // Latest preview frame (already portrait-processed when the effect is on),
    // consumed by the Metal preview view on its draw loop.
    private let frameLock = NSLock()
    private var _currentFrame: CIImage?
    var currentFrame: CIImage? {
        frameLock.lock()
        defer { frameLock.unlock() }
        return _currentFrame
    }

    // MARK: - Lifecycle

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            sessionQueue.async { self.configureAndRun() }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                if granted {
                    self.sessionQueue.async { self.configureAndRun() }
                } else {
                    DispatchQueue.main.async { self.status = .denied }
                }
            }
        default:
            status = .denied
        }
    }

    func stop() {
        sessionQueue.async {
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    private func configureAndRun() {
        if session.inputs.isEmpty {
            // Prefer the TrueDepth front camera (real depth + portrait matte);
            // fall back to any available camera — the effect still works there
            // via Vision segmentation.
            let device = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(for: .video)

            guard let device, let input = try? AVCaptureDeviceInput(device: device) else {
                DispatchQueue.main.async { self.status = .unavailable }
                return
            }

            session.beginConfiguration()
            session.sessionPreset = .photo
            guard session.canAddInput(input),
                  session.canAddOutput(photoOutput),
                  session.canAddOutput(videoOutput) else {
                session.commitConfiguration()
                DispatchQueue.main.async { self.status = .unavailable }
                return
            }
            session.addInput(input)
            session.addOutput(photoOutput)
            captureDevice = device
            configureFocusAndExposure(device)

            // The .photo preset delivers depth + portrait matte for stills on
            // TrueDepth/dual cameras, which drives the real depth-based Portrait
            // on the captured photo (no format switch needed).
            photoOutput.isDepthDataDeliveryEnabled = photoOutput.isDepthDataDeliverySupported
            photoOutput.isPortraitEffectsMatteDeliveryEnabled = photoOutput.isPortraitEffectsMatteDeliverySupported

            // Capture stills at the sensor's full resolution, prioritizing
            // quality over shutter speed.
            photoOutput.maxPhotoQualityPrioritization = .quality
            if let maxDimensions = device.activeFormat.supportedMaxPhotoDimensions.max(by: {
                $0.width * $0.height < $1.width * $1.height
            }) {
                photoOutput.maxPhotoDimensions = maxDimensions
            }

            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
            session.addOutput(videoOutput)

            // Selfie mirroring is done in display space (on the composited
            // frame), so keep the connection un-mirrored — connection-level
            // mirroring is in sensor space and, combined with the upright
            // rotation, would flip the wrong axis.
            if let connection = videoOutput.connection(with: .video),
               connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
            isFrontCamera = device.position == .front

            session.commitConfiguration()
        }

        session.startRunning()

        let depth = photoOutput.isDepthDataDeliverySupported
            || photoOutput.isPortraitEffectsMatteDeliveryEnabled
        DispatchQueue.main.async {
            self.setUpRotationCoordinator()
            self.depthSupported = depth
            self.status = .running
        }
    }

    /// Keeps the subject sharp: without this the device can sit on a stale,
    /// locked focus/exposure, which reads as an all-over "blurry" image. Uses
    /// continuous auto so it re-focuses as the subject moves, plus smooth
    /// autofocus (gentler racking, better for faces).
    private func configureFocusAndExposure(_ device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isSmoothAutoFocusSupported {
                device.isSmoothAutoFocusEnabled = true
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            // Re-focus/expose on the center as the scene changes.
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
            }
            device.isSubjectAreaChangeMonitoringEnabled = true
            device.unlockForConfiguration()
        } catch {
            // Non-fatal: fall back to the device's default focus/exposure.
        }
    }

    /// Keeps the preview frames and the photo connection upright as the iPad
    /// rotates. Must be created on the main thread — it tracks UIKit
    /// interface orientation.
    private func setUpRotationCoordinator() {
        guard rotationCoordinator == nil, let device = captureDevice else { return }
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        rotationCoordinator = coordinator
        rotationObservation = coordinator.observe(
            \.videoRotationAngleForHorizonLevelPreview,
            options: [.initial, .new]
        ) { [weak self] coordinator, _ in
            self?.setPreviewRotation(270)
        }
    }

    // The coordinator's angle is the counterclockwise rotation the frames
    // need to appear upright: 90 maps to EXIF .left (90° CCW) and 270 to
    // .right (90° CW).
    private func setPreviewRotation(_ angle: CGFloat) {
        let orientation: CGImagePropertyOrientation
        switch angle {
        case 90: orientation = .left
        case 180: orientation = .down
        case 270: orientation = .right
        default: orientation = .up
        }
        rotationLock.lock()
        _previewOrientation = orientation
        rotationLock.unlock()
    }

    // MARK: - Capture

    func capture() {
        sessionQueue.async {
            let settings: AVCapturePhotoSettings
            if self.photoOutput.availablePhotoCodecTypes.contains(.hevc) {
                settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            } else {
                settings = AVCapturePhotoSettings()
            }
            settings.isDepthDataDeliveryEnabled = self.photoOutput.isDepthDataDeliveryEnabled
            settings.isPortraitEffectsMatteDeliveryEnabled = self.photoOutput.isPortraitEffectsMatteDeliveryEnabled
            settings.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions
            settings.photoQualityPrioritization = .quality

            if let connection = self.photoOutput.connection(with: .video),
               let coordinator = self.rotationCoordinator {
                let angle = coordinator.videoRotationAngleForHorizonLevelCapture
                if connection.isVideoRotationAngleSupported(angle) {
                    connection.videoRotationAngle = angle
                }
            }

            DispatchQueue.main.async { self.isProcessing = true }
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    // MARK: - Depth-of-field (real Portrait)

    /// Graduated depth-of-field, the way the device's Portrait mode works:
    /// pixels at the subject's focal plane stay sharp and everything farther
    /// blurs progressively. `disparity` and the optional `matte` must already
    /// be oriented to match `image`.
    private func applyDepthOfField(to image: CIImage,
                                   disparity: CIImage,
                                   focus: Float,
                                   far: Float,
                                   matte: CIImage?,
                                   maxRadius: Double) -> CIImage {
        // Stretch the low-res depth map up to the image so the blur mask maps 1:1.
        let sx = image.extent.width / disparity.extent.width
        let sy = image.extent.height / disparity.extent.height
        let scaledDisparity = disparity.transformed(by: CGAffineTransform(scaleX: sx, y: sy))

        // amount = clamp( gain·(focus − disparity), 0, 1 ): 0 at the subject
        // plane, ramping to 1 at the far background. (Closer disparity = nearer.)
        let gain = CGFloat(1.0 / Double(max(focus - far, 0.0001)))
        let bias = CGFloat(focus) * gain
        var mask = scaledDisparity.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: -gain, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: -gain, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: -gain, y: 0, z: 0, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 1),
        ])
        mask = mask.applyingFilter("CIColorClamp", parameters: [
            "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1),
        ])

        // Where the hardware matte is confident it's the subject, force the
        // blur amount to zero so edges (hair, shoulders) stay crisp.
        if let matte {
            let mx = image.extent.width / matte.extent.width
            let my = image.extent.height / matte.extent.height
            let scaledMatte = matte.transformed(by: CGAffineTransform(scaleX: mx, y: my))
            let keepSharp = scaledMatte.applyingFilter("CIColorInvert")   // subject → 0
            mask = mask.applyingFilter("CIMultiplyCompositing", parameters: [
                kCIInputBackgroundImageKey: keepSharp,
            ])
        }

        return image
            .clampedToExtent()
            .applyingFilter("CIMaskedVariableBlur", parameters: [
                "inputMask": mask,
                kCIInputRadiusKey: maxRadius,
            ])
            .cropped(to: image.extent)
    }

    /// Reads a DisparityFloat32 map on the CPU and returns the subject's focal
    /// disparity (average over the central region) and the farthest (smallest)
    /// disparity. Returns nil when there isn't enough depth spread to matte.
    private func disparityStats(_ pixelBuffer: CVPixelBuffer) -> (focus: Float, far: Float)? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)

        let cx0 = width * 3 / 8, cx1 = width * 5 / 8
        let cy0 = height * 3 / 8, cy1 = height * 5 / 8

        var minV = Float.greatestFiniteMagnitude
        var centerSum: Float = 0
        var centerCount = 0

        for y in stride(from: 0, to: height, by: 2) {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float32.self)
            for x in stride(from: 0, to: width, by: 2) {
                let v = row[x]
                if v.isNaN || v <= 0 { continue }
                if v < minV { minV = v }
                if x >= cx0, x < cx1, y >= cy0, y < cy1 {
                    centerSum += v
                    centerCount += 1
                }
            }
        }

        guard centerCount > 0 else { return nil }
        let focus = centerSum / Float(centerCount)
        guard focus - minV > 0.01 else { return nil }   // subject ≈ background: skip
        return (focus, minV)
    }

    // MARK: - Vision fallback (no-depth devices)

    /// Keeps the subject (bright mask) sharp and blurs the rest. Used only when
    /// the camera can't provide depth.
    private func applyBokeh(to image: CIImage, mask: CIImage, radius: Double) -> CIImage {
        let scaleX = image.extent.width / mask.extent.width
        let scaleY = image.extent.height / mask.extent.height
        let scaledMask = mask.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))

        let background = image
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: ["inputRadius": radius])
            .cropped(to: image.extent)

        return image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: background,
            kCIInputMaskImageKey: scaledMask,
        ])
    }

    /// Runs person-instance segmentation and returns a scaled mask covering
    /// only the dominant (largest) person, or nil when no one is in frame.
    private func dominantPersonMask(handler: VNImageRequestHandler,
                                    request: VNGeneratePersonInstanceMaskRequest) -> CVPixelBuffer? {
        guard (try? handler.perform([request])) != nil,
              let observation = request.results?.first,
              !observation.allInstances.isEmpty else { return nil }

        let instances = IndexSet(integer: dominantInstance(in: observation))
        return try? observation.generateScaledMaskForImage(forInstances: instances, from: handler)
    }

    /// Index of the person instance covering the most pixels in the low-res
    /// instance map. Picks the sole subject to keep sharp when several people
    /// are present.
    private func dominantInstance(in observation: VNInstanceMaskObservation) -> Int {
        let instances = observation.allInstances
        guard let first = instances.first else { return 0 }
        if instances.count == 1 { return first }

        let mask = observation.instanceMask
        CVPixelBufferLockBaseAddress(mask, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(mask, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(mask) else { return first }

        let width = CVPixelBufferGetWidth(mask)
        let height = CVPixelBufferGetHeight(mask)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(mask)
        let pixels = base.assumingMemoryBound(to: UInt8.self)

        var counts: [Int: Int] = [:]
        for y in 0..<height {
            let row = y * bytesPerRow
            for x in 0..<width {
                let index = Int(pixels[row + x])
                if index != 0 { counts[index, default: 0] += 1 }
            }
        }
        return counts.max { $0.value < $1.value }?.key ?? first
    }

    /// Single-subject mask in the raw buffer's coordinate space (the caller
    /// orients it to match the frame).
    private func personMask(in pixelBuffer: CVPixelBuffer) -> CIImage? {
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
        guard let mask = dominantPersonMask(handler: handler, request: personRequest) else {
            return nil
        }
        return CIImage(cvPixelBuffer: mask)
    }

    /// Mirrors the composite for the front camera (selfie preview) and stores it.
    private func publish(_ image: CIImage) {
        let frame = isFrontCamera
            ? image.transformed(by: CGAffineTransform(scaleX: -1, y: 1))
            : image
        frameLock.lock()
        _currentFrame = frame
        frameLock.unlock()
    }
}

// MARK: - Live preview (Vision single-subject segmentation)

extension CameraController: AVCaptureVideoDataOutputSampleBufferDelegate {

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let orientation = previewOrientation
        let frame = CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)

        // The mask is generated in the raw buffer's space then oriented the same
        // way as the frame, so the sharp cutout lands precisely on the subject.
        if portraitEnabled, let mask = personMask(in: pixelBuffer)?.oriented(orientation) {
            publish(applyBokeh(to: frame, mask: mask, radius: liveBlurRadius))
        } else {
            publish(frame)
        }
    }
}

// MARK: - Still capture

extension CameraController: AVCapturePhotoCaptureDelegate {

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        var result: UIImage?

        if error == nil,
           let imageData = photo.fileDataRepresentation(),
           let rawImage = CIImage(data: imageData) {
            let exifValue = photo.metadata[kCGImagePropertyOrientation as String] as? UInt32 ?? 1
            let orientation = CGImagePropertyOrientation(rawValue: exifValue) ?? .up
            let image = rawImage.oriented(orientation)

            if portraitEnabled, let output = portraitStill(from: photo, image: image, orientation: orientation) {
                if let cgImage = ciContext.createCGImage(output, from: output.extent) {
                    result = UIImage(cgImage: cgImage)
                }
            }
            if result == nil {
                // No depth/person available — keep the plain photo.
                result = UIImage(data: imageData)
            }
        }

        DispatchQueue.main.async {
            self.isProcessing = false
            self.capturedImage = result
        }
    }

    /// Portrait for the still. Mirrors the live preview's single-subject
    /// behaviour: only the dominant (front) person stays sharp, so other people
    /// in the frame are blurred with the background instead of all staying in
    /// focus — the hardware portrait matte can't do this because it covers
    /// *every* person. When there's a lone subject we still prefer the real
    /// depth map for a graduated background falloff.
    private func portraitStill(from photo: AVCapturePhoto,
                               image: CIImage,
                               orientation: CGImagePropertyOrientation) -> CIImage? {
        let radius = stillBlurRadius(for: image.extent.width)

        // Single-subject segmentation, exactly as the live feed uses it. Running
        // this also tells us how many people are in frame.
        let handler = VNImageRequestHandler(ciImage: image, options: [:])
        let request = VNGeneratePersonInstanceMaskRequest()
        let dominantMask = dominantPersonMask(handler: handler, request: request)
            .map { CIImage(cvPixelBuffer: $0) }
        let personCount = request.results?.first?.allInstances.count ?? 0

        // Lone subject (or a scene with no people): use real depth when present
        // for the graduated Portrait falloff; the hardware matte keeps edges crisp.
        if personCount <= 1,
           let depthData = photo.depthData?.applyingExifOrientation(orientation) {
            let converted = depthData.converting(toDepthDataType: kCVPixelFormatType_DisparityFloat32)
            if let stats = disparityStats(converted.depthDataMap) {
                let disparity = CIImage(cvPixelBuffer: converted.depthDataMap)
                var matteImage: CIImage?
                if let matte = photo.portraitEffectsMatte?.applyingExifOrientation(orientation) {
                    matteImage = CIImage(cvPixelBuffer: matte.mattingImage)
                }
                return applyDepthOfField(to: image, disparity: disparity,
                                         focus: stats.focus, far: stats.far,
                                         matte: matteImage, maxRadius: radius)
            }
        }

        // Multiple people (or no usable depth): keep only the front person sharp.
        if let dominantMask {
            return applyBokeh(to: image, mask: dominantMask, radius: radius)
        }

        // No person detected but a matte exists — keep the plain matte bokeh.
        if let matte = photo.portraitEffectsMatte?.applyingExifOrientation(orientation) {
            return applyBokeh(to: image, mask: CIImage(cvPixelBuffer: matte.mattingImage), radius: radius)
        }
        return nil
    }
}
