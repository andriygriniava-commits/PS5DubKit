import SwiftUI
import Translation
import UIKit

/// Invisible helper: when a language pack is needed it shows Apple's own download dialog.
/// Put it anywhere on the dubbing screen.
public struct DubbingLanguagePackHost: View {

	@ObservedObject private var dub = DubbingController.shared

	public init() {}

	public var body: some View {
		if #available(iOS 18.0, *) {
			Host(request: dub.languagePackRequest)
		} else {
			Color.clear.frame(width: 0, height: 0)
		}
	}

	@available(iOS 18.0, *)
	private struct Host: View {
		let request: LanguagePackRequest?
		@State private var configuration: TranslationSession.Configuration?

		var body: some View {
			Color.clear
				.frame(width: 0, height: 0)
				.onChange(of: request) { _, new in
					guard let new else { return }
					configuration = TranslationSession.Configuration(source: Locale.Language(identifier: new.source),
					                                                 target: TargetLanguage.language)
				}
				.translationTask(configuration) { session in
					do { try await session.prepareTranslation() } catch { }
					await MainActor.run {
						configuration = nil
						DubbingController.shared.languagePackFinished()
					}
				}
		}
	}
}

/// Settings: only the optional Gemini key and a voice check.
public struct DubbingSettingsPage: View {

	@ObservedObject private var dub = DubbingController.shared
	@State private var checking = false

	public init() {}

	public var body: some View {
		Form {
			Section {
				Picker(tr("Language", "Мова"), selection: $dub.targetLanguage) {
					Text(tr("System language", "Мова системи") + " (" + (Locale.current.localizedString(forLanguageCode: TargetLanguage.systemCode) ?? TargetLanguage.systemCode) + ")")
						.tag(TargetLanguage.systemChoice)
					ForEach(dubbingTargetLanguages) { language in
						Text(language.name).tag(language.id)
					}
				}
			} header: {
				Text(tr("Language of translation and voice", "Мова перекладу й озвучування"))
			} footer: {
				Text(tr("Subtitles are translated into this language and spoken in it. If the subtitles are already in it, they are just spoken.",
				        "Субтитри перекладаються цією мовою й нею озвучуються. Якщо субтитри вже цією мовою, вони просто озвучуються.")
				     + "\n\n"
				     + tr("You can change the voice or add new ones in the phone's Settings: Accessibility > Read & Speak (Spoken Content on older iOS) > Voices. Some App Store apps provide additional voices.",
				          "Голос можна змінити або додати нові: Параметри → Доступність → Читання і мовлення → Голоси. Додаткові голоси дають деякі додатки з App Store."))
			}

			Section {
				SecureField(tr("Gemini API key", "Ключ Gemini API"), text: $dub.apiKey)
					.textInputAutocapitalization(.never)
					.autocorrectionDisabled()
				Button(checking ? tr("Checking...", "Перевірка...") : tr("Check key", "Перевірити ключ")) {
					checking = true
					dub.validateKey { checking = false }
				}
				.disabled(checking || !dub.hasGeminiKey)
				if dub.hasGeminiKey {
					Text(dub.keyStatus)
						.font(.footnote)
						.foregroundStyle(dub.keyOK ? Color.green : Color.orange)
				}
				Toggle(tr("Translate with Gemini", "Переклад через Gemini"), isOn: $dub.useGeminiTranslation)
					.disabled(!dub.hasGeminiKey)
			} header: {
				Text(tr("Gemini (optional): better translation and voice", "Gemini (необов'язково): кращий переклад і озвучування"))
			} footer: {
				Text(tr("Gemini gives a better translation and voice. It needs a Google key, and the free daily limit is small, so the phone takes over when it runs out.",
				        "Gemini дає кращий переклад і озвучування. Потрібен ключ Google; безкоштовний ліміт обмежений, тому коли він закінчується, працює телефон.")
				     + "\n\n"
				     + tr("The two switches work independently. Off: the translation is done on your phone, offline. On: Gemini translates, and the phone does it if Gemini is unavailable.",
				          "Два перемикачі працюють незалежно. Вимкнено: переклад робить сам телефон, без інтернету. Увімкнено: перекладає Gemini, а якщо він недоступний, то телефон."))
			}

			Section {
				Toggle(tr("Speak with Gemini", "Озвучування через Gemini"), isOn: $dub.useGeminiVoice)
					.disabled(!dub.hasGeminiKey)
				if dub.useGeminiVoice && dub.hasGeminiKey {
					Picker(tr("Gemini voice", "Голос Gemini"), selection: $dub.geminiVoice) {
						ForEach(DubbingController.geminiVoices, id: \.id) { voice in
							Text(voice.label).tag(voice.id)
						}
					}
				}
				if dub.useGeminiVoice && dub.hasGeminiKey, let until = dub.voiceBlockedUntil, until > Date() {
					Text(limitText(until))
						.font(.footnote)
						.foregroundStyle(.orange)
				}
				Button {
					UIImpactFeedbackGenerator(style: .medium).impactOccurred()
					dub.testVoice()
				} label: {
					HStack {
						if dub.isTesting { ProgressView() }
						Text(dub.isTesting ? tr("Speaking...", "Говорю...") : tr("Test voice", "Перевірити голос"))
					}
					.frame(maxWidth: .infinity)
				}
				.disabled(dub.isTesting)
				if !dub.testResult.isEmpty {
					Text(dub.testResult).font(.footnote).foregroundStyle(.secondary)
				}
				Text(dub.voiceInfo).font(.footnote).foregroundStyle(.secondary)
			} header: {
				Text(tr("Voice", "Голос"))
			} footer: {
				Text(tr("The system voice works without internet. The Gemini voice sounds better and starts faster but needs a key and internet; if it fails, the system voice speaks and Gemini is tried again after a short pause.",
				        "Системний голос працює без інтернету. Голос Gemini звучить якісніше й стартує швидше, але потребує ключа й інтернету; якщо він недоступний, говорить системний, а Gemini пробується знову після короткої паузи."))
			}

			Section {
				NavigationLink {
					DubbingLogView()
						.navigationTitle(tr("Log", "Журнал"))
						.navigationBarTitleDisplayMode(.inline)
				} label: {
					Label(tr("Log", "Журнал"), systemImage: "list.bullet.rectangle")
				}
			} footer: {
				Text(tr("Every stage with times and response codes. Copy it or share it to find out why something failed.",
				        "Кожен етап із часом і кодами відповідей. Скопіюйте або поділіться ним, щоб з'ясувати причину збою."))
			}
		}
		.navigationTitle(tr("Language and voice", "Мова та голос"))
	}
}

/// Video-frame rectangle inside a view, for a given video aspect (letterboxed, centred).
private func videoRect(in size: CGSize, aspect: CGFloat) -> CGRect {
	let wide = size.width / size.height > aspect
	let w = wide ? size.height * aspect : size.width
	let h = wide ? size.height : size.width / aspect
	return CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
}

/// The subtitle area on top of the video. The user moves it with one finger and resizes it with the two corner handles.
public struct DubbingRegionEditor: View {

	let videoAspect: CGFloat
	@ObservedObject private var dub = DubbingController.shared
	@State private var base: SubtitleRegion?

	public init(videoAspect: CGFloat) {
		self.videoAspect = videoAspect
	}

	public var body: some View {
		GeometryReader { geo in
			let video = videoRect(in: geo.size, aspect: videoAspect)
			let r = dub.region
			let box = CGRect(x: video.minX + CGFloat(r.x) * video.width,
			                 y: video.minY + CGFloat(r.y) * video.height,
			                 width: CGFloat(r.width) * video.width,
			                 height: CGFloat(r.height) * video.height)

			ZStack(alignment: .topLeading) {
				Rectangle()
					.fill(Color.green.opacity(0.15))
					.overlay(Rectangle().stroke(Color.green, style: StrokeStyle(lineWidth: 2, dash: [6])))
					.frame(width: box.width, height: box.height)
					.position(x: box.midX, y: box.midY)
					.gesture(DragGesture()
						.onChanged { v in
							let start = base ?? dub.region
							base = start
							var n = start
							n.x = start.x + Double(v.translation.width / video.width)
							n.y = start.y + Double(v.translation.height / video.height)
							dub.region = n
						}
						.onEnded { _ in base = nil })

				handle()
					.position(x: box.minX, y: box.minY)
					.gesture(DragGesture()
						.onChanged { v in
							let start = base ?? dub.region
							base = start
							let dx = Double(v.translation.width / video.width)
							let dy = Double(v.translation.height / video.height)
							var n = start
							n.width = max(0.05, start.width - dx)
							n.height = max(0.03, start.height - dy)
							n.x = start.x + (start.width - n.width)
							n.y = start.y + (start.height - n.height)
							dub.region = n
						}
						.onEnded { _ in base = nil })

				handle()
					.position(x: box.maxX, y: box.maxY)
					.gesture(DragGesture()
						.onChanged { v in
							let start = base ?? dub.region
							base = start
							var n = start
							n.width = start.width + Double(v.translation.width / video.width)
							n.height = start.height + Double(v.translation.height / video.height)
							dub.region = n
						}
						.onEnded { _ in base = nil })
			}
			.frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
		}
	}

	private func handle() -> some View {
		Circle()
			.fill(Color.green)
			.frame(width: 22, height: 22)
			.overlay(Circle().stroke(Color.white, lineWidth: 2))
			.padding(14)
			.contentShape(Circle())
	}
}

/// Start/stop button and live status of dubbing.
public struct DubbingControlPanel: View {

	@ObservedObject private var dub = DubbingController.shared
	@State private var showLog = false

	public init() {}

	/// Width grows from the centre of the frame (limited by the picture edges)
	private var widthBinding: Binding<Double> {
		Binding(
			get: { dub.region.width },
			set: { value in
				let r = dub.region
				let centre = r.x + r.width / 2
				let limit = 2 * min(centre, 1 - centre)
				let width = max(0.05, min(value, limit))
				var n = r
				n.width = width
				n.x = centre - width / 2
				dub.region = n
			})
	}

	/// The bottom edge stays where it is, the top edge moves
	private var heightBinding: Binding<Double> {
		Binding(
			get: { dub.region.height },
			set: { value in
				let r = dub.region
				let bottom = r.y + r.height
				let height = max(0.03, min(value, bottom))
				var n = r
				n.height = height
				n.y = bottom - height
				dub.region = n
			})
	}

	public var body: some View {
		VStack(alignment: .leading, spacing: 10) {
			Button {
				dub.isEnabled.toggle()
			} label: {
				Text(dub.isEnabled ? tr("Stop dubbing", "Зупинити озвучку") : tr("Start dubbing", "Почати озвучку"))
					.font(.headline)
					.frame(maxWidth: .infinity)
					.padding(.vertical, 6)
			}
			.buttonStyle(.borderedProminent)
			.tint(dub.isEnabled ? .red : .green)

			VStack(alignment: .leading, spacing: 2) {
				Text(tr("Voice speed: ", "Швидкість голосу: ") + "\(Int((dub.speed * 100).rounded()))%").font(.footnote)
				Slider(value: $dub.speed, in: 0.6...1.4, step: 0.05)
			}

			Text(tr("Drag the green frame onto the subtitles. Drag its corners or use the sliders to resize.",
			        "Перетягніть зелену рамку на субтитри. Кутами або повзунками змінюйте розмір."))
				.font(.footnote)
				.foregroundStyle(.secondary)

			VStack(alignment: .leading, spacing: 2) {
				Text(tr("Width: ", "Ширина: ") + "\(Int((dub.region.width * 100).rounded()))%").font(.footnote)
				Slider(value: widthBinding, in: 0.10...1.0)
				Text(tr("Height: ", "Висота: ") + "\(Int((dub.region.height * 100).rounded()))%").font(.footnote)
				Slider(value: heightBinding, in: 0.04...0.60)
			}

			Button {
				showLog = true
			} label: {
				Label(tr("Show log", "Показати журнал"), systemImage: "list.bullet.rectangle")
					.font(.footnote)
			}
			.sheet(isPresented: $showLog) {
				NavigationStack {
					DubbingLogView()
						.navigationTitle(tr("Log", "Журнал"))
						.navigationBarTitleDisplayMode(.inline)
						.toolbar {
							ToolbarItem(placement: .confirmationAction) {
								Button(tr("Close", "Закрити")) { showLog = false }
							}
						}
				}
			}

			VStack(alignment: .leading, spacing: 4) {
				Text(dub.pipelineStatus).font(.subheadline.weight(.semibold))
				Text(tr("Text: ", "Текст: ") + dub.lastRecognized).font(.footnote).lineLimit(2)
				Text(tr("Translation: ", "Переклад: ") + dub.lastTranslation).font(.footnote).lineLimit(2)
			}
			.frame(maxWidth: .infinity, alignment: .leading)
		}
	}
}

public extension DubbingController {
	/// Stops dubbing when the dubbing screen is closed
	func stopDubbing() { isEnabled = false }
}

/// The event log of the pipeline, with copy / share / clear.
struct DubbingLogView: View {

	@ObservedObject private var log = DubLog.shared

	var body: some View {
		VStack(spacing: 0) {
			ScrollViewReader { proxy in
				ScrollView {
					Text(log.lines.isEmpty ? tr("The log is empty.", "Журнал порожній.") : log.text)
						.font(.system(size: 11, design: .monospaced))
						.frame(maxWidth: .infinity, alignment: .leading)
						.padding(8)
						.textSelection(.enabled)
					Color.clear.frame(height: 1).id("end")
				}
				.onChange(of: log.lines.count) { _, _ in
					proxy.scrollTo("end")
				}
			}
			Divider()
			HStack(spacing: 20) {
				Button(tr("Copy", "Копіювати")) { UIPasteboard.general.string = log.text }
				ShareLink(item: log.text) { Text(tr("Share", "Поділитись")) }
				Spacer()
				Button(tr("Clear", "Очистити"), role: .destructive) { log.clear() }
			}
			.padding()
		}
	}
}
