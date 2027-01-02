import MacSigningAdapter

// The ordinary SwiftPM development executable has no bundled iPhone artifact.
// build-mac-bundle.sh replaces only this file in a disposable git archive, so
// the actual build's pin lives in the executable rather than a second resource.
enum BundledPhoneBuildPin {
    static let expected: BundledPhonePin? = nil
}
