import SwiftUI

struct SpeechControls: ViewModifier {
    @ObservedObject var service: TextToSpeechService

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom) {
                if service.state != .idle {
                    HStack {
                        if service.state == .preparing {
                            ProgressView()
                            Text("Preparing AI voice…")
                        } else {
                            Label("AI voice", systemImage: "waveform")
                        }
                        Spacer()
                        Button("Stop", systemImage: "stop.fill") { service.stop() }
                            .buttonStyle(.bordered)
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .background(.regularMaterial)
                }
            }
            .alert("Speech playback", isPresented: Binding(
                get: { service.errorMessage != nil },
                set: { if !$0 { service.errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { service.errorMessage = nil }
            } message: {
                Text(service.errorMessage ?? "")
            }
            .onDisappear { service.stop() }
    }
}
