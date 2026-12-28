import Foundation

// Pure offline classifier mapping typed SideSign, SideStore OperationError,
// and Minimuxer/DeviceGateway codes to static plain-language guidance.
//
// SECURITY: Never echoes arbitrary raw error strings (which can contain Bearer tokens,
// quoted passwords, JSON secrets, or multi-value Cookie headers). Only allowlisted
// typed error codes and static messages are ever emitted.
//
// SAFETY: Explicit `transactionState` overrides all retry guidance (including
// cancellation) when a write request may already have been dispatched.

enum SigningDiagnosticCategory: String, Equatable, CaseIterable {
    case credentials
    case twoFactor
    case accountRepair
    case anisette
    case certificate
    case provisioning
    case appIDQuota
    case appIDConflict
    case ambiguousTransaction
    case pairing
    case network
    case deviceConnection
    case bundleValidation
    case userCancelled
    case unknown
}

enum RetrySafety: String, Equatable {
    case neverAutoRetry
    case afterUserAction
    case safeReadOnlyCheck
}

enum TransactionDispatchState: String, Equatable {
    case notDispatched
    case dispatchedOrUncertain
}

struct SigningDiagnostic: Equatable {
    let category: SigningDiagnosticCategory
    let title: String
    let explanation: String
    let recommendedActions: [String]
    let retrySafety: RetrySafety
    /// Allowlisted typed error code identifier only; never arbitrary raw message text.
    let typedCode: String?
}

struct SigningErrorInput: Equatable {
    let source: String
    let code: String?
    let transactionState: TransactionDispatchState

    init(source: String, code: String? = nil, transactionState: TransactionDispatchState) {
        self.source = source
        self.code = code
        self.transactionState = transactionState
    }
}

enum SigningDiagnostics {
    private static let allowlistedCodes: [String: SigningDiagnosticCategory] = [
        // Cancellation
        "usercancelled": .userCancelled,

        // Ambiguous / recovery
        "unknownresult": .ambiguousTransaction,
        "needsrecovery": .ambiguousTransaction,
        "unansweredappidrequest": .ambiguousTransaction,

        // Account repair / auth / 2FA / Anisette
        "accountrepairrequired": .accountRepair,
        "requirestwofactorauthentication": .twoFactor,
        "incorrectverificationcode": .twoFactor,
        "invalid2faresponse": .twoFactor,
        "incorrectcredentials": .credentials,
        "appspecificpasswordrequired": .credentials,
        "notauthenticated": .credentials,
        "noteams": .credentials,
        "invalidanisettedata": .anisette,
        "authenticationhandshakefailed": .anisette,

        // App IDs
        "maximumappidlimitreached": .appIDQuota,
        "notenoughappids": .appIDQuota,
        "bundleidentifierunavailable": .appIDConflict,
        "identifiertaken": .appIDConflict,
        "appiddoesnotexist": .appIDConflict,
        "invalidbundleidentifier": .appIDConflict,
        "invalidappidname": .appIDConflict,

        // Certificates
        "certificateexpired": .certificate,
        "certificaterevoked": .certificate,
        "customcertificateexpired": .certificate,
        "customcertificaterevoked": .certificate,
        "certificatedoesnotexist": .certificate,
        "toomanycertificates": .certificate,
        "invalidcertificaterequest": .certificate,
        "pkcs12importfailed": .certificate,
        "pkcs12exportfailed": .certificate,
        "csrgenerationfailed": .certificate,
        "decryptionfailed": .certificate,
        "missingprivatekey": .certificate,

        // Provisioning
        "missingprovisioningprofile": .provisioning,
        "provisioningprofiledoesnotexist": .provisioning,
        "invalidprovisioningprofileidentifier": .provisioning,
        "missingappgroup": .provisioning,
        "invalidappgroup": .provisioning,
        "appgroupdoesnotexist": .provisioning,

        // Pairing
        "invalidpairing": .pairing,
        "invalidpairingfile": .pairing,
        "pairingnotloaded": .pairing,
        "pairingnotcomplete": .pairing,
        "unknownudid": .pairing,
        "invaliddeviceid": .pairing,
        "devicealreadyregistered": .pairing,

        // Local device connection / VPN / minimuxer
        "novpn": .deviceConnection,
        "invalidvpn": .deviceConnection,
        "minimuxernotstarted": .deviceConnection,
        "notstarted": .deviceConnection,
        "muxernotlistening": .deviceConnection,
        "nodevice": .deviceConnection,
        "createdebug": .deviceConnection,
        "createinstproxy": .deviceConnection,
        "createlockdown": .deviceConnection,
        "createcoredevice": .deviceConnection,
        "createsoftwaretunnel": .deviceConnection,
        "xpchandshake": .deviceConnection,
        "unabletoconnectsidejit": .deviceConnection,

        // Network / rate limits
        "noconnection": .network,
        "notreachable": .network,
        "timedout": .network,
        "toomanyattempts": .network,

        // Bundle validation
        "missingappbundle": .bundleValidation,
        "missinginfoplist": .bundleValidation,
        "invalidapp": .bundleValidation,
    ]

    private static let allowlistedSources: Set<String> = [
        "sidesign", "sidestore", "minimuxer", "devicegateway", "updatejournal", "updateplan",
    ]

    static func classify(_ input: SigningErrorInput) -> SigningDiagnostic {
        let normalizedSource = input.source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedCode = input.code?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matchedCode = normalizedCode.flatMap { allowlistedCodes[$0] != nil ? $0 : nil }
        let safeCode: String? = (allowlistedSources.contains(normalizedSource) || matchedCode != nil)
            ? matchedCode
            : nil

        // Explicit dispatch uncertainty overrides ALL other categories (including cancellation).
        if input.transactionState == .dispatchedOrUncertain {
            return diagnostic(for: .ambiguousTransaction, typedCode: safeCode)
        }

        if let matchedCode, let category = allowlistedCodes[matchedCode] {
            return diagnostic(for: category, typedCode: safeCode)
        }

        return diagnostic(for: .unknown, typedCode: nil)
    }

    private static func diagnostic(for category: SigningDiagnosticCategory, typedCode: String?) -> SigningDiagnostic {
        switch category {
        case .userCancelled:
            return SigningDiagnostic(
                category: .userCancelled,
                title: "Action cancelled",
                explanation: "You cancelled this step before any write request was sent.",
                recommendedActions: ["Start the action again when you are ready."],
                retrySafety: .afterUserAction,
                typedCode: typedCode
            )
        case .ambiguousTransaction:
            return SigningDiagnostic(
                category: .ambiguousTransaction,
                title: "Result is unconfirmed",
                explanation: "A previous write request may already have been processed by Apple or the installer, so Continuum stopped instead of sending it again.",
                recommendedActions: [
                    "Do not retry the same write automatically.",
                    "Refresh the account's App ID list or inspect recovery status first.",
                    "Only continue after confirming the real current state.",
                ],
                retrySafety: .neverAutoRetry,
                typedCode: typedCode
            )
        case .accountRepair:
            return SigningDiagnostic(
                category: .accountRepair,
                title: "Apple Account needs attention",
                explanation: "Apple asked you to review or repair this account before signing can continue.",
                recommendedActions: [
                    "Sign in on Apple's official account page to complete the requested step.",
                    "Return and sign in again after Apple confirms the account is clear.",
                ],
                retrySafety: .neverAutoRetry,
                typedCode: typedCode
            )
        case .twoFactor:
            return SigningDiagnostic(
                category: .twoFactor,
                title: "Two-factor verification needed",
                explanation: "Apple requires a fresh six-digit verification code or rejected the previous code.",
                recommendedActions: [
                    "Request a new code on a trusted Apple device.",
                    "Enter the code carefully and avoid repeated rapid attempts.",
                ],
                retrySafety: .afterUserAction,
                typedCode: typedCode
            )
        case .credentials:
            return SigningDiagnostic(
                category: .credentials,
                title: "Sign-in problem",
                explanation: "The Apple Account credentials were rejected, missing, or not associated with a signing team.",
                recommendedActions: [
                    "Verify your Apple Account email and password (or app-specific password if requested).",
                    "Make sure you are signed in to the intended account.",
                ],
                retrySafety: .neverAutoRetry,
                typedCode: typedCode
            )
        case .anisette:
            return SigningDiagnostic(
                category: .anisette,
                title: "Device verification data rejected",
                explanation: "Apple rejected the Anisette sign-in verification data used for this session.",
                recommendedActions: [
                    "Check your device date and time are set automatically.",
                    "If using remote Anisette, confirm the configured server is reachable and trusted.",
                    "Reset provisioned Anisette data only if prompted, then sign in again.",
                ],
                retrySafety: .afterUserAction,
                typedCode: typedCode
            )
        case .appIDQuota:
            return SigningDiagnostic(
                category: .appIDQuota,
                title: "Weekly App ID limit reached",
                explanation: "This free Apple Account cannot register more new App IDs until existing ones expire from Apple's 7-day rolling window.",
                recommendedActions: [
                    "Already-registered apps and extensions can still renew without creating new App IDs.",
                    "Wait for unused App IDs to expire or review optional extensions in the App ID budget estimator.",
                ],
                retrySafety: .neverAutoRetry,
                typedCode: typedCode
            )
        case .appIDConflict:
            return SigningDiagnostic(
                category: .appIDConflict,
                title: "App ID conflict or mismatch",
                explanation: "The requested bundle identifier is invalid, missing from this team, or already reserved elsewhere.",
                recommendedActions: [
                    "Check that you are signed into the same Apple team that originally installed the app.",
                    "Do not rename an installed app's identifier automatically; verify the team's App ID list first.",
                ],
                retrySafety: .neverAutoRetry,
                typedCode: typedCode
            )
        case .certificate:
            return SigningDiagnostic(
                category: .certificate,
                title: "Signing certificate problem",
                explanation: "The signing certificate is expired, revoked, missing its private key, does not match this team, or hit Apple's certificate limit.",
                recommendedActions: [
                    "Verify the certificate password and confirm the matching .p12 private key is imported.",
                    "Avoid revoking an active certificate until you confirm another app does not depend on it.",
                    "Renew or replace the certificate deliberately after backing up app data.",
                ],
                retrySafety: .neverAutoRetry,
                typedCode: typedCode
            )
        case .provisioning:
            return SigningDiagnostic(
                category: .provisioning,
                title: "Provisioning profile problem",
                explanation: "No valid provisioning profile matched this app's bundle identifier, device UDID, signing certificate, or App Group entitlements.",
                recommendedActions: [
                    "Refresh provisioning profiles for the exact team and bundle identifier.",
                    "Confirm the profile is unexpired and includes this device and matching certificate.",
                    "Verify App Group entitlements match the installed copy.",
                ],
                retrySafety: .afterUserAction,
                typedCode: typedCode
            )
        case .pairing:
            return SigningDiagnostic(
                category: .pairing,
                title: "Device pairing problem",
                explanation: "Continuum could not verify a valid pairing file or UDID for this device.",
                recommendedActions: [
                    "Confirm the pairing file belongs to this exact device and has not been invalidated by an iOS update or trust reset.",
                    "Re-import a trusted pairing file or use computer-assisted pairing as fallback.",
                ],
                retrySafety: .afterUserAction,
                typedCode: typedCode
            )
        case .deviceConnection:
            return SigningDiagnostic(
                category: .deviceConnection,
                title: "Local device connection unavailable",
                explanation: "The loopback VPN or on-device communication service needed for renewal/installation is not ready.",
                recommendedActions: [
                    "Enable the local loopback VPN and keep the device unlocked on Wi-Fi.",
                    "Confirm the pairing helper service is running, then run a read-only connection check.",
                ],
                retrySafety: .safeReadOnlyCheck,
                typedCode: typedCode
            )
        case .network:
            return SigningDiagnostic(
                category: .network,
                title: "Network or rate-limit interruption",
                explanation: "The connection timed out or Apple temporarily limited requests.",
                recommendedActions: [
                    "Check Wi-Fi/internet connectivity before trying a read-only status refresh.",
                    "If a write request was already sent, inspect portal state instead of retrying immediately.",
                ],
                retrySafety: .safeReadOnlyCheck,
                typedCode: typedCode
            )
        case .bundleValidation:
            return SigningDiagnostic(
                category: .bundleValidation,
                title: "App package validation failed",
                explanation: "The app bundle is missing required files (such as Info.plist) or failed structural checks.",
                recommendedActions: [
                    "Re-download or re-import the IPA from a trusted source.",
                    "Do not install incomplete or modified packages that fail verification.",
                ],
                retrySafety: .neverAutoRetry,
                typedCode: typedCode
            )
        case .unknown:
            return SigningDiagnostic(
                category: .unknown,
                title: "Unexpected signing error",
                explanation: "The error did not match a known typed signing or connection code. Raw error text is omitted to protect account and certificate secrets.",
                recommendedActions: [
                    "Inspect account and portal status with a read-only refresh.",
                    "Do not repeatedly retry write operations until the cause is understood.",
                ],
                retrySafety: .neverAutoRetry,
                typedCode: nil
            )
        }
    }
}
