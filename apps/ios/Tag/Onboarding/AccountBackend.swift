import APIClient
import Foundation
import OSLog

/// The signed-in user's profile as `GET /v1/me` answers.
struct AccountProfile: Equatable, Sendable {
    /// The display name, or before the profile is made, the name from Apple or Google (possibly empty).
    let name: String
    /// `nil` until the profile is made.
    let username: String?
    let pronouns: String?
    /// The profile photo's prefix on the image CDN, or `nil` for initials.
    let photoKey: String?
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
    case saved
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

/// Why an account call failed in a way the screen shows as a retryable error.
enum AccountError: Error, Equatable {
    case unexpectedResponse
    case photoUploadFailed
}

/// The profile and onboarding calls the onboarding screens and Profile make.
@MainActor
protocol AccountBackend {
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
    /// Changes only the fields given and records where onboarding resumes.
    ///
    /// - Parameters:
    ///   - name: The display name, or `nil` to keep it.
    ///   - pronouns: The pronouns, or `nil` to keep them.
    ///   - photoKey: A key from ``uploadPhoto(_:)``, or `nil` to keep the photo.
    ///   - onboardingStep: Where onboarding resumes, or `nil` to keep it.
    func updateProfile(
        name: String?,
        pronouns: String?,
        photoKey: String?,
        onboardingStep: Components.Schemas.OnboardingStep?
    ) async throws
    /// Uploads a JPEG profile photo to the images bucket.
    ///
    /// - Parameter jpeg: The photo, at most 5 MB.
    /// - Returns: The key to set with ``updateProfile(name:pronouns:photoKey:onboardingStep:)``.
    func uploadPhoto(_ jpeg: Data) async throws -> String
    /// The labels to pick from, in the order to show them.
    func onboardingLabels() async throws -> [TasteLabel]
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
        try await updateProfile(name: nil, pronouns: nil, photoKey: nil, onboardingStep: step)
    }
}

/// The live ``AccountBackend`` on the current ``APIStore`` environment.
struct APIAccountBackend: AccountBackend {
    private static let log = Logger(subsystem: "com.sahbuilds.tag", category: "photo-upload")

    let api: APIStore
    var session: URLSession = .shared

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
            return .saved
        case .conflict(let conflict):
            return .taken(suggestions: try conflict.body.json.suggestions)
        case .unprocessableContent(let invalid):
            guard let error = try invalid.body.json.value1 else { throw AccountError.unexpectedResponse }
            return .invalid(suggestions: error.suggestions)
        default:
            throw AccountError.unexpectedResponse
        }
    }

    func updateProfile(
        name: String?,
        pronouns: String?,
        photoKey: String?,
        onboardingStep: Components.Schemas.OnboardingStep?
    ) async throws {
        let body = Components.Schemas.PatchMe(name: name, onboardingStep: onboardingStep, photoKey: photoKey, pronouns: pronouns)
        guard case .ok = try await api.client.patchMe(body: .json(body)) else { throw AccountError.unexpectedResponse }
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
        let (body, response) = try await session.upload(for: request, from: jpeg)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            Self.log.error("Photo upload answered \(status): \(String(decoding: body.prefix(500), as: UTF8.self), privacy: .public)")
            throw AccountError.photoUploadFailed
        }
        return upload.key
    }

    func onboardingLabels() async throws -> [TasteLabel] {
        guard case .ok(let ok) = try await api.client.getOnboardingLabels() else { throw AccountError.unexpectedResponse }
        return try ok.body.json.labels.map { label in
            TasteLabel(id: label.id, name: label.name, kind: label.kind == .style ? .style : .category)
        }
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
