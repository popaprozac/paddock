import Foundation

/// A request to `paddock serve`, sent as one line of JSON over its socket.
public struct ServeRequest: Codable, Sendable {
    public static let defaultLease = 3600  // seconds a VM handed out may go unused, when acquire gives no idle

    public var op: String  // "acquire", "release", "renew", "exec", "task", "put", "get", "screenshot", "axtree", "input", "status", "show" or "hide"
    public var vm: String?
    public var command: String?
    public var bundle: String?  // task: absolute path of the git bundle to work on
    public var result: String?  // task and screenshot: absolute path to save the result at
    public var allow: [String]?  // acquire: the names the VM may reach on the userspace network
    public var input: InputAction?  // input: what to send to the VM's pointer or keyboard
    public var wait: Bool?  // acquire: false answers busy at once when no warm VM is free, instead of waiting
    public var watch: Bool?  // view: frames only, with no input taken, so agents keep driving the VM
    public var file: String?  // put: absolute path of the file on this Mac to copy into the VM
    public var path: String?  // put and get: the path in the VM, absolute or from the account's home; "" is the home folder
    public var name: String?  // put: the file's own name, for a path that is a folder in the VM
    public var url: String?   // join: the control plane to link this Mac to
    public var token: String?  // join: a join token, the first time this Mac joins that control plane
    public var force: Bool?   // leave: hand back the VMs the pool holds here, rather than refuse
    public var offering: Bool?  // offer: whether this Mac hands out VMs
    public var pool: Bool?    // acquire: set by this Mac's link to the control plane, so leave knows the pool's VMs
    public var idle: Int?     // acquire: seconds the VM may go unused before it lapses; defaultLease if nil
    public var image: String?  // acquire: the golden image to clone, when serve has more than one

    public init(
        op: String,
        vm: String? = nil,
        command: String? = nil,
        bundle: String? = nil,
        result: String? = nil,
        allow: [String]? = nil,
        input: InputAction? = nil,
        wait: Bool? = nil,
        watch: Bool? = nil,
        file: String? = nil,
        path: String? = nil,
        name: String? = nil,
        url: String? = nil,
        token: String? = nil,
        force: Bool? = nil,
        offering: Bool? = nil,
        pool: Bool? = nil,
        idle: Int? = nil,
        image: String? = nil
    ) {
        self.op = op
        self.vm = vm
        self.command = command
        self.bundle = bundle
        self.result = result
        self.allow = allow
        self.input = input
        self.wait = wait
        self.watch = watch
        self.file = file
        self.path = path
        self.name = name
        self.url = url
        self.token = token
        self.force = force
        self.offering = offering
        self.pool = pool
        self.idle = idle
        self.image = image
    }
}

/// One piece of input for a VM, sent with the "input" request. Coordinates are the guest's screen
/// pixels from the top left, as in screenshots and accessibility frames.
public struct InputAction: Codable, Sendable {
    public var kind: String  // "click", "type", "key" or "scroll"
    public var x: Int?
    public var y: Int?
    public var button: String?  // click: "left", the default, or "right"
    public var count: Int?      // click: how many in a row, 1 to 3
    public var text: String?    // type: characters a US keyboard types
    public var keys: [String]?  // key: combinations such as "cmd+s", pressed in order
    public var down: Int?       // scroll: lines toward the end of the content; negative scrolls up
    public var right: Int?      // scroll: lines toward the right; negative scrolls left

    public init(
        kind: String,
        x: Int? = nil,
        y: Int? = nil,
        button: String? = nil,
        count: Int? = nil,
        text: String? = nil,
        keys: [String]? = nil,
        down: Int? = nil,
        right: Int? = nil
    ) {
        self.kind = kind
        self.x = x
        self.y = y
        self.button = button
        self.count = count
        self.text = text
        self.keys = keys
        self.down = down
        self.right = right
    }
}

/// serve's one-line answer: the VM and its address, or an error.
public struct ServeResponse: Codable, Sendable {
    public var vm: String?
    public var ip: String?
    public var os: String?      // acquire: macos, linux or windows
    public var screen: Bool?    // acquire: whether the VM has a screen
    public var width: Int?      // acquire: the guest's screen in pixels, as its config sets it
    public var height: Int?
    public var output: String?  // exec: one line of the command's output
    public var exit: Int32?     // exec and task: the command's exit status, last
    public var result: String?  // task: where the bundle of new commits was saved, if there are any
    public var error: String?
    public var host: String?    // acquire through the pool: the name of the Mac the VM runs on
    public var busy: Bool?      // acquire that doesn't wait: no warm VM was free
    public var status: MacStatus?  // status: this Mac's usage and its slots', for paddock top
    public var idle: Int?       // acquire and renew: seconds the VM may go unused before it lapses

    public init(
        vm: String? = nil,
        ip: String? = nil,
        os: String? = nil,
        screen: Bool? = nil,
        width: Int? = nil,
        height: Int? = nil,
        output: String? = nil,
        exit: Int32? = nil,
        result: String? = nil,
        error: String? = nil,
        host: String? = nil,
        busy: Bool? = nil,
        status: MacStatus? = nil,
        idle: Int? = nil
    ) {
        self.vm = vm
        self.ip = ip
        self.os = os
        self.screen = screen
        self.width = width
        self.height = height
        self.output = output
        self.exit = exit
        self.result = result
        self.error = error
        self.host = host
        self.busy = busy
        self.status = status
        self.idle = idle
    }

    public var line: String {
        (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
