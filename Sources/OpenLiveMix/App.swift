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
                .navigationTitle(mixer.projectURL?.deletingPathExtension().lastPathComponent ?? "Untitled")
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Project") { ProjectActions.new(mixer) }.keyboardShortcut("n")
                Button("Open Project…") { ProjectActions.open(mixer) }.keyboardShortcut("o")
                Button("Open Last Project") { ProjectActions.openLast(mixer) }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                    .disabled(ProjectActions.lastProjectPath == nil)
            }
            CommandGroup(replacing: .saveItem) {
                Button("Save Project") { ProjectActions.save(mixer) }.keyboardShortcut("s")
                Button("Save Project As…") { ProjectActions.saveAs(mixer) }.keyboardShortcut("s", modifiers: [.command, .shift])
            }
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
