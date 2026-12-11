import AVFoundation
import SwiftUI

@main
struct LiveCaptionApp: App {
    init() {
        configureAudioSession()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            // 유튜브 등 다른 앱의 소리 재생을 방해하지 않으면서 백그라운드 PIP를 유지하기 위해 .mixWithOthers 사용
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            // 시뮬레이터나 오디오 세션 전환 중 오류가 나도 앱 실행은 계속 진행
        }
    }
}
