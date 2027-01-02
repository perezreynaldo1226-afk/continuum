// Continuum Next — AccountEngine: Allowlisted, non-echoing portal/signing diagnostics.
// Adapted from `qualification/phase4_gemini/SigningDiagnostics.swift`.
//
// SECURITY: Never echoes arbitrary raw error strings. Unknown sources fail closed
// to `.unknown` / `.neverAutoRetry`.
// SAFETY: `.dispatchedOrUncertain` overrides all other categories (including cancellation)
// so ambiguous account writes are never retried automatically.

import Foundation

public enum AccountDiagnosticCategory: String, Codable, Equatable, CaseIterable, Sendable {
    case credentials
    case twoFactor
    case accountRepair
    case anisette
    case certificate
    case provisioning
    case appIDQuota
    case appIDConflict
    case ambiguousTransaction
    case network
    case userCancelled
    case unknown
}

public enum RetrySafety: String, Codable, Equatable, Sendable {
    case neverAutoRetry
    case afterUserAction
    case safeReadOnlyCheck
}

public enum TransactionDispatchState: String, Codable, Equatable, Sendable {
    case notDispatched
    case dispatchedOrUncertain
}

public struct AccountDiagnostic: Codable, Equatable, Sendable {
    public let category: AccountDiagnosticCategory
    public let title: String
    public let explanation: String
    public let recommendedActions: [String]
    public let retrySafety: RetrySafety
    /// Allowlisted typed error code only; never arbitrary raw message text.
    public let typedCode: String?

    public init(
        category: AccountDiagnosticCategory,
        title: String,
        explanation: String,
        recommendedActions: [String],
        retrySafety: RetrySafety,
        typedCode: String?
    ) {
        self.category = category
        self.title = title
        self.explanation = explanation
        self.recommendedActions = recommendedActions
        self.retrySafety = retrySafety
        self.typedCode = typedCode
    }
}

public struct AccountErrorInput: Equatable, Sendable {
    public let source: String
    public let code: String?
    public let transactionState: TransactionDispatchState

    public init(source: String, code: String? = nil, transactionState: TransactionDispatchState) {
        self.source = source
        self.code = code
        self.transactionState = transactionState
    }
}

public enum AccountDiagnostics {
    private struct SourceCodeKey: Hashable {
        let source: String
        let code: String
    }

    private static let allowlistedSourceCodes: [SourceCodeKey: AccountDiagnosticCategory] = [
        .init(source: "portal", code: "usercancelled"): .userCancelled,
        .init(source: "portal", code: "accountrepairrequired"): .accountRepair,
        .init(source: "portal", code: "requirestwofactorauthentication"): .twoFactor,
        .init(source: "portal", code: "incorrectverificationcode"): .twoFactor,
        .init(source: "portal", code: "incorrectcredentials"): .credentials,
        .init(source: "portal", code: "appspecificpasswordrequired"): .credentials,
        .init(source: "portal", code: "noteams"): .credentials,
        .init(source: "portal", code: "invalidanisettedata"): .anisette,
        .init(source: "portal", code: "maximumappidlimitreached"): .appIDQuota,
        .init(source: "portal", code: "bundleidentifierunavailable"): .appIDConflict,
        .init(source: "portal", code: "invalidbundleidentifier"): .appIDConflict,
        .init(source: "portal", code: "toomanycertificates"): .certificate,
        .init(source: "portal", code: "certificatedoesnotexist"): .certificate,
        .init(source: "portal", code: "certificateexpired"): .certificate,
        .init(source: "portal", code: "certificaterevoked"): .certificate,
        .init(source: "portal", code: "missingprovisioningprofile"): .provisioning,
        .init(source: "portal", code: "toomanyattempts"): .network,
        .init(source: "portal", code: "timedout"): .network,
        .init(source: "accountledger", code: "unansweredappidrequest"): .ambiguousTransaction,
        .init(source: "accountledger", code: "notenoughappids"): .appIDQuota,
    ]

    public static func classify(_ input: AccountErrorInput) -> AccountDiagnostic {
        let normalizedSource = input.source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedCode = input.code?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matchedKey = normalizedCode.map { SourceCodeKey(source: normalizedSource, code: $0) }
        let matchedCategory = matchedKey.flatMap { allowlistedSourceCodes[$0] }
        let safeCode = matchedCategory != nil ? matchedKey?.code : nil

        if input.transactionState == .dispatchedOrUncertain {
            return diagnostic(for: .ambiguousTransaction, typedCode: safeCode)
        }
        if let matchedCategory {
            return diagnostic(for: matchedCategory, typedCode: safeCode)
        }
        return diagnostic(for: .unknown, typedCode: nil)
    }

    private static func diagnostic(for category: AccountDiagnosticCategory, typedCode: String?) -> AccountDiagnostic {
        switch category {
        case .userCancelled:
            return AccountDiagnostic(
                category: .userCancelled,
                title: "Action cancelled",
                explanation: "You cancelled this step before any account change was sent.",
                recommendedActions: ["Start the action again when you are ready."],
                retrySafety: .afterUserAction,
                typedCode: typedCode
            )
        case .ambiguousTransaction:
            return AccountDiagnostic(
                category: .ambiguousTransaction,
                title: "Account request unconfirmed",
                explanation: "A previous account request may already have been processed by Apple, so Continuum stopped instead of sending it again.",
                recommendedActions: [
                    "Do not retry the same registration automatically.",
                    "Refresh the account's App ID list first.",
                ],
                retrySafety: .neverAutoRetry,
                typedCode: typedCode
            )
        case .accountRepair:
            return AccountDiagnostic(
                category: .accountRepair,
                title: "Apple Account needs attention",
                explanation: "Apple asked you to review or repair this account before continuing.",
                recommendedActions: ["Sign in on Apple's official account page to complete the requested step."],
                retrySafety: .neverAutoRetry,
                typedCode: typedCode
            )
        case .twoFactor:
            return AccountDiagnostic(
                category: .twoFactor,
                title: "Two-factor verification needed",
                explanation: "Apple requires a fresh six-digit verification code or rejected the previous code.",
                recommendedActions: ["Request a new code on a trusted Apple device and enter it carefully."],
                retrySafety: .afterUserAction,
                typedCode: typedCode
            )
        case .credentials:
            return AccountDiagnostic(
                category: .credentials,
                title: "Sign-in problem",
                explanation: "The Apple Account credentials were rejected, missing, or have no signing team.",
                recommendedActions: ["Check your Apple Account sign-in details and team membership."],
                retrySafety: .neverAutoRetry,
                typedCode: typedCode
            )
        case .anisette:
            return AccountDiagnostic(
                category: .anisette,
                title: "Device verification data rejected",
                explanation: "Apple rejected the Anisette verification data used for this session.",
                recommendedActions: ["Check automatic date and time settings and Anisette configuration."],
                retrySafety: .afterUserAction,
                typedCode: typedCode
            )
        case .certificate:
            return AccountDiagnostic(
                category: .certificate,
                title: "Signing certificate issue",
                explanation: "No valid signing certificate was available, or the account reached its certificate limit.",
                recommendedActions: ["Inspect existing certificates before creating or revoking one."],
                retrySafety: .neverAutoRetry,
                typedCode: typedCode
            )
        case .provisioning:
            return AccountDiagnostic(
                category: .provisioning,
                title: "Provisioning profile unavailable",
                explanation: "Apple did not return a matching provisioning profile for this app and device.",
                recommendedActions: ["Verify device registration and App ID entitlements."],
                retrySafety: .safeReadOnlyCheck,
                typedCode: typedCode
            )
        case .appIDQuota:
            return AccountDiagnostic(
                category: .appIDQuota,
                title: "App ID limit reached",
                explanation: "Free Apple Accounts can register at most 10 App IDs in a rolling 7-day window.",
                recommendedActions: ["Review the App ID budget estimate or omit optional extensions."],
                retrySafety: .neverAutoRetry,
                typedCode: typedCode
            )
        case .appIDConflict:
            return AccountDiagnostic(
                category: .appIDConflict,
                title: "App ID conflict",
                explanation: "The requested bundle identifier is invalid or already claimed by another team.",
                recommendedActions: ["Use a unique bundle identifier suffix for your team."],
                retrySafety: .neverAutoRetry,
                typedCode: typedCode
            )
        case .network:
            return AccountDiagnostic(
                category: .network,
                title: "Network issue before dispatch",
                explanation: "Apple's servers could not be reached before the request was sent.",
                recommendedActions: ["Check your internet connection and try again."],
                retrySafety: .safeReadOnlyCheck,
                typedCode: typedCode
            )
        case .unknown:
            return AccountDiagnostic(
                category: .unknown,
                title: "Account step could not be completed",
                explanation: "An unrecognized account error occurred. Continuum stopped to protect your account.",
                recommendedActions: ["Refresh account state before retrying."],
                retrySafety: .neverAutoRetry,
                typedCode: nil
            )
        }
    }
}
