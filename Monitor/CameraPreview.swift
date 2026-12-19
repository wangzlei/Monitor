import AVFoundation
import AVKit
import SwiftUI

#if os(iOS)
struct CameraPreview: UIViewRepresentable {
    let camera: CameraModel
    let showPip: Bool

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        let pipLayer = AVCaptureVideoPreviewLayer()

        override init(frame: CGRect) {
            super.init(frame: frame)
            previewLayer.videoGravity = .resizeAspect
            pipLayer.videoGravity = .resizeAspectFill
            pipLayer.cornerRadius = 10
            pipLayer.masksToBounds = true
            pipLayer.borderColor = UIColor.white.withAlphaComponent(0.6).cgColor
            pipLayer.borderWidth = 1
            pipLayer.isHidden = true
            layer.addSublayer(pipLayer)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layoutSubviews() {
            super.layoutSubviews()

            let width = bounds.width * 0.28
            let height = width * 16 / 9
            pipLayer.frame = CGRect(x: bounds.width - width - 16,
                                    y: 16,
                                    width: width, height: height)
        }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        camera.registerPreview(main: view.previewLayer, pip: view.pipLayer)
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        uiView.pipLayer.isHidden = !showPip
    }
}
#else
struct CameraPreview: NSViewRepresentable {
    let camera: CameraModel
    let showPip: Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVCaptureVideoPreviewLayer()
        layer.videoGravity = .resizeAspect
        view.layer = layer
        view.wantsLayer = true
        camera.registerPreview(main: layer, pip: nil)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
#endif
