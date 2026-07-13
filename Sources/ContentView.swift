import SwiftUI

struct ContentView: View {
    @StateObject private var camera = CameraController()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch camera.status {
            case .idle:
                ProgressView()
                    .tint(.white)
            case .denied:
                message("Camera access is denied.\nEnable it in Settings > Privacy > Camera.")
            case .unavailable:
                message("No camera is available on this device.")
            case .running:
                ProcessedPreviewView(camera: camera)
                    .ignoresSafeArea()
                cameraOverlay
            }

            if let image = camera.capturedImage {
                ResultView(image: image) {
                    camera.capturedImage = nil
                }
            }

            if camera.isProcessing {
                ProgressView("Processing…")
                    .padding(24)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .onAppear { camera.start() }
        .onDisappear { camera.stop() }
    }

    private var cameraOverlay: some View {
        VStack {
            HStack {
                Spacer()
                Button {
                    camera.portraitEnabled.toggle()
                } label: {
                    Label(camera.portraitEnabled ? "Portrait On" : "Portrait Off",
                          systemImage: "person.and.background.dotted")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(camera.portraitEnabled ? .yellow : .white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.5), in: Capsule())
                }
                .padding(.top, 8)
                .padding(.trailing, 16)
            }

            Spacer()

            if camera.portraitEnabled {
                depthSlider
                    .padding(.horizontal, 40)
                    .padding(.bottom, 12)
            }

            Button {
                camera.capture()
            } label: {
                ZStack {
                    Circle()
                        .strokeBorder(.white, lineWidth: 4)
                        .frame(width: 76, height: 76)
                    Circle()
                        .fill(.white)
                        .frame(width: 62, height: 62)
                }
            }
            .disabled(camera.isProcessing)
            .padding(.bottom, 32)
        }
    }

    private var depthSlider: some View {
        HStack(spacing: 12) {
            Image(systemName: "f.cursive")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white.opacity(0.8))

            Slider(value: $camera.blurIntensity, in: 0...1)
                .tint(.yellow)

            Image(systemName: "camera.aperture")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.white.opacity(0.8))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.black.opacity(0.4), in: Capsule())
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .multilineTextAlignment(.center)
            .foregroundStyle(.white)
            .padding()
    }
}

/// Full-screen view of the captured portrait with save / retake actions.
struct ResultView: View {
    let image: UIImage
    let onRetake: () -> Void

    @State private var saved = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .ignoresSafeArea()

            VStack {
                Spacer()
                HStack(spacing: 28) {
                    Button("Retake", action: onRetake)
                        .buttonStyle(.bordered)
                        .tint(.white)

                    ShareLink(
                        item: Image(uiImage: image),
                        preview: SharePreview("Portrait", image: Image(uiImage: image))
                    ) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)

                    Button(saved ? "Saved ✓" : "Save") {
                        UIImageWriteToSavedPhotosAlbum(image, nil, nil, nil)
                        saved = true
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(saved)
                }
                .padding(.bottom, 32)
            }
        }
    }
}

#Preview {
    ContentView()
}
