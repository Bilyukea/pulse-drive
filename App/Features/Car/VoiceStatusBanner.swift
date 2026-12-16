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

/// Плашка гида: «Ищу интересное…», о чём идёт рассказ. Касание останавливает рассказ.
struct GuideBanner: View {
    @ObservedObject private var guide = TourGuide.shared

    var body: some View {
        if let message = guide.message {
            Label(message, systemImage: guide.isError ? "exclamationmark.circle" : "building.columns.fill")
                .font(.subheadline)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background((guide.isError ? Color.orange : Color.brown).opacity(0.92),
                            in: RoundedRectangle(cornerRadius: 10))
                .foregroundStyle(.white)
                .onTapGesture { guide.stop() }
        }
    }
}
