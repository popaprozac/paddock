import AppKit
import PaddockCore
import SwiftUI

/// The Set Up serve and Edit serve window, one at a time: too much for the menu, which closes on
/// any click outside it.
@MainActor
enum ServeSetupWindow {
    private static var window: NSWindow?

    static func show(model: MenuModel, editing: Bool) {
        window?.close()
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = editing ? "Edit serve" : "Set Up serve"
        window.isReleasedWhenClosed = false
        let controller = NSHostingController(rootView: ServeSetupView(model: model, editing: editing) { [weak window] in
            window?.close()
        })
        window.contentViewController = controller
        // The window takes its size only as it draws, so size it first, or it centers at no height.
        window.setContentSize(controller.view.fittingSize)
        window.center()
        self.window = window
        NSApplication.shared.activate()
        window.makeKeyAndOrderFront(nil)
    }
}

/// Which images serve offers, in how many slots each, with how much memory, and for Set Up, a
/// pool to join. It writes serve's plist, so serve runs so at each login.
private struct ServeSetupView: View {
    let model: MenuModel
    let editing: Bool
    let close: () -> Void

    @State private var available: [String]
    @State private var chosen: Set<String>
    @State private var slots: Int
    @State private var memory: String
    @State private var joinText = ""
    @State private var busy = false
    @State private var error: String?

    init(model: MenuModel, editing: Bool, close: @escaping () -> Void) {
        self.model = model
        self.editing = editing
        self.close = close
        // Read before the first layout, so the window opens at its full height.
        let start = Self.start(editing: editing)
        _available = State(initialValue: start.available)
        _chosen = State(initialValue: start.chosen)
        _slots = State(initialValue: start.slots)
        _memory = State(initialValue: start.memory)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    if available.isEmpty {
                        Text("No VMs in \(AppHome.display)/vms yet. Make an image with paddock build.").foregroundStyle(.secondary)
                    }
                    ForEach(available, id: \.self) { image in
                        Toggle(image, isOn: Binding(get: { chosen.contains(image) }, set: { on in
                            if on { chosen.insert(image) } else { chosen.remove(image) }
                        }))
                    }
                } header: {
                    Text("Images")
                } footer: {
                    Text("serve keeps warm VMs of each, in slots of their own, the first image first when memory is short.")
                }
                Section {
                    Stepper("Slots of each image: \(slots)", value: $slots, in: 1...8)
                    TextField("Memory for VMs, in GB", text: $memory, prompt: Text("all but 8 GB"))
                } footer: {
                    Text("A macOS image has at most 2 slots. Each VM counts what it costs this Mac.")
                }
                if !editing {
                    Section {
                        TextField("Join", text: $joinText, prompt: Text("paddock serve <image> --control <url> --join <token>"), axis: .vertical)
                            .lineLimit(1...6)
                            .font(.body.monospaced())
                    } header: {
                        Text("Pool, if any")
                    } footer: {
                        Text("Paste what paddock-control join-token printed, the token and the command under it, to offer VMs to that pool too.")
                    }
                }
                if let error {
                    Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
            .formStyle(.grouped)
            // A grouped Form scrolls, so it has no height of its own: the window would give it none.
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button(editing ? "Save and Restart" : "Set Up", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || chosen.isEmpty)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 440)
    }

    /// The VMs in vms/, and for Edit, what serve's plist asks for now, its images first in order.
    private static func start(editing: Bool) -> (available: [String], chosen: Set<String>, slots: Int, memory: String) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: PaddockHome.fromEnvironment().vmsDirectory.path)) ?? []
        let images = BundleName.images(among: names.filter { !$0.hasPrefix(".") })
        guard editing, let arguments = try? LoginAgent.serve.arguments() else {
            return (images, [], 2, "")
        }
        let setup = LoginAgent.ServeSetup(arguments: arguments)
        return (setup.images + images.filter { !setup.images.contains($0) }, Set(setup.images), setup.slots ?? 2,
                setup.memory.map(String.init) ?? "")
    }

    private func save() {
        let trimmed = memory.trimmingCharacters(in: .whitespaces)
        guard trimmed.isEmpty || (Int(trimmed) ?? 0) > 0 else {
            error = "Give memory as a whole number of GB, or leave it empty."
            return
        }
        let setup = LoginAgent.ServeSetup(images: available.filter(chosen.contains), slots: slots, memory: Int(trimmed))
        if editing, model.serving, !MenuView.confirmStopping(model.thisMac, anyway: "Save and Restart Anyway") { return }
        busy = true
        error = nil
        Task {
            let failure = editing ? await model.editServe(setup) : await model.setUpServe(setup, join: joinText)
            busy = false
            if let failure { error = MenuView.sentence(failure) } else { close() }
        }
    }
}
