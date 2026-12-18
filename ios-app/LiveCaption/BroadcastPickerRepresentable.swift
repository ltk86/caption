import ReplayKit
import SwiftUI

struct BroadcastPickerRepresentable: UIViewRepresentable {
    var transparentOverlay: Bool = false

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        picker.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        configurePicker(picker)
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {
        configurePicker(uiView)
    }

    private func configurePicker(_ picker: RPSystemBroadcastPickerView) {
        picker.preferredExtension = CaptionConfig.extensionBundleIdentifier
        picker.showsMicrophoneButton = false

        for subview in picker.subviews {
            if let button = subview as? UIButton {
                if transparentOverlay {
                    button.setImage(nil, for: .normal)
                    button.setTitle(nil, for: .normal)
                    button.backgroundColor = .clear
                    button.tintColor = .clear
                    button.frame = picker.bounds
                    button.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                } else {
                    button.tintColor = .white
                }
            }
        }
    }
}
