import Foundation

#if os(macOS)
extension Profile {
    /// The stricter shared iPhone CMS reader is used for the new Continuum
    /// bootstrap only. No test anchors or custom signer names are accepted here.
    public static func decodeContinuumBootstrap(_ file: Data) throws -> Profile {
        try Profile(plist: ProfileEnvelope.open(file), file: file)
    }
}
#endif
