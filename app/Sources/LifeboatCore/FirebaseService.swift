import Foundation

/// Where the database lives. Both are free-plan ("Spark") multi-region locations.
public enum DatabaseLocation: String, CaseIterable, Sendable {
    case europe = "eur3"
    case unitedStates = "nam5"

    public var label: String { self == .europe ? "Europe" : "United States" }

    /// Europe for European regions, otherwise the United States.
    public static func defaultFor(_ locale: Locale = .current) -> DatabaseLocation {
        let eu: Set<String> = ["AT", "BE", "BG", "HR", "CY", "CZ", "DK", "EE", "FI", "FR", "DE", "GR", "HU", "IE",
                               "IT", "LV", "LT", "LU", "MT", "NL", "PL", "PT", "RO", "SK", "SI", "ES", "SE",
                               "GB", "NO", "CH", "IS", "LI", "UA", "RS", "BA", "ME", "MK", "AL", "MD"]
        let region = locale.region?.identifier ?? ""
        return eu.contains(region) ? .europe : .unitedStates
    }
}

public enum FirebaseError: Error, Equatable, CustomStringConvertible {
    /// Firebase terms not accepted yet (the user accepts them in the browser).
    case termsNotAccepted
    /// The project ID is taken; try another one.
    case projectIDTaken
    /// The Firebase CLI is x86_64 only; Apple silicon needs Rosetta for it.
    case rosettaNeeded
    case cancelled
    case failed(String)

    public var description: String {
        switch self {
        case .termsNotAccepted: return "The Firebase terms have not been accepted yet."
        case .projectIDTaken: return "That project ID is already taken."
        case .rosettaNeeded: return "Google's Firebase tool needs Rosetta on this Mac."
        case .cancelled: return "Stopped."
        case .failed(let s): return s
        }
    }
}

/// Everything Lifeboat does with Google and Firebase. The real implementation
/// drives Google's Firebase CLI; the fake one (tests) only records calls.
public protocol FirebaseService: AnyObject, Sendable {
    /// Download and check the tools. Reports a fraction 0...1 when known.
    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws
    /// Google sign-in in the browser. Returns the Google account's email.
    func signIn(onURL: @escaping @Sendable (URL) -> Void) async throws -> String
    func createProject(id: String, displayName: String) async throws
    func addFirebase(projectID: String) async throws
    /// Returns the app ID.
    func createAppleApp(projectID: String, bundleID: String) async throws -> String
    func downloadConfig(projectID: String, appID: String, to file: URL) async throws
    func enableFirestore(projectID: String) async throws
    func createDatabase(projectID: String, location: DatabaseLocation) async throws
    /// Whether Email/Password sign-in is on. A failed or unreadable answer is
    /// reported as an error, never as "off".
    func emailSignIn(projectID: String) async -> EmailSignInState
    /// Returns the new account's UID.
    func createAccount(projectID: String, email: String, password: String) async throws -> String
    func disableSignUp(projectID: String) async throws
    func deployRules(projectID: String, rules: String) async throws
    /// Reads the full documents directly in sync/sidebar/<uid>, every page,
    /// strictly. Anything Lifeboat cannot account for (an answer it cannot
    /// read, nested data, a document without a time, too many) makes the
    /// listing "uncertain". It never reports "empty" for "could not read":
    /// a failed request throws.
    func listSidebarCopy(projectID: String, uid: String) async throws -> RemoteListing
    /// Deletes exactly these documents in one atomic commit, each only if
    /// unchanged since listed: all are deleted or none. Never recursive.
    /// `lastCheck` runs as the very last step before the commit is sent
    /// (after any sign-in refresh, with nothing awaited in between); if it
    /// names a problem, nothing is sent and this throws.
    func deleteSidebarDocuments(projectID: String, uid: String, documents: [RemoteDocument],
                                lastCheck: @escaping @Sendable () -> String?) async throws
    /// True when a Google sign-in from Lifeboat may still be stored.
    var hasStoredSignIn: Bool { get }
    /// Signs out of Google, then removes everything the Firebase tool keeps
    /// on this Mac (sign-in, settings, cache, debug logs). Says what worked.
    func signOut() async -> SignOutReport
    /// Removes everything the Firebase tool keeps on this Mac, without
    /// starting it (startup and quitting). True when nothing is left.
    func removeLocalFiles() -> Bool
}

public enum EmailSignInState: Equatable, Sendable {
    case on, off
    case error(String)
}

/// One document as Firestore returned it: its name, its update time, and the
/// whole document (all fields) as JSON, for the export.
public struct RemoteDocument: Equatable, Sendable {
    public let name: String        // full resource name
    public let updateTime: String
    public let json: Data
    public init(name: String, updateTime: String, json: Data) {
        self.name = name
        self.updateTime = updateTime
        self.json = json
    }
    public var id: String { String(name.split(separator: "/").last ?? "") }
}

public struct RemoteListing: Equatable, Sendable {
    public let documents: [RemoteDocument]
    /// Why Lifeboat cannot clear this safely, if it cannot.
    public let uncertain: String?
    public init(documents: [RemoteDocument], uncertain: String?) {
        self.documents = documents
        self.uncertain = uncertain
    }
}

public struct SignOutReport: Equatable, Sendable {
    public enum Tool: Equatable, Sendable {
        /// No stored sign-in: nothing to sign out of.
        case notNeeded
        /// The Firebase tool signed out and printed no warning. (Google does
        /// not let Lifeboat check the revocation itself.)
        case signedOut
        /// The tool signed out locally but warned (it may not have revoked
        /// its access in the Google account).
        case unconfirmed
        /// The tool is missing or not verified, so it was not run.
        case skippedUnverified
        case failed(String)
    }
    public let tool: Tool
    /// Nothing of the Firebase tool's is left on this Mac (sign-in, settings,
    /// cache, debug logs).
    public let localRemoved: Bool
    public init(tool: Tool, localRemoved: Bool) {
        self.tool = tool
        self.localRemoved = localRemoved
    }
    public var clean: Bool { localRemoved && (tool == .signedOut || tool == .notNeeded) }
    public static let revokeURL = URL(string: "https://myaccount.google.com/permissions")!
}

public enum Firebase {
    public static func consoleURL() -> URL { URL(string: "https://console.firebase.google.com/")! }
    public static func providersURL(projectID: String) -> URL {
        URL(string: "https://console.firebase.google.com/project/\(projectID)/authentication/providers")!
    }

    /// "arc-lifeboat-" plus six random letters or digits (project IDs are 6-30
    /// characters: lowercase letters, digits, hyphens, starting with a letter).
    public static func newProjectID() -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return "arc-lifeboat-" + String((0..<6).map { _ in chars.randomElement()! })
    }

    public static func isValidUID(_ uid: String) -> Bool {
        uid.range(of: "^[A-Za-z0-9]{20,128}$", options: .regularExpression) != nil
    }

    /// The only rule: the one account, by UID. Same text as `lifeboat rules`.
    public static func rules(uid: String) -> String {
        """
        rules_version = '2';
        service cloud.firestore {
          match /databases/{database}/documents {
            // Only your own account can read or write.
            match /{document=**} {
              allow read, write: if request.auth != null && request.auth.uid == "\(uid)";
            }
          }
        }

        """
    }
}
