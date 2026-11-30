import ArgumentParser
import Foundation
import PaddockCore

/// Sends serve's requests: to the pool of the control plane this Mac is logged in to, or, with
/// `local`, PADDOCK_LOCAL=1 or no login, to this Mac's serve.
enum ServeClient {
    static func send(_ request: ServeRequest, image: String? = nil, local: Bool = false) throws -> ServeResponse {
        var first: ServeResponse?
        try stream(request, image: image, local: local) { first = $0; return false }
        guard let first else {
            throw PaddockError("paddock serve closed the connection without answering")
        }
        return first
    }

    /// Runs `request`, an exec or a task, passing each line of the command's output to `output`,
    /// and returns the command's exit status and the answer's result.
    static func run(_ request: ServeRequest, local: Bool = false,
                    output: (String) -> Void) throws -> (status: Int32, result: String?) {
        var last: ServeResponse?
        try stream(request, local: local) { response in
            if let line = response.output { output(line) }
            if response.exit != nil { last = response }
            return last == nil
        }
        guard let last, let status = last.exit else {
            throw PaddockError("paddock serve closed the connection before the command finished")
        }
        return (status, last.result)
    }

    /// Passes each answer line to `onResponse` until serve closes the connection or
    /// `onResponse` returns false. An error answer throws.
    static func stream(_ request: ServeRequest, image: String? = nil, local: Bool = false,
                       onResponse: (ServeResponse) throws -> Bool) throws {
        if let identity = try PoolRoute.identity(local: local) {
            return try PoolRoute.stream(request, image: image, as: identity, onResponse: onResponse)
        }
        var request = request
        request.image = request.image ?? image
        let line = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        try LineClient.stream(line, to: PaddockHome.fromEnvironment().socketURL.path) { answer in
            guard let response = try? JSONDecoder().decode(ServeResponse.self, from: Data(answer.utf8)) else {
                throw PaddockError("unreadable answer from paddock serve: \(answer.prefix(200))")
            }
            if let error = response.error {
                throw PaddockError(error)
            }
            return try onResponse(response)
        }
    }
}

struct Acquire: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Take the warm VM from paddock serve, waiting while the slot fills.",
        discussion: """
            Prints the VM's name and address, or with --json serve's whole answer, for scripts. \
            Hand it back with 'paddock release <vm>'. With \
            'serve --userspace', the VM reaches only the names given with --allow, and nothing \
            without it. --image picks the golden image when serve has more than one. Logged in \
            to a control plane, it takes a warm VM from any Mac in the pool serving the image, \
            waiting its turn if none is free; --local takes this Mac's. A VM \
            nobody uses for an hour, or --idle, goes back: any request for it counts as use, and a \
            command still running keeps it; 'paddock renew' counts too.
            """)

    @Option(help: "Names the VM may reach, comma-separated, as host.example or *.example (any name under example). Needs 'serve --userspace'.")
    var allow: String?

    @Option(help: "The golden image the VM is a clone of, when serve or the pool serves more than one.")
    var image: String?

    @Option(help: "How long the VM may go unused before it goes back, such as 90s, 30m, 4h or 2d. Default 1h.")
    var idle: String?

    @Flag(help: "Print serve's answer as one line of JSON: vm, ip, os, screen, width, height and idle, and from the pool host.")
    var json = false

    @OptionGroup var target: Target

    func validate() throws {
        if let idle, DurationFormat.seconds(in: idle) == nil {
            throw ValidationError("--idle is a number and s, m, h or d, such as 30m or 4h")
        }
    }

    func run() throws {
        let names = allow?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let started = ContinuousClock.now
        let request = ServeRequest(op: "acquire", allow: names, idle: idle.flatMap(DurationFormat.seconds(in:)))
        let response = try ServeClient.send(request, image: image, local: target.local)
        if json {
            print(response.line)
            return
        }
        let waited = ContinuousClock.now - started
        // A VM in the pool has its address on its own Mac's private network, no use from here.
        let place = response.host.map { "on \($0)" } ?? "at \(response.ip ?? "?")"
        print("Assigned '\(response.vm ?? "?")' \(place) in \(DurationFormat.short(waited))"
            + (response.idle.map { "; it goes back after \(DurationFormat.lease($0)) unused" } ?? ""))
    }
}

struct Screenshot: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Save the screen of a VM that paddock acquire handed out, as a PNG.",
        discussion: "serve reads the VM's framebuffer on this Mac; the guest grants nothing and runs nothing.")

    @Argument(help: "VM that 'paddock acquire' printed.")
    var vm: String

    @Option(name: .shortAndLong, help: "Where to save the PNG. Defaults to <vm>.png in the current folder.")
    var output: String?

    @OptionGroup var target: Target

    func validate() throws {
        try BundleName.validate(vm)
    }

    func run() throws {
        let url = URL(fileURLWithPath: output ?? "\(vm).png").standardizedFileURL
        let started = ContinuousClock.now
        _ = try ServeClient.send(ServeRequest(op: "screenshot", vm: vm, result: url.path), local: target.local)
        print("Saved \(url.path) in \(DurationFormat.short(ContinuousClock.now - started))")
    }
}

struct AXTreeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "axtree",
        abstract: "Print the accessibility tree of the focused app in a VM that paddock acquire handed out.",
        discussion: """
            The tree is JSON: each element has its role, its title, value and description when it \
            has them, its frame as x, y, width and height in screen points from the top left, and \
            its children. A point is a pixel of 'paddock screenshot'. It comes from paddock-session, \
            which must run in the guest's desktop session with Accessibility allowed.
            """)

    @Argument(help: "VM that 'paddock acquire' printed.")
    var vm: String

    @OptionGroup var target: Target

    func validate() throws {
        try BundleName.validate(vm)
    }

    func run() throws {
        try ServeClient.stream(ServeRequest(op: "axtree", vm: vm), local: target.local) { response in
            if let output = response.output {
                print(output)
            }
            return response.exit == nil
        }
    }
}

/// The input commands: each sends one input request to serve for a VM it handed out.
private func sendInput(_ vm: String, _ action: InputAction, local: Bool) throws {
    _ = try ServeClient.send(ServeRequest(op: "input", vm: vm, input: action), local: local)
}

private let inputDiscussion = """
    The input goes to the VM's virtual pointer and keyboard from the host, so the guest grants \
    nothing, and it is sent before the guest has acted on it.
    """

private let pointerDiscussion = """
    Coordinates are the guest's screen pixels from the top left, the same as in \
    'paddock screenshot' and the frames 'paddock axtree' prints. \(inputDiscussion)
    """

struct Click: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Click in a VM that paddock acquire handed out.", discussion: pointerDiscussion)

    @Argument(help: "VM that 'paddock acquire' printed.") var vm: String
    @Argument(help: "Pixels from the left of the guest's screen.") var x: Int
    @Argument(help: "Pixels from the top of the guest's screen.") var y: Int
    @Flag(help: "Click the right button.") var right = false
    @Flag(help: "Click twice in a row.") var double = false
    @OptionGroup var target: Target

    func validate() throws { try BundleName.validate(vm) }

    func run() throws {
        try sendInput(vm, InputAction(kind: "click", x: x, y: y, button: right ? "right" : "left", count: double ? 2 : 1),
                      local: target.local)
    }
}

struct TypeText: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "type",
        abstract: "Type text into a VM that paddock acquire handed out, as key presses.",
        discussion: """
            The text goes to whatever has the keyboard focus in the guest, at about 100 \
            characters a second. Only characters a US keyboard types work, and the guest must \
            use a US keyboard layout for them to come out as typed. \(inputDiscussion)
            """)

    @Argument(help: "VM that 'paddock acquire' printed.") var vm: String
    @Argument(help: "Text to type.") var text: String
    @OptionGroup var target: Target

    func validate() throws {
        try BundleName.validate(vm)
        do { _ = try KeyInput.strokes(typing: text) } catch let error as PaddockError { throw ValidationError(error.message) }
    }

    func run() throws { try sendInput(vm, InputAction(kind: "type", text: text), local: target.local) }
}

struct Key: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Press key combinations in a VM that paddock acquire handed out.",
        discussion: """
            Each combination is modifiers and one key joined by +, such as cmd+s, cmd+shift+z, \
            return or escape, pressed in order. Modifiers are cmd, ctrl, opt and shift; keys are \
            characters a US keyboard types, plus for +, or return, tab, space, delete, \
            forwarddelete, escape, left, right, up, down, home, end, pageup, pagedown and f1 to f12. \
            \(inputDiscussion)
            """)

    @Argument(help: "VM that 'paddock acquire' printed.") var vm: String
    @Argument(help: "Key combinations, such as cmd+s.") var combinations: [String]
    @OptionGroup var target: Target

    func validate() throws {
        try BundleName.validate(vm)
        guard !combinations.isEmpty else { throw ValidationError("give at least one key combination, such as cmd+s") }
        for combination in combinations {
            do { _ = try KeyInput.stroke(combination) } catch let error as PaddockError { throw ValidationError(error.message) }
        }
    }

    func run() throws { try sendInput(vm, InputAction(kind: "key", keys: combinations), local: target.local) }
}

struct Scroll: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Scroll in a VM that paddock acquire handed out.",
        discussion: """
            Directions are the content's, as with macOS's default natural scrolling; a guest that \
            turns natural scrolling off scrolls the other way. \(pointerDiscussion)
            """)

    @Argument(help: "VM that 'paddock acquire' printed.") var vm: String
    @Argument(help: "Pixels from the left of the guest's screen.") var x: Int
    @Argument(help: "Pixels from the top of the guest's screen.") var y: Int
    @Option(help: "Lines to scroll down.") var down = 0
    @Option(help: "Lines to scroll up.") var up = 0
    @Option(help: "Lines to scroll right.") var right = 0
    @Option(help: "Lines to scroll left.") var left = 0
    @OptionGroup var target: Target

    func validate() throws {
        try BundleName.validate(vm)
        guard [down, up, right, left].allSatisfy({ $0 >= 0 }) else { throw ValidationError("give lines as positive numbers") }
    }

    func run() throws {
        try sendInput(vm, InputAction(kind: "scroll", x: x, y: y, down: down - up, right: right - left), local: target.local)
    }
}

struct Release: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Hand a VM back to paddock serve, which deletes it and restores a fresh one.")

    @Argument(help: "VM that 'paddock acquire' printed.")
    var vm: String

    @OptionGroup var target: Target

    func validate() throws {
        try BundleName.validate(vm)
    }

    func run() throws {
        _ = try ServeClient.send(ServeRequest(op: "release", vm: vm), local: target.local)
        print("Released '\(vm)'; serve is restoring a fresh clone")
    }
}

struct Renew: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Count as use of a VM that paddock acquire handed out, so it doesn't go back while you wait.",
        discussion: """
            A VM goes back once nobody uses it for its idle time, an hour unless acquire's --idle \
            said otherwise. Any request for it counts as use; renew is for a holder that has none \
            to send for a while.
            """)

    @Argument(help: "VM that 'paddock acquire' printed.")
    var vm: String

    @OptionGroup var target: Target

    func validate() throws {
        try BundleName.validate(vm)
    }

    func run() throws {
        let response = try ServeClient.send(ServeRequest(op: "renew", vm: vm), local: target.local)
        print("Renewed '\(vm)': it goes back after \(DurationFormat.lease(response.idle ?? WarmPool.defaultLease)) unused")
    }
}

struct Show: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Put a VM that paddock acquire handed out on this Mac's screen, for a person to use.",
        discussion: """
            Run it on the Mac whose paddock serve runs the VM. The window takes your mouse and \
            keyboard, and the VM keeps its resolution. Agents can still take screenshots, read the \
            accessibility tree and run commands, but their clicks, typing and scrolling are refused \
            until you hand the VM back: with 'paddock hide', by closing the window, or by quitting paddock from the Dock, which leaves serve running. \
            From another Mac, use paddock view.
            """)

    @Argument(help: "VM that 'paddock acquire' printed.")
    var vm: String

    func validate() throws {
        try BundleName.validate(vm)
    }

    func run() throws {
        _ = try ServeClient.send(ServeRequest(op: "show", vm: vm), local: true)
        print("'\(vm)' is on screen; close its window or run 'paddock hide \(vm)' to hand it back")
    }
}

struct Hide: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Hand a VM that paddock show put on screen back to agents: its window goes off screen.")

    @Argument(help: "VM that 'paddock acquire' printed.")
    var vm: String

    func validate() throws {
        try BundleName.validate(vm)
    }

    func run() throws {
        _ = try ServeClient.send(ServeRequest(op: "hide", vm: vm), local: true)
        print("'\(vm)' is off screen; input from agents goes through again")
    }
}

struct Exec: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Run a command in a VM that paddock acquire handed out, through its guest agent.",
        discussion: """
            The command runs in a login shell as the guest's user, in its home folder, with no \
            network path into the guest. Its output streams back, and paddock exits with the \
            command's exit status. The words after -- are joined with spaces, as ssh does.
            """)

    @Argument(help: "VM that 'paddock acquire' printed.")
    var vm: String

    @Argument(parsing: .postTerminator, help: "Command to run, after --.")
    var command: [String] = []

    @OptionGroup var target: Target

    func validate() throws {
        try BundleName.validate(vm)
        guard !command.isEmpty else { throw ValidationError("give the command after --") }
    }

    func run() throws {
        let request = ServeRequest(op: "exec", vm: vm, command: command.joined(separator: " "))
        let status = try ServeClient.run(request, local: target.local) { print($0) }.status
        if status != 0 {
            throw ExitCode(status)
        }
    }
}

struct RunTask: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "task",
        abstract: "Run a command on a git branch in a VM that paddock acquire handed out.",
        discussion: """
            The bundle must hold the branch with HEAD, as 'git bundle create in.bundle HEAD' \
            makes it. paddock copies it into the guest over vsock, clones it, runs the command \
            in the clone and commits whatever the command changed, as paddock. If the branch \
            gained commits, they are saved as a bundle at --result, ready for \
            'git fetch <result> HEAD:<branch>'. paddock exits with the command's status.
            """)

    @Argument(help: "VM that 'paddock acquire' printed.")
    var vm: String

    @Option(help: "Git bundle of the branch to work on.")
    var bundle: String

    @Option(help: "Where to save a bundle of the new commits.")
    var result: String

    @OptionGroup var target: Target

    @Argument(parsing: .postTerminator, help: "Command to run in the clone, after --.")
    var command: [String] = []

    func validate() throws {
        try BundleName.validate(vm)
        guard !command.isEmpty else { throw ValidationError("give the command after --") }
        guard FileManager.default.fileExists(atPath: bundle) else { throw ValidationError("no bundle at \(bundle)") }
    }

    func run() throws {
        let request = ServeRequest(
            op: "task", vm: vm, command: command.joined(separator: " "),
            bundle: URL(fileURLWithPath: bundle).standardizedFileURL.path,
            result: URL(fileURLWithPath: result).standardizedFileURL.path)
        let (status, saved) = try ServeClient.run(request, local: target.local) { print($0) }
        // stdout carries the command's output, so the summary goes to stderr.
        let summary = saved.map { "New commits saved to \($0)" } ?? "No changes"
        FileHandle.standardError.write(Data((summary + "\n").utf8))
        if status != 0 {
            throw ExitCode(status)
        }
    }
}
