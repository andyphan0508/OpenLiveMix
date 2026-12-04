import SwiftUI

@main
enum Main {
    static func main() {
        if CommandLine.arguments.contains("--selftest") { SelfTest.run() } else { OpenLiveMixApp.main() }
    }
}

struct OpenLiveMixApp: App {
    @StateObject private var mixer = Mixer()

    var body: some Scene {
        WindowGroup("OpenLiveMix") {
            ContentView()
                .environmentObject(mixer)
                .frame(minWidth: 1280, minHeight: 780)
        }
        .commands {
            CommandMenu("Mix") {
                Button("Cut") { mixer.transition(.cut) }.keyboardShortcut(.return, modifiers: .command)
                Button("Fade") { mixer.transition(.fade) }.keyboardShortcut(.return, modifiers: [.command, .shift])
                Button("Fade to Black") { mixer.fadeToBlack() }.keyboardShortcut("b", modifiers: .command)
                Divider()
                ForEach(0..<4, id: \.self) { i in
                    Button("Overlay \(i + 1): Preview Input") { mixer.overlay(i, input: mixer.preview) }
                        .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
                }
            }
        }
    }
}
