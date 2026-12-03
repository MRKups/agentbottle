import Foundation
import Testing
import AgentBottleContracts
@testable import AgentBottleRuntime

@Suite struct DefaultKernelProbeTests {
    @Test func configuredKernelWithRelativeSelectorTargetReportsLocation() throws {
        let fixture = try KernelFixture.make()
        defer { fixture.remove() }

        let _ = try fixture.writeKernel(named: "vmlinux")
        try fixture.createSelector(target: "vmlinux")

        #expect(SystemServiceChecker.inspectDefaultKernel(at: fixture.appRoot) == .configured(
            location: fixture.kernelURL(named: "vmlinux")
        ))
    }

    @Test func configuredKernelWithAbsoluteSelectorTargetReportsLocation() throws {
        let fixture = try KernelFixture.make()
        defer { fixture.remove() }

        let kernel = try fixture.writeKernel(named: "vmlinux")
        try fixture.createSelector(target: kernel.path)

        #expect(SystemServiceChecker.inspectDefaultKernel(at: fixture.appRoot) == .configured(location: kernel))
    }

    @Test func missingSelectorRequiresConfiguration() throws {
        let fixture = try KernelFixture.make()
        defer { fixture.remove() }

        #expect(SystemServiceChecker.inspectDefaultKernel(at: fixture.appRoot) == .configurationRequired(
            diagnostic: "The default Linux kernel is not configured for Apple Silicon."
        ))
    }

    @Test func danglingSelectorRequiresConfiguration() throws {
        let fixture = try KernelFixture.make()
        defer { fixture.remove() }

        try fixture.createSelector(target: "missing-vmlinux")

        #expect(SystemServiceChecker.inspectDefaultKernel(at: fixture.appRoot) == .configurationRequired(
            diagnostic: "The default Linux kernel selector does not point to an installed kernel."
        ))
    }

    @Test func regularSelectorIsUnavailableRatherThanConfigured() throws {
        let fixture = try KernelFixture.make()
        defer { fixture.remove() }

        let selector = fixture.selectorURL
        try Data([1]).write(to: selector)

        let result = SystemServiceChecker.inspectDefaultKernel(at: fixture.appRoot)
        guard case .unavailable = result else {
            Issue.record("Expected an unavailable result for a non-symbolic selector.")
            return
        }
    }
}

private struct KernelFixture {
    let root: URL

    var appRoot: URL {
        root.appendingPathComponent("container-root", isDirectory: true)
    }

    var kernelsURL: URL {
        appRoot.appendingPathComponent("kernels", isDirectory: true)
    }

    var selectorURL: URL {
        kernelsURL.appendingPathComponent("default.kernel-arm64")
    }

    static func make() throws -> Self {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DefaultKernelProbeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("container-root/kernels", isDirectory: true),
            withIntermediateDirectories: true
        )
        return Self(root: root)
    }

    func kernelURL(named name: String) -> URL {
        kernelsURL.appendingPathComponent(name)
    }

    func writeKernel(named name: String) throws -> URL {
        let kernel = kernelURL(named: name)
        try Data([1]).write(to: kernel)
        return kernel
    }

    func createSelector(target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: selectorURL.path, withDestinationPath: target)
    }

    func remove() {
        do {
            try FileManager.default.removeItem(at: root)
        } catch {
            Issue.record("Could not remove kernel probe fixture: \(error.localizedDescription)")
        }
    }
}
