import Foundation
import Combine

/// Event log of the dubbing pipeline: every stage with a time stamp, response codes and delays,
/// so that a failure can be understood afterwards. Kept in memory (last 400 lines), shown in the app, can be copied or shared.
final class DubLog: ObservableObject {

	static let shared = DubLog()

	@Published private(set) var lines: [String] = []

	private static let formatter: DateFormatter = {
		let f = DateFormatter()
		f.dateFormat = "HH:mm:ss.SSS"
		return f
	}()

	/// Safe to call from any thread
	static func add(_ text: String) {
		let stamp = formatter.string(from: Date())
		DispatchQueue.main.async { shared.append("\(stamp)  \(text)") }
	}

	static func ms(since start: CFAbsoluteTime) -> Int {
		Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
	}

	static func short(_ s: String, _ n: Int = 110) -> String {
		let oneLine = s.replacingOccurrences(of: "\n", with: " ")
		return oneLine.count > n ? String(oneLine.prefix(n)) + "…" : oneLine
	}

	private func append(_ line: String) {
		lines.append(line)
		if lines.count > 400 { lines.removeFirst(lines.count - 400) }
	}

	func clear() { lines.removeAll() }

	var text: String { lines.joined(separator: "\n") }
}
