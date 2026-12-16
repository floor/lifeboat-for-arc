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
    func emailSignInEnabled(projectID: String) async throws -> Bool
    /// Returns the new account's UID.
    func createAccount(projectID: String, email: String, password: String) async throws -> String
    func disableSignUp(projectID: String) async throws
    func deployRules(projectID: String, rules: String) async throws
    /// Deletes only sync/sidebar/<uid> and everything under it.
    func clearSidebarCopy(projectID: String, uid: String) async throws
    /// Signs out of Google and forgets the tokens. Never throws.
    func signOut() async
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
