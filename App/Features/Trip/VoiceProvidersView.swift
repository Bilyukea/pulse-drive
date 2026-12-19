import SwiftUI

/// Lab: облачный голос и распознавание («Авто → Голос»). По умолчанию Google Cloud, на выбор OpenAI или голос iPhone.
struct VoiceProvidersSection: View {
    @AppStorage(VoiceSettings.voiceProviderKey) private var voiceRaw = VoiceSettings.voiceProvider.rawValue
    @AppStorage(VoiceSettings.recognitionKey) private var recognitionRaw = VoiceSettings.recognition.rawValue
    @AppStorage(VoiceSettings.googleVoiceKey) private var googleVoice = GoogleSpeech.defaultVoice
    @AppStorage(VoiceSettings.openAIVoiceKey) private var openAIVoice = OpenAISpeech.defaultVoice
    @State private var googleKey = ""
    @State private var openAIKey = ""
    @State private var refresh = 0
    @AppStorage(VoiceCommander.autoRouteKey) private var autoRoute = true

    private var voice: VoiceProvider { VoiceProvider(rawValue: voiceRaw) ?? .google }
    private var recognition: RecognitionProvider { RecognitionProvider(rawValue: recognitionRaw) ?? .google }

    var body: some View {
        Section {
            Picker("Голос", selection: $voiceRaw) {
                ForEach(VoiceProvider.allCases) { Text($0.title).tag($0.rawValue) }
            }
            if voice == .google {
                Picker("Голос Google", selection: $googleVoice) {
                    ForEach(GoogleSpeech.voices) { Text($0.title).tag($0.name) }
                }
            }
            if voice == .openai {
                Picker("Голос OpenAI", selection: $openAIVoice) {
                    ForEach(OpenAISpeech.voices) { Text($0.title).tag($0.name) }
                }
            }
            Toggle("«Построй маршрут на …» на экране «Куда едем»", isOn: $autoRoute)
            Picker("Распознавание", selection: $recognitionRaw) {
                ForEach(RecognitionProvider.allCases) { Text($0.title).tag($0.rawValue) }
            }
            Button {
                Speaker.shared.say("Здравствуйте! Слева замок Вавель, резиденция польских королей. "
                                   + "Через двести метров поверните направо, на улицу Прондницкую, дом семьдесят четыре.")
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { refresh += 1 }
            } label: {
                Label("Прослушать", systemImage: "play.circle")
            }
            statusRows
        } header: {
            Text("Облачный голос и распознавание")
        } footer: {
            Text("Голос читает рассказ гида и ответы; предупреждения о камерах звучат голосом iPhone — без задержки. "
                 + "Распознавание: Apple показывает текст на лету и замечает конец фразы, затем запись фразы уходит "
                 + "в выбранное облако (русский, запасной язык — польский, подсказки — названия ваших мест). "
                 + "Нет связи, ключа или ответа за 4 секунды — работает как раньше.")
        }

        Section {
            keyRow(title: "Ключ Google Cloud", service: .google, text: $googleKey)
            keyRow(title: "Ключ OpenAI", service: .openai, text: $openAIKey)
        } header: {
            Text("Ключи")
        } footer: {
            Text("Ключ хранится только в Keychain этого телефона. Google: ключ с доступом к Cloud Text-to-Speech "
                 + "и Speech-to-Text, ограниченный приложением Pulse Drive Lab. OpenAI: ключ API с platform.openai.com "
                 + "(оплачивается отдельно от подписки ChatGPT).")
        }
    }

    @ViewBuilder
    private var statusRows: some View {
        let _ = refresh
        if !PrivacySettings.isEnabled(.cloudVoice), recognition != .apple {
            Text("Облачное распознавание выключено в «Конфиденциальности» — работает Apple на устройстве.")
                .font(.footnote).foregroundStyle(.orange)
        }
        if let problem = Speaker.shared.lastCloudProblem {
            Text("Голос: \(problem)").font(.footnote).foregroundStyle(.red)
        }
        if let problem = VoiceCommander.shared.voice.cloudProblem {
            Text("Распознавание: \(problem)").font(.footnote).foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private func keyRow(title: String, service: CloudKeys.Service, text: Binding<String>) -> some View {
        let _ = refresh
        if CloudKeys.fromBuild(service) {
            LabeledContent(title, value: "из сборки")
        } else if CloudKeys.key(service) != nil {
            HStack {
                LabeledContent(title, value: "сохранён")
                Button("Удалить", role: .destructive) {
                    CloudKeys.save("", for: service)
                    refresh += 1
                }
                .buttonStyle(.borderless)
            }
        } else {
            HStack {
                SecureField(title, text: text)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Сохранить") {
                    CloudKeys.save(text.wrappedValue, for: service)
                    text.wrappedValue = ""
                    refresh += 1
                }
                .buttonStyle(.borderless)
                .disabled(text.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }
}
