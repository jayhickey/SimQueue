// SPDX-License-Identifier: MIT

import Foundation

/// What a template sim was built from and with. Stored as the `template` ownership row's
/// detail, so the row alone says what the sim is.
public struct TemplateRecord: Sendable, Equatable, Codable {
    public var project: String
    public var profile: String
    public var name: String
    public var udid: String
    public var deviceType: String
    public var runtime: String
    /// `xcodebuild -version` and the runtime's version when it was built.
    public var xcodeVersion: String
    public var runtimeVersion: String
    public var builtAt: Double
    /// `ready`, or `slim_failed` (registered and kept; remove it with `simq template rm`).
    public var status: String
    /// Nil for templates recorded before explicit slimming metadata.
    public var slimmed: Bool?
    /// Slimmed only to turn wallpaper off (a build without `--slim`); every other service
    /// is stock. Nil for templates recorded before this existed.
    public var wallpaperOnly: Bool?
    /// The simslim arguments the template was slimmed with. Erasing a clone drops them, so
    /// erase-based job preparation reapplies them before the clone boots again. Nil for stock
    /// templates and ones recorded before this existed.
    public var slimArguments: [String]?

    public init(
        project: String, profile: String, name: String, udid: String, deviceType: String, runtime: String,
        xcodeVersion: String, runtimeVersion: String, builtAt: Double, status: String = "ready", slimmed: Bool? = nil,
        wallpaperOnly: Bool? = nil, slimArguments: [String]? = nil
    ) {
        self.project = project
        self.profile = profile
        self.name = name
        self.udid = udid
        self.deviceType = deviceType
        self.runtime = runtime
        self.xcodeVersion = xcodeVersion
        self.runtimeVersion = runtimeVersion
        self.builtAt = builtAt
        self.status = status
        self.slimmed = slimmed
        self.wallpaperOnly = wallpaperOnly
        self.slimArguments = slimArguments
    }

    enum CodingKeys: String, CodingKey {
        case project, profile, name, udid, runtime, status, slimmed
        case wallpaperOnly = "wallpaper_only"
        case slimArguments = "slim_arguments"
        case deviceType = "device_type"
        case xcodeVersion = "xcode_version"
        case runtimeVersion = "runtime_version"
        case builtAt = "built_at"
    }

    /// Stale when the host's Xcode or runtime version differs from the build's.
    public func isStale(current: TemplateToolVersions) -> Bool {
        current.xcode != xcodeVersion || current.runtimeVersion(for: runtime) != runtimeVersion
    }
}

/// The simslim service profile a template build applied.
public enum TemplateServices: Sendable, Equatable {
    /// Every service runs, wallpaper included: no simslim, or a runtime that can't keep
    /// simslim's overrides.
    case stock
    /// Stock except the wallpaper renderer (a build without `--slim`).
    case wallpaperOff(arguments: [String])
    /// The profile's own `--except`/`--keep` arguments (`--slim`).
    case slimmed(arguments: [String])

    /// The `simslim on` arguments, nil for stock.
    public var arguments: [String]? {
        switch self {
        case .stock: nil
        case .wallpaperOff(let arguments), .slimmed(let arguments): arguments
        }
    }
}

/// The host's Xcode version and installed runtime versions (by runtime identifier).
public struct TemplateToolVersions: Sendable, Equatable {
    public var xcode: String
    public var runtimes: [String: String]

    public init(xcode: String, runtimes: [String: String]) {
        self.xcode = xcode
        self.runtimes = runtimes
    }

    /// The runtime's version, or `missing` when it isn't installed.
    public func runtimeVersion(for runtime: String) -> String { runtimes[runtime] ?? "missing" }
}
