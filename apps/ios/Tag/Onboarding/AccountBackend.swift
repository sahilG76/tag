import APIClient
import Foundation
import OSLog

/// The signed-in user's profile as `GET /v1/me` answers.
struct AccountProfile: Codable, Equatable, Sendable {
    /// The display name, or before the profile is made, the name from Apple or Google (possibly empty).
    let name: String
    /// `nil` until the profile is made.
    let username: String?
    let pronouns: String?
    /// The profile photo's prefix on the image CDN, or `nil` for initials.
    let photoKey: String?

    /// Whether typed text is this person's username, whatever its case, the spaces around it or a leading `@`.
    ///
    /// - Parameter typed: The username as typed.
    /// - Returns: `false` for empty text, and for everything until the profile is made.
    func hasUsername(_ typed: String) -> Bool {
        guard let username else { return false }
        return MakeProfileModel.normalized(typed) == MakeProfileModel.normalized(username)
    }
}

/// What the live username check found.
enum UsernameAvailability: Equatable, Sendable {
    case available
    case taken(suggestions: [String])
    case invalid(suggestions: [String])
    /// Too many checks. Try again after `retryAfter` seconds.
    case rateLimited(retryAfter: Int)
}

/// The answer to setting a username.
enum UsernameUpdate: Equatable, Sendable {
    /// Saved. `madeProfile` is true when this call made the profile, the user's first username.
    case saved(madeProfile: Bool)
    case taken(suggestions: [String])
    case invalid(suggestions: [String])
}

/// A department under "What do you usually browse?".
enum Department: String, CaseIterable, Sendable {
    case men
    case women
    case unisex
}

/// A style or category to pick on Pick your taste.
struct TasteLabel: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case style
        case category
    }

    let id: String
    let name: String
    let kind: Kind
}

/// The taste picks and browse lean saved for the signed-in user.
struct SavedTaste: Equatable, Sendable {
    /// The picked label ids that can still be picked.
    let labelIDs: [String]
    /// The departments leaned toward, or `nil` for no lean.
    let browseLean: [Department]?
}

/// One profile field in a `PATCH /v1/me`: left out, set, or sent as `null` to clear it.
enum FieldUpdate<Value: Equatable & Sendable>: Equatable, Sendable {
    case keep
    case set(Value)
    case clear
}

/// The JSON body of a `PATCH /v1/me`. Unlike the generated `PatchMe`, it can send an explicit `null`, which is how the API clears a field.
struct ProfilePatch: Equatable, Sendable {
    var name: FieldUpdate<String> = .keep
    var pronouns: FieldUpdate<String> = .keep
    var photoKey: FieldUpdate<String> = .keep
    var onboardingStep: Components.Schemas.OnboardingStep?

    /// The body to send.
    func jsonData() throws -> Data {
        var object: [String: Any] = [:]
        for (field, update) in [("name", name), ("pronouns", pronouns), ("photoKey", photoKey)] {
            switch update {
            case .keep: break
            case .set(let value): object[field] = value
            case .clear: object[field] = NSNull()
            }
        }
        if let onboardingStep { object["onboardingStep"] = onboardingStep.rawValue }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}

/// Why an account call failed in a way the screen shows as a retryable error.
enum AccountError: Error, Equatable {
    case unexpectedResponse
    case photoUploadFailed
}

/// The profile and onboarding calls the onboarding screens and Profile make.
@MainActor
protocol AccountBackend: Sendable {
    /// Fetches the signed-in user's profile.
    func profile() async throws -> AccountProfile
    /// The live check on Make your profile.
    ///
    /// - Parameter username: The username, already trimmed and lowercased.
    func usernameAvailability(_ username: String) async throws -> UsernameAvailability
    /// Sets the username, making the profile with `name` the first time.
    ///
    /// - Parameters:
    ///   - username: The username, already trimmed and lowercased.
    ///   - name: The display name.
    func setUsername(_ username: String, name: String) async throws -> UsernameUpdate
    /// Changes only the fields the patch sets or clears, and records where onboarding resumes.
    ///
    /// - Parameter patch: The changes. A photo key comes from ``uploadPhoto(_:)``.
    func updateProfile(_ patch: ProfilePatch) async throws
    /// Uploads a JPEG profile photo to the images bucket.
    ///
    /// - Parameter jpeg: The photo, at most 5 MB.
    /// - Returns: The key to set with ``updateProfile(_:)``.
    func uploadPhoto(_ jpeg: Data) async throws -> String
    /// The labels to pick from, in the order to show them.
    func onboardingLabels() async throws -> [TasteLabel]
    /// The current taste picks and browse lean.
    func savedTaste() async throws -> SavedTaste
    /// Saves the taste picks and the browse lean.
    ///
    /// - Parameters:
    ///   - labelIDs: The picked label ids.
    ///   - browseLean: The picked departments, or `nil` for no lean.
    func saveTaste(labelIDs: [String], browseLean: [Department]?) async throws
}

extension AccountBackend {
    /// Records where onboarding resumes without changing the profile.
    ///
    /// - Parameter step: The next step.
    func setOnboardingStep(_ step: Components.Schemas.OnboardingStep) async throws {
        try await updateProfile(ProfilePatch(onboardingStep: step))
    }
}

/// The live ``AccountBackend`` on the current ``APIStore`` environment.
struct APIAccountBackend: AccountBackend {
    private static let log = Logger(subsystem: "com.sahbuilds.tag", category: "photo-upload")

    let api: APIStore

    func profile() async throws -> AccountProfile {
        guard case .ok(let ok) = try await api.client.getMe() else { throw AccountError.unexpectedResponse }
        return AccountProfile(try ok.body.json)
    }

    func usernameAvailability(_ username: String) async throws -> UsernameAvailability {
        switch try await api.client.getUsernameAvailability(path: .init(username: username)) {
        case .ok(let ok):
            let check = try ok.body.json
            if check.available { return .available }
            return check.reason == .invalid ? .invalid(suggestions: check.suggestions) : .taken(suggestions: check.suggestions)
        case .tooManyRequests(let limited):
            return .rateLimited(retryAfter: try limited.body.json.retryAfter)
        default:
            throw AccountError.unexpectedResponse
        }
    }

    func setUsername(_ username: String, name: String) async throws -> UsernameUpdate {
        switch try await api.client.putUsername(body: .json(.init(name: name, username: username))) {
        case .ok:
            return .saved(madeProfile: false)
        case .created:
            return .saved(madeProfile: true)
        case .conflict(let conflict):
            return .taken(suggestions: try conflict.body.json.suggestions)
        case .unprocessableContent(let invalid):
            guard let error = try invalid.body.json.value1 else { throw AccountError.unexpectedResponse }
            return .invalid(suggestions: error.suggestions)
        default:
            throw AccountError.unexpectedResponse
        }
    }

    func updateProfile(_ patch: ProfilePatch) async throws {
        let token = api.tokens.read()
        var request = URLRequest(url: api.environment.baseURL.appending(path: "v1/me"))
        request.httpMethod = "PATCH"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let version = TagAPI.bundleAppVersion {
            request.setValue(version, forHTTPHeaderField: AppHeadersMiddleware.appVersionField.rawName)
        }
        request.httpBody = try patch.jsonData()
        let (_, response) = try await TagAPI.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 401, let token { api.onTokenRejected?(token) }
        guard status == 200 else { throw AccountError.unexpectedResponse }
    }

    func uploadPhoto(_ jpeg: Data) async throws -> String {
        let start = try await api.client.postPhoto(body: .json(.init(contentLength: jpeg.count, contentType: .imageJpeg)))
        guard case .created(let created) = start else { throw AccountError.photoUploadFailed }
        let upload = try created.body.json
        guard let url = URL(string: upload.uploadUrl) else { throw AccountError.photoUploadFailed }
        var request = URLRequest(url: url)
        request.httpMethod = upload.method.rawValue
        for (field, value) in upload.headers.additionalProperties {
            request.setValue(value, forHTTPHeaderField: field)
        }
        let (body, response) = try await TagAPI.session.upload(for: request, from: jpeg)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let code = Self.storageErrorCode(in: body) ?? "none"
            Self.log.error("Photo upload answered \(status) with error code \(code, privacy: .public)")
            throw AccountError.photoUploadFailed
        }
        return upload.key
    }

    /// The `<Code>` of an S3 error body, such as `SignatureDoesNotMatch`, and nothing else from it.
    ///
    /// - Parameter body: The bucket's response body.
    /// - Returns: The code, when the body is an S3 error with a well-formed one.
    static func storageErrorCode(in body: Data) -> String? {
        let text = String(decoding: body.prefix(4096), as: UTF8.self)
        guard let start = text.range(of: "<Code>"), let end = text.range(of: "</Code>", range: start.upperBound..<text.endIndex) else {
            return nil
        }
        let code = text[start.upperBound..<end.lowerBound]
        guard (1...64).contains(code.count), code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return String(code)
    }

    func onboardingLabels() async throws -> [TasteLabel] {
        guard case .ok(let ok) = try await api.client.getOnboardingLabels() else { throw AccountError.unexpectedResponse }
        return try ok.body.json.labels.map { label in
            TasteLabel(id: label.id, name: label.name, kind: label.kind == .style ? .style : .category)
        }
    }

    func savedTaste() async throws -> SavedTaste {
        guard case .ok(let ok) = try await api.client.getTaste() else { throw AccountError.unexpectedResponse }
        let taste = try ok.body.json
        return SavedTaste(
            labelIDs: taste.labelIds,
            browseLean: taste.browseLean.map { $0.compactMap { Department(rawValue: $0.rawValue) } }
        )
    }

    func saveTaste(labelIDs: [String], browseLean: [Department]?) async throws {
        let lean = browseLean.map { $0.compactMap { Components.Schemas.Taste.BrowseLeanPayloadPayload(rawValue: $0.rawValue) } }
        guard case .noContent = try await api.client.putTaste(body: .json(.init(browseLean: lean, labelIds: labelIDs))) else {
            throw AccountError.unexpectedResponse
        }
    }
}

extension AccountProfile {
    init(_ me: Components.Schemas.Me) {
        self.init(name: me.name, username: me.username, pronouns: me.pronouns, photoKey: me.photoKey)
    }
}
