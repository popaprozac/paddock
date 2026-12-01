import ArgumentParser

/// Where a VM command goes: the logged-in control plane's pool, or this Mac's serve.
public struct Target: ParsableArguments {
    @Flag(help: "Use this Mac's serve, not the pool of the control plane this computer is logged in to. PADDOCK_LOCAL=1 does the same.")
    public var local = false

    public init() {}
}
