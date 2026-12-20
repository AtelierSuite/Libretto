#if canImport(Darwin)
import Foundation

private final class EngineBundleMarker {}

extension Bundle {
    /// The engine's own bundle, which its strings are looked up in.
    public static let engine = Bundle(for: EngineBundleMarker.self)
}
#endif
