import Foundation

/// Process entry point.
///
/// `--bench-metal` runs the headless Metal benchmark and exits before
/// NSApplication or any SwiftUI scene exists; every other launch, including
/// double-clicking the .app, starts the regular `TesseraApp`.
@main
enum TesseraMain {
    @MainActor
    static func main() {
        if CommandLine.arguments.contains(MetalBenchmark.flag) {
            exit(MetalBenchmark.runFromCommandLine())
        }
        TesseraApp.main()
    }
}
