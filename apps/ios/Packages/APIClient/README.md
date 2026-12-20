# APIClient

Swift client for the Tag API, generated at build time by Apple's [swift-openapi-generator](https://github.com/apple/swift-openapi-generator) plugin from `packages/contract/openapi.yaml` (symlinked into `Sources/APIClient`). Transport is URLSession. See [MVP Tech Spec §5.1](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de).

```swift
let client = TagAPI.client(serverURL: URL(string: "http://localhost:3000")!)
let health = try await client.getHealth().ok.body.json
```

`TagAPI.client` adds `AppHeadersMiddleware`, which sends `X-App-Version` (the bundle's `CFBundleShortVersionString` by default) and `Authorization: Bearer <token>` whenever its `tokenProvider` returns one, and calls `onTokenRejected` with that token when the API answers `401`.

## Commands

Run from this directory:

| Command | What it does |
|---|---|
| `swift build` | Generate the client and compile |
| `swift test` | Unit tests; the live suite is skipped |
| `API_URL=http://localhost:3000 swift test` | Also run the live suite against a running API |

The generated code is never committed: after `openapi.yaml` changes, the next build picks it up.
