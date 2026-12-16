import SwiftUI

/// Плашка голосового помощника: «Слушаю…», распознанный текст, «Думаю…», ответ.
struct VoiceStatusBanner: View {
    @ObservedObject private var voice = VoiceCommander.shared

    var body: some View {
        VStack(spacing: 6) {
            if voice.isListening {
                row(voice.transcript.isEmpty ? "Слушаю… например, «поехали домой»" : voice.transcript,
                    icon: "waveform", color: .blue)
            } else if case .thinking(let text) = voice.phase {
                row("«\(text)» — разбираю…", icon: "sparkles", color: .indigo)
            }
            if let message = voice.message {
                row(message, icon: voice.isError ? "exclamationmark.circle" : "checkmark.circle",
                    color: voice.isError ? .orange : .green)
            }
        }
        .animation(.default, value: voice.message)
        .animation(.default, value: voice.phase)
    }

    private func row(_ text: String, icon: String, color: Color) -> some View {
        Label(text, systemImage: icon)
            .font(.subheadline)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.9), in: RoundedRectangle(cornerRadius: 10))
            .foregroundStyle(.white)
    }
}
