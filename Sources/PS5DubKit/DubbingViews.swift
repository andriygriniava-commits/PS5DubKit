import SwiftUI
import Translation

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
			} header: {
				Text(tr("Better translation (optional)", "Якісніший переклад (необов'язково)"))
			} footer: {
				Text(tr("Without a key the translation is done on your phone, offline. With a key it is done by Gemini, and on the phone if Gemini is unavailable.",
				        "Без ключа переклад робить сам телефон, без інтернету. З ключем перекладає Gemini, а якщо він недоступний, то телефон."))
			}

			Section {
				Button(tr("Test voice", "Перевірити голос")) { dub.testVoice() }
				Text(dub.voiceInfo).font(.footnote).foregroundStyle(.secondary)
			} header: {
				Text(tr("Voice", "Голос"))
			}
		}
		.navigationTitle(tr("Translation", "Переклад"))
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

	public init() {}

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

			Text(tr("Drag the green frame onto the subtitles. Drag its corners to resize.",
			        "Перетягніть зелену рамку на субтитри. Кутами змінюйте розмір."))
				.font(.footnote)
				.foregroundStyle(.secondary)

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
