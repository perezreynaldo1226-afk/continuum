import Foundation

// Pure offline classifier mapping pinned SideSign, SideStore OperationError,
// and Minimuxer/DeviceGateway failures to plain-language guidance with strict
// secret redaction and conservative retry rules.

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

struct SigningDiagnostic: Equatable {
    let category: SigningDiagnosticCategory
    let title: String
    let explanation: String
    let recommendedActions: [String]
    let retrySafety: RetrySafety
    let sanitizedDetail: String?
}

struct SigningErrorInput: Equatable {
    let source: String
    let code: String?
    let rawMessage: String

    init(source: String, code: String? = nil, rawMessage: String) {
        self.source = source
        self.code = code
        self.rawMessage = rawMessage
    }
}

enum SigningDiagnostics {
    private static let maxDetailLength = 240

    private static let redactionPatterns: [(pattern: String, replacement: String)] = [
        (#"(?s)-----BEGIN [^-]+-----.*?-----END [^-]+-----"#, "[REDACTED_KEY_MATERIAL]"),
        (#"(?i)(authorization|x-apple-gs-token|x-apple-i-md|x-apple-i-md-m|cookie|set-cookie|password|app-specific[-_ ]?password|passcode|token|secret|adi\.pb)\s*[:=]\s*[^\s,;\n"']+"#, "$1=[REDACTED]"),
        (#"\b\d{6}\b"#, "[REDACTED_CODE]"),
    ]

    static func redactSecrets(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var output = trimmed
        for entry in redactionPatterns {
            if let regex = try? NSRegularExpression(pattern: entry.pattern, options: []) {
                let range = NSRange(output.startIndex..<output.endIndex, in: output)
                output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: entry.replacement)
            }
        }
        if output.count > maxDetailLength {
            let idx = output.index(output.startIndex, offsetBy: maxDetailLength)
            output = String(output[..<idx]) + "…"
        }
        return output
    }

    static func classify(_ input: SigningErrorInput) -> SigningDiagnostic {
        let haystack = "\(input.source) \(input.code ?? "") \(input.rawMessage)".lowercased()
        let detail = redactSecrets(input.rawMessage)

        func make(
            _ category: SigningDiagnosticCategory,
            title: String,
            explanation: String,
            actions: [String],
            retry: RetrySafety
        ) -> SigningDiagnostic {
            SigningDiagnostic(
                category: category,
                title: title,
                explanation: explanation,
                recommendedActions: actions,
                retrySafety: retry,
                sanitizedDetail: detail
            )
        }

        if containsAny(haystack, ["usercancelled", "user cancelled", "operation was cancelled"]) {
            return make(
                .userCancelled,
                title: "Action cancelled",
                explanation: "You cancelled this step before it finished.",
                actions: ["Start the action again when you are ready."],
                retry: .afterUserAction
            )
        }

        if containsAny(haystack, ["ambiguous", "unanswered app id", "unknown request", "unknownresult", "needsrecovery"]) {
            return make(
                .ambiguousTransaction,
                title: "Result is unconfirmed",
                explanation: "Apple or the installer may have already processed the previous request, so Continuum stopped instead of sending it again.",
                actions: [
                    "Do not retry the same write automatically.",
                    "Refresh the account's App ID list or inspect recovery status first.",
                    "Only continue after confirming the real current state.",
                ],
                retry: .neverAutoRetry
            )
        }

        if containsAny(haystack, ["accountrepairrequired", "account repair", "terms and conditions", "locked"]) {
            return make(
                .accountRepair,
                title: "Apple Account needs attention",
                explanation: "Apple asked you to review or repair this account before signing can continue.",
                actions: [
                    "Sign in on Apple's official account page to complete the requested step.",
                    "Return and sign in again after Apple confirms the account is clear.",
                ],
                retry: .neverAutoRetry
            )
        }

        if containsAny(haystack, ["requiresTwoFactor".lowercased(), "incorrectverificationcode", "invalid2fa", "two-factor", "verification code"]) {
            return make(
                .twoFactor,
                title: "Two-factor verification needed",
                explanation: "Apple requires a fresh six-digit verification code or rejected the previous code.",
                actions: [
                    "Request a new code on a trusted Apple device.",
                    "Enter the code carefully and avoid repeated rapid attempts.",
                ],
                retry: .afterUserAction
            )
        }

        if containsAny(haystack, ["incorrectcredentials", "appspecificpassword", "app-specific password", "notauthenticated", "noteams", "no development teams"]) {
            return make(
                .credentials,
                title: "Sign-in problem",
                explanation: "The Apple Account credentials were rejected, missing, or not associated with a signing team.",
                actions: [
                    "Verify your Apple Account email and password (or app-specific password if requested).",
                    "Make sure you are signed in to the intended account.",
                ],
                retry: .neverAutoRetry
            )
        }

        if containsAny(haystack, ["invalidanisette", "anisette", "adi.pb", "authenticationhandshakefailed"]) {
            return make(
                .anisette,
                title: "Device verification data rejected",
                explanation: "Apple rejected the Anisette sign-in verification data used for this session.",
                actions: [
                    "Check your device date and time are set automatically.",
                    "If using remote Anisette, confirm the configured server is reachable and trusted.",
                    "Reset provisioned Anisette data only if prompted, then sign in again.",
                ],
                retry: .afterUserAction
            )
        }

        if containsAny(haystack, ["maximumappidlimit", "maximum app id", "notenoughappids", "app id limit", "10 app id"]) {
            return make(
                .appIDQuota,
                title: "Weekly App ID limit reached",
                explanation: "This free Apple Account cannot register more new App IDs until existing ones expire from Apple's 7-day rolling window.",
                actions: [
                    "Already-registered apps and extensions can still renew without creating new App IDs.",
                    "Wait for unused App IDs to expire or review optional extensions in the App ID budget estimator.",
                ],
                retry: .neverAutoRetry
            )
        }

        if containsAny(haystack, ["bundleidentifierunavailable", "identifiertaken", "appiddoesnotexist", "invalidbundleidentifier", "invalidappidname"]) {
            return make(
                .appIDConflict,
                title: "App ID conflict or mismatch",
                explanation: "The requested bundle identifier is invalid, missing from this team, or already reserved elsewhere.",
                actions: [
                    "Check that you are signed into the same Apple team that originally installed the app.",
                    "Do not rename an installed app's identifier automatically; verify the team's App ID list first.",
                ],
                retry: .neverAutoRetry
            )
        }

        if containsAny(haystack, [
            "certificateexpired", "certificaterevoked", "customcertificateexpired", "customcertificaterevoked",
            "certificatedoesnotexist", "toomanycertificates", "invalidcertificaterequest",
            "pkcs12importfailed", "decryptionfailed", "missingprivatekey", "certificateerror",
        ]) {
            return make(
                .certificate,
                title: "Signing certificate problem",
                explanation: "The signing certificate is expired, revoked, missing its private key, does not match this team, or hit Apple's certificate limit.",
                actions: [
                    "Verify the certificate password and confirm the matching .p12 private key is imported.",
                    "Avoid revoking an active certificate until you confirm another app does not depend on it.",
                    "Renew or replace the certificate deliberately after backing up app data.",
                ],
                retry: .neverAutoRetry
            )
        }

        if containsAny(haystack, [
            "missingprovisioningprofile", "provisioningprofiledoesnotexist", "invalidprovisioningprofile",
            "mobileprovision", "missingappgroup", "invalidappgroup", "appgroupdoesnotexist",
        ]) {
            return make(
                .provisioning,
                title: "Provisioning profile problem",
                explanation: "No valid provisioning profile matched this app's bundle identifier, device UDID, signing certificate, or App Group entitlements.",
                actions: [
                    "Refresh provisioning profiles for the exact team and bundle identifier.",
                    "Confirm the profile is unexpired and includes this device and matching certificate.",
                    "Verify App Group entitlements match the installed copy.",
                ],
                retry: .afterUserAction
            )
        }

        if containsAny(haystack, [
            "invalidpairing", "pairingnotloaded", "pairingnotcomplete", "unknownudid",
            "invaliddeviceid", "devicealreadyregistered",
        ]) {
            return make(
                .pairing,
                title: "Device pairing problem",
                explanation: "Continuum could not verify a valid pairing file or UDID for this device.",
                actions: [
                    "Confirm the pairing file belongs to this exact device and has not been invalidated by an iOS update or trust reset.",
                    "Re-import a trusted pairing file or use computer-assisted pairing as fallback.",
                ],
                retry: .afterUserAction
            )
        }

        if containsAny(haystack, [
            "novpn", "invalidvpn", "minimuxernotstarted", "muxernotlistening", "nodevice",
            "createdebug", "createinstproxy", "createlockdown", "createcoredevice",
            "createsoftwaretunnel", "xpchandshake", "devicegatewayerror", "unabletoconnectsidejit",
        ]) {
            return make(
                .deviceConnection,
                title: "Local device connection unavailable",
                explanation: "The loopback VPN or on-device communication service needed for renewal/installation is not ready.",
                actions: [
                    "Enable the local loopback VPN and keep the device unlocked on Wi-Fi.",
                    "Confirm the pairing helper service is running, then run a read-only connection check.",
                ],
                retry: .safeReadOnlyCheck
            )
        }

        if containsAny(haystack, ["noconnection", "notreachable", "timedout", "timed out", "toomanyattempts"]) {
            return make(
                .network,
                title: "Network or rate-limit interruption",
                explanation: "The connection timed out or Apple temporarily limited requests.",
                actions: [
                    "Check Wi-Fi/internet connectivity before trying a read-only status refresh.",
                    "If a write request was already sent, inspect portal state instead of retrying immediately.",
                ],
                retry: .safeReadOnlyCheck
            )
        }

        if containsAny(haystack, ["missingappbundle", "missinginfoplist", "invalidapp"]) {
            return make(
                .bundleValidation,
                title: "App package validation failed",
                explanation: "The app bundle is missing required files (such as Info.plist) or failed structural checks.",
                actions: [
                    "Re-download or re-import the IPA from a trusted source.",
                    "Do not install incomplete or modified packages that fail verification.",
                ],
                retry: .neverAutoRetry
            )
        }

        return make(
            .unknown,
            title: "Unexpected signing error",
            explanation: "The error did not match a known signing or connection issue. Sensitive fields have been redacted.",
            actions: [
                "Inspect the redacted detail below and check account/portal status with a read-only refresh.",
                "Do not repeatedly retry write operations until the cause is understood.",
            ],
            retry: .neverAutoRetry
        )
    }

    private static func containsAny(_ haystack: String, _ needles: [String]) -> Bool {
        needles.contains { haystack.contains($0) }
    }
}
