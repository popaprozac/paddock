import Foundation
import Testing
@testable import paddock

/// paddock finds the guest agents' files beside itself in a dev layout, else in Paddock.app.
@Suite struct GuestFolderTests {
    @Test func takesTheAppsResourcesInTheBundle() throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let helpers = root.appendingPathComponent("Paddock.app/Contents/Helpers")
        let resources = root.appendingPathComponent("Paddock.app/Contents/Resources/guest")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)

        let found = Paddock.guestFolder(besides: helpers.appendingPathComponent("paddock"))
        #expect(found.standardizedFileURL.path == resources.standardizedFileURL.path)
    }

    @Test func takesAGuestFolderBesideTheBinaryFirst() throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let beside = root.appendingPathComponent("guest")
        try FileManager.default.createDirectory(at: beside, withIntermediateDirectories: true)

        let found = Paddock.guestFolder(besides: root.appendingPathComponent("paddock"))
        #expect(found.standardizedFileURL.path == beside.standardizedFileURL.path)
    }

    private static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("guest-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
