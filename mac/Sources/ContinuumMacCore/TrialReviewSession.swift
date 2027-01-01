import Darwin
import Foundation

public enum TrialReviewProblem: Error, Equatable, Sendable {
    case unreadable, tooLarge, unsupportedCandidate, candidateRequired, challengeRequired, baselineIdentityChanged
}

public struct TrialCandidateSummary: Equatable, Sendable {
    public let version: String
    public let build: String
    public let packageSHA256: String
    public let profileSHA256: String
}

public enum TrialComparison: Equatable, Sendable {
    case firstSample
    case sameCandidateAndSentinel
    case changedPackageSameProfile
    case changedProfileSameSentinel
}

// Operator-facing local comparison only, not an install or refresh verdict.
// Baseline is deliberately held in memory; selecting a new candidate never
// silently replaces it. No device/credentials/network/backend are accessed.
public struct TrialReviewSession: Sendable {
    private struct Candidate: Sendable {
        let bytes: Data
        let plan: InstallPlan
        let summary: TrialCandidateSummary
    }
    private struct Baseline: Sendable {
        let candidate: TrialCandidateSummary
        let sentinelSHA256: String
    }

    private var candidate: Candidate?
    private var baseline: Baseline?
    public private(set) var activeChallenge: String?
    public private(set) var comparison: TrialComparison?

    public init() {}
    public var selected: TrialCandidateSummary? { candidate?.summary }
    public var baselineSummary: TrialCandidateSummary? { baseline?.candidate }

    public mutating func select(candidate bytes: Data) throws {
        // Clear stale results even on an attempted invalid selection.
        candidate = nil; activeChallenge = nil; comparison = nil
        guard bytes.count <= SigningRehearsal.largest else { throw TrialReviewProblem.tooLarge }
        let snapshot = bytes.withUnsafeBytes { Data($0) }
        var limits = ZipLimits()
        limits.entries = 1024
        limits.total = UInt64(SigningRehearsal.largest)
        limits.read = SigningRehearsal.largest
        let evidence = try PackageInspection.inspect(data: snapshot, limits: limits)
        guard evidence.app.identifier == DeviceTrialReportCheck.identifier, evidence.extensions.isEmpty, evidence.frameworks == 0,
              let version = evidence.app.version, !version.isEmpty, let build = evidence.app.build, !build.isEmpty
        else { throw TrialReviewProblem.unsupportedCandidate }
        if let baseline, baseline.candidate.version != version || baseline.candidate.build != build {
            throw TrialReviewProblem.baselineIdentityChanged
        }
        let root = "Payload/\(evidence.appName)/"
        let zip = try ZipArchive(data: snapshot, limits: limits)
        guard let profile = zip.entries.first(where: { $0.name == root + "embedded.mobileprovision" && !$0.isDirectory }),
              let program = zip.entries.first(where: { $0.name == root + evidence.app.executable && !$0.isDirectory }),
              program.size > 0, profile.size > 0 else { throw TrialReviewProblem.unsupportedCandidate }
        let digest = SigningIdentityMatcher.digest(snapshot)
        let profileHash = SigningIdentityMatcher.digest(try zip.read(profile))
        let summary = TrialCandidateSummary(version: version, build: build, packageSHA256: digest, profileSHA256: profileHash)
        // The report checker needs an exact expected file identity, not a
        // production reviewed plan. Sentinel signer and device here explicitly
        // convey no real signing or device authority; never expose this plan.
        let comparisonPlan = InstallPlan(kind: .fresh, device: "local-report-comparison", appIdentifier: DeviceTrialReportCheck.identifier,
            version: version, build: build, packageSHA256: digest, signedSHA256: digest,
            signerSHA256: LocalSigningTrial.fixtureSigner, profiles: ["host": profileHash], budget: ResourceBudget(), before: nil)
        candidate = Candidate(bytes: snapshot, plan: comparisonPlan, summary: summary)
    }

    @discardableResult public mutating func newChallenge() throws -> String {
        activeChallenge = nil; comparison = nil
        guard candidate != nil else { throw TrialReviewProblem.candidateRequired }
        let challenge = try DeviceTrialReportCheck.challenge()
        activeChallenge = challenge
        return challenge
    }

    @discardableResult public mutating func compare(report: Data, executable: Data) throws -> TrialComparison {
        comparison = nil
        guard let candidate else { throw TrialReviewProblem.candidateRequired }
        guard let challenge = activeChallenge else { throw TrialReviewProblem.challengeRequired }
        activeChallenge = nil // one attempt, including rejection
        let result = try DeviceTrialReportCheck.check(report: report, readBackExecutable: executable,
            expectedCandidate: candidate.bytes, plan: candidate.plan, challenge: challenge, previousSentinel: baseline?.sentinelSHA256)
        let matched: TrialComparison
        if let baseline {
            if baseline.candidate.packageSHA256 == candidate.summary.packageSHA256 { matched = .sameCandidateAndSentinel }
            else if baseline.candidate.profileSHA256 == candidate.summary.profileSHA256 { matched = .changedPackageSameProfile }
            else { matched = .changedProfileSameSentinel }
        } else {
            baseline = Baseline(candidate: candidate.summary, sentinelSHA256: result.sentinelSHA256)
            matched = .firstSample
        }
        comparison = matched
        return matched
    }

    // UI must ask the user first; never writes/deletes files or device data.
    public mutating func forgetBaseline() {
        baseline = nil; comparison = nil; activeChallenge = nil
    }

    // Bounded explicit local read. No symlinks or special files; no path or
    // raw error is returned for diagnostic displays.
    public static func readSelectedFile(_ url: URL, maximum: Int = SigningRehearsal.largest) throws -> Data {
        guard url.isFileURL, maximum >= 0, maximum <= SigningRehearsal.largest else { throw TrialReviewProblem.unreadable }
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw TrialReviewProblem.unreadable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), before.st_size >= 0
        else { throw TrialReviewProblem.unreadable }
        guard before.st_size <= Int64(maximum) else { throw TrialReviewProblem.tooLarge }
        var data = Data()
        do {
            while data.count <= maximum {
                guard let chunk = try handle.read(upToCount: min(64 * 1024, maximum + 1 - data.count)), !chunk.isEmpty else { break }
                data.append(chunk)
            }
        } catch { throw TrialReviewProblem.unreadable }
        var after = stat()
        guard fstat(fd, &after) == 0, Int64(data.count) == before.st_size, after.st_size == before.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw TrialReviewProblem.unreadable }
        return data
    }
}
