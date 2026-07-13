import MetalKit
import SwiftUI

/// Renders the controller's processed camera frames (live bokeh applied)
/// into an MTKView, aspect-filled.
struct ProcessedPreviewView: UIViewRepresentable {
    let camera: CameraController

    func makeCoordinator() -> Coordinator {
        Coordinator(camera: camera)
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = context.coordinator.device
        view.delegate = context.coordinator
        view.framebufferOnly = false
        view.colorPixelFormat = .bgra8Unorm
        view.preferredFramesPerSecond = 30
        view.backgroundColor = .black
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}

    final class Coordinator: NSObject, MTKViewDelegate {
        let device: MTLDevice
        private let camera: CameraController
        private let commandQueue: MTLCommandQueue
        private let ciContext: CIContext

        init(camera: CameraController) {
            self.camera = camera
            self.device = MTLCreateSystemDefaultDevice()!
            self.commandQueue = device.makeCommandQueue()!
            self.ciContext = CIContext(mtlDevice: device)
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let frame = camera.currentFrame,
                  let drawable = view.currentDrawable,
                  let commandBuffer = commandQueue.makeCommandBuffer() else { return }

            let drawableSize = view.drawableSize
            guard drawableSize.width > 0, drawableSize.height > 0 else { return }

            // Aspect-fill, centered.
            let scale = max(drawableSize.width / frame.extent.width,
                            drawableSize.height / frame.extent.height)
            var image = frame.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            image = image.transformed(by: CGAffineTransform(
                translationX: (drawableSize.width - image.extent.width) / 2 - image.extent.origin.x,
                y: (drawableSize.height - image.extent.height) / 2 - image.extent.origin.y))

            ciContext.render(image,
                             to: drawable.texture,
                             commandBuffer: commandBuffer,
                             bounds: CGRect(origin: .zero, size: drawableSize),
                             colorSpace: CGColorSpaceCreateDeviceRGB())
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }
}
