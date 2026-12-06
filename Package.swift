// swift-tools-version: 5.9
import PackageDescription

let package = Package(
	name: "PS5DubKit",
	platforms: [.iOS(.v17)],
	products: [
		.library(name: "PS5DubKit", targets: ["PS5DubKit"])
	],
	targets: [
		.target(name: "PS5DubKit")
	]
)
