# iOS app

SwiftUI, iOS 26+, with Observation. See [MVP Tech Spec §7](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de).

| Path | What |
|---|---|
| `Tag.xcodeproj` | The app (`Tag`) and its unit tests (`TagTests`), scheme `Tag`. Folders are synchronized: add files on disk, not in the project |
| `Tag/` | App sources: `App/` (entry, floating tab bar), one folder per tab, `Shared/` (product card, masonry grid, Tag detail, and `tagRefreshable`, the pull to refresh every page uses), `Networking/` (API environment and client), `Dev/` (debug only: the API environment sheet, the TEST badge and the unavailable-server screen) |
| `TagShare/` | The share extension: Tag in the iPhone share menu, embedded in debug builds only. It also builds the few files of `Tag/` it shares with the app, listed in the project as the folder's exceptions for `TagShare` |
| `TagTests/` | Swift Testing unit tests |
| [`Packages/APIClient`](Packages/APIClient) | Client generated from `packages/contract/openapi.yaml` |
| `Packages/DesignTokens` | The generated `Theme` from `packages/tokens` (symlinked) |

Images load through [Nuke](https://github.com/kean/Nuke) (`NukeUI`), resolved by Xcode from `Package.resolved`.

## Run it

Open `Tag.xcodeproj` in Xcode 26, pick the `Tag` scheme and an iPhone simulator, and Run (⌘R). The first time, Xcode asks to trust the `OpenAPIGenerator` plugin: choose Trust & Enable.

From the command line:

```sh
xcodebuild test -project Tag.xcodeproj -scheme Tag \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -skipPackagePluginValidation
```

## API environment

Release builds always use production. Debug builds keep the environment they were last started with or switched to, until it changes. The first launch uses production.

- At launch: pass `-apiBaseURL <url>`, e.g. `xcrun simctl launch <simulator> com.sahbuilds.tag -apiBaseURL http://localhost:3000`, or run `scripts/verify-ios --api <url>`. It wins over the remembered environment and replaces it. `scripts/verify-ios --api production` goes back to production, and so does leaving `--api` out.
- In the app: Profile → Settings → API environment (debug). Paste a PR environment's `api` URL (from the PR's Railway deployment) → Use this PR environment, or choose Use production.

Away from production, a tiny TEST badge under the Dynamic Island names the environment, e.g. `TEST · PR 76` or `TEST · this Mac`. It floats over the page and takes no room. A tap hides it until the app is next launched or the environment changes. When the test server doesn't answer `GET /v1/health` at launch, after a switch or on returning to the app, a screen says so and offers Switch to production. Each API address keeps its own session, so switching back finds its account still signed in.

## Sign-in

Signed out, the app shows Welcome; Continue with Google runs the [GoogleSignIn](https://github.com/google/GoogleSignIn-iOS) SDK and sends its ID token and nonce to `POST /api/auth/sign-in/social`. The `set-auth-token` header is kept in the Keychain per API origin (`Tag/Session/`), and every request sends it as `Authorization: Bearer`. The API's session cookie is never kept or sent: every request, the photo upload included, goes through `TagAPI.session`, which has no cookie storage, because the API refuses a sign-in or sign-out that carries a cookie without an `Origin`. Cookies saved by older builds are deleted at launch. At launch and after a debug environment switch, `GET /v1/me` routes to the first incomplete onboarding step, or to the tabs once onboarding is `done`: `GET /v1/friends`, asked at the same time, opens them on Friends for someone with friends, else on Profile (also when it fails or takes over a second longer). A `401` on any request forgets the token, resets analytics and shows Welcome; any other failure keeps the session and shows Can't reach Tag with Try again. The iOS OAuth client id is the `GOOGLE_IOS_CLIENT_ID` build setting (`GIDClientID` in `Info.plist`), and `GOOGLE_REVERSED_CLIENT_ID` registers its URL scheme; the API's `GOOGLE_IOS_CLIENT_ID` must match. Signing in on a simulator needs a real Google account.

## Share menu

`TagShare/` is a share extension that puts Tag in the iPhone share menu for one web page or link ([Send to Tag](../../docs/adr/0001-send-to-tag.md)). For now Share to Tag only shows the store's address and Signed in or Signed out: it sends and saves nothing. Only debug builds embed it, because Release leaves `TagShare.appex` out with `EXCLUDED_SOURCE_FILE_NAMES`.

The app and the extension share the session through the Keychain group `com.sahbuilds.tag.session`, in both targets' entitlements (`Config/*.entitlements`). `$(AppIdentifierPrefix)` puts the signing team in front of it, and `TagSessionKeychainGroup` in each `Info.plist` tells the code the result, so the repo names no team. At launch the app moves sessions that older builds kept for the app alone into the group, so nobody signs in again; until the updated app has been opened once, the extension says Signed out. Debug builds also leave their API environment in the group, so the extension looks for the session of the API the app is on.

To try it on a simulator without a Google account, start a local API as in [Friends](#friends) and run `scripts/verify-ios` with `--signed-in-as ava --keep-signed-in`: without `--keep-signed-in` the sign-in lives in the app's memory and the extension can't see it. Then share a page from Safari.

On an iPhone, pass the team on the command line and let Xcode register the second app id, `com.sahbuilds.tag.share`:

```sh
xcodebuild build -project Tag.xcodeproj -scheme Tag -configuration Debug \
  -destination 'generic/platform=iOS' -derivedDataPath ../../.build/phone \
  -allowProvisioningUpdates -skipPackagePluginValidation -skipMacroValidation \
  DEVELOPMENT_TEAM=<team id>
xcrun devicectl device install app --device <device id> \
  ../../.build/phone/Build/Products/Debug-iphoneos/Tag.app
```

## Onboarding

`Tag/Onboarding/` holds Make your profile, Pick your taste and Add friends (the same username search as in the Friends tab), then the tabs open on the empty profile. Each step saves through `AccountBackend` and records the next step with `PATCH /v1/me`, so relaunching resumes there. Phone has no screen yet: a resumed `phone` step shows Pick your taste. Pick your taste shows its chips without waiting for the saved picks, which join in when they load. A picked photo opens Move and Scale (`Shared/MoveAndScaleView.swift`, the same screen for Edit profile): `PickedPhoto` decodes it upright, `PhotoCrop` holds the crop math, and only the chosen square is kept, as a JPEG of at most 1080 px, uploaded with `POST /v1/me/photo` and loaded from `<TAG_IMAGE_BASE_URL>/<photoKey>/<96|240|480>.webp`; without a photo, the name's initial shows.

## Friends

`Tag/Friends/` holds the Friends feed, Friends list, Friend profile and Friend board over `FriendsBackend` (`/v1/feed`, `/v1/feed/seen`, `/v1/friends`, `/v1/users/{username}`, `/v1/boards/{id}`). The feed reads again when the app comes back from the background and on pull to refresh, profiles and boards also each time they appear; nothing polls in between. A quiet refresh keeps the loaded pages and the reader's place: cards on screen are updated or dropped where they are, and newer ones come in once the reader is at the top. A late answer never replaces a newer one, and a card already showing is dropped from later pages. The feed counts as seen, up to its `asOf`, once its cards are in front of the viewer.

A profile or board the viewer can no longer see turns into one calm state that never says why, and its cards leave the feed at once, as does the "From …" label on Tag detail. A friend who changed username is found again by id. Tagging sends the `feed` source from a card and `friend_board` from a board. Layouts are remembered under `layout.friendBoards` and `layout.friendBoard`.

The count beside the feed's title and the Friends list read from one `FriendsListModel`. Unfriending, from the list or a profile, takes the person out of both and out of the feed at once.

Friend requests, Add friends and the empty feed's pending rows all read from one `FriendRequestsModel` (`/v1/friend-requests`), so they can't disagree. A change shows at once and outranks any list or search asked for before it was confirmed. Username search (`/v1/users/search`) runs 0.3 s after typing stops, and only the latest text's answer shows. A request that is gone reads the same whatever happened to it. Contacts and the invite link aren't there yet.

To try it alone, [`scripts/friend-demo`](../../scripts/friend-demo) runs a local API with seeded people and production's products, and plays them for you: they befriend you, tag, share or hide a board, and unfriend you. Real products need the [catalog copy's key](../../db/seed/README.md#run-it). See `--help`.

## Profile

`Tag/Profile/` holds Boards | Tags, Board, Board edit, the Name board sheet and the Add Tags picker, over `BoardsBackend` (`/v1/me/boards`, `/v1/boards`, `/v1/me/tags`). Each screen's model shows changes at once. Writes for a board run one at a time: visibility goes through `LatestWrite`, which sends the latest wanted value and keeps what the server confirmed, and moves are queued and placed after their neighbor as it is when sent. A failed write undoes only its own change, with a red-dot toast, and a refresh never overwrites a change still being saved. A Tag move is tried 3 times, then the Tag goes back and its toast shows. In Board edit, `TagHandleGesture` picks a Tag up by its handle: `BoardModel` rearranges on screen while `TagDrag` follows the finger and scrolls at the edges, and only the drop is saved. With the Custom sort on, Reorder beside it opens Reorder boards. Layouts are remembered per view on the device (`layout.boards`, `layout.tags`, `layout.board`), as is the board sort; the one-time "Share with friends?" prompt is remembered per account. The Share button links to `<TAG_WEB_BASE_URL>/b/<id>` and stays hidden while that build setting is empty. The save sheet and Profile share one `BoardsModel`, owned by `TagStore` and put in the environment with it: a confirmed save or removal bumps `TagStore.revision`, which reloads Tags and an open board, and Profile's own board changes call `TagStore.boardsChanged(forProducts:)` so the sheet fetches a Tag's boards again instead of saving an old list. Profile cards' Tag button sends the `detail` source until Profile has its own. All toasts go through `TagStore` (`postingToasts`).

Board edit's trash button deletes the board after `DestructiveConfirmSheet`, which Unfriend and Delete account use too, the latter with its Delete button off until you type your username. The board leaves the list only once the API confirms; a failure shows in the sheet and keeps the board. `BoardsModel` remembers what was deleted, so a late fetch, search results or a retried save never bring it back.

`Tag/EditProfile/` holds Edit profile, which opens from your photo and name, and Your style, which opens from Settings. Edit profile uploads the square chosen in Move and Scale at once and saves only what changed: the username first with `PUT /v1/me/username`, because it alone can be refused, then the rest with `PATCH /v1/me`. If only the username went through, Save sends just the rest. The saved profile goes to `AccountStore`, which `RootView` owns and every screen reads, and a new photo shows from memory while the pipeline resizes it. Your style is `PickTasteModel` over `GET` and `PUT /v1/me/taste`; a person with no lean sees Everything picked. A failed save keeps what was typed or picked.

Search and + sit on either side of Boards | Tags, the same on both tabs: + always makes a new board. Search is over `GET /v1/me/search`: Your Tags, Your boards, then Recently viewed, which is all that shows before typing. It searches 250 ms after typing pauses, or at once on the keyboard's Search. A newer search drops the older one's late answer, and the results refresh in place after a Tag changes or a screen opened from them closes. Recently viewed is the last 12 products whose Tag detail was opened anywhere in the app, kept on the device per account (`viewed.recent.<id>`) until the account is deleted. Both buttons show from the first frame, and go only when there are no boards and no Tags.

## Deep links

`tag://friends`, `tag://explore` and `tag://profile` open a tab; one opened before the tabs appear (signed out, onboarding, or while the session loads) is kept and shown when they do, e.g. `xcrun simctl openurl booted tag://profile`. Debug builds launched with `-skipSignInGate YES` show the tabs while signed out (`scripts/verify-ios --signed-out-tabs`). [`scripts/verify-ios`](../../scripts/verify-ios) uses them to screenshot a screen.

## Explore

`Tag/Explore/` holds the ranked feed ([Product Spec §4.5](https://linear.app/sahbuilds/document/mvp-product-spec-0932d2131439)) over `ExploreBackend` (`GET /v1/explore`, `POST /v1/impressions`). Pull to refresh ranks again and swaps the feed in once the new page arrives; a failed refresh keeps the feed and shows a toast. When a ranking expires mid-scroll (`410 feed_expired`), the feed continues from a new ranking and only adds products not already showing. Cards at least half on screen are logged once per ranking by `ViewedCards`, in batches of 20 or every 5 seconds, before a new ranking is asked for, and when the app or tab goes away; a failed batch is sent with the next one.

The header's Compact / Default / Wide switch is `LayoutPicker`, remembered on the device under `layout.explore`, apart from Profile's; search results share the choice and show the switch beside the result count. Compact shows photos only: `PhotoPill` leaves out the price there and marks just what is no longer available. Switching rearranges the loaded cards around the first one on screen: nothing reloads, and a card already seen isn't logged again.

Search opens from the header's button, over `SearchBackend` (`/v1/search`, `/count`, `/suggestions`). It runs on the keyboard's Search or a tapped recent or suggested search, not on every keystroke, and sends the text as typed. A newer search or filter change drops the older one's late answers. Recent searches stay on the device per account (`search.recent.<id>`) until the account is deleted. Each filter's chip opens the Filters sheet at its own section, and the Filters chip at the top. The sheet edits a draft that applies when it closes; its button shows a count only for the exact filters on screen, else "Show results". Filters last until the viewer leaves search. Analytics get result counts and which filters are on, the picked colors included, never the search text.

## Tagging

`Tag/Tagging/` holds the one way to save ([Product Spec §4.2](https://linear.app/sahbuilds/document/mvp-product-spec-0932d2131439)). The Tag button on every product card and on Tag detail reads the app-wide `TagStore`, which `RootView` owns and puts in the environment, so a product shows the same state on every screen. Tapping an untagged button turns it lavender at once and opens the save sheet: pick any boards (none are checked for a new Tag), + New board (Private or Friends, checked) or Skip (Tags only); tapping outside undoes it. A tagged button reopens the sheet with its boards checked and Remove from my Tags. Calls run in the background, one product's calls one after another. Success shows an olive-dot toast; a failure puts the product back to what the API last confirmed, drops the calls queued behind it, and shows a red-dot toast with Retry. Toasts wait in turn, failures first, and don't time out under the save sheet. Editing a Tag waits for its current boards before Save, Skip or + New board can run. Tag detail shows the olive style label only while the product is tagged, reloading after a save to fetch it.

## Product photos

Photos load from `<TAG_IMAGE_BASE_URL>/<key>/<width>.webp`: 360, 540 and 1080 px for Compact, Default and Wide, and 1440 px on Tag detail. Until the `TAG_IMAGE_BASE_URL` build setting names the image CDN, or when a product has no photo yet, cards show the blurhash or a neutral placeholder at the photo's size.

## Crash and error reporting

[Sentry](https://sahbuilds.sentry.io/projects/tag-ios/) (project `tag-ios`) reports crashes, errors, app hangs and traces, started in `Tag/App/Monitoring.swift`. The DSN comes from the `SENTRY_DSN` build setting through `Info.plist`. Release builds have it and report to `production`, keeping 10% of traces. No personal details are sent. `TelemetryScrubber` strips every recorded request's query string and fragment, and replaces usernames and invite codes in paths, before anything is sent; an endpoint that puts something personal in its path needs a rule there.

## Product analytics

[PostHog](https://us.posthog.com) (project Tag, US cloud) receives the events in `AnalyticsEvent` (`Tag/App/Analytics.swift`), named as in [Tech Spec §9.3](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de). Send them with `Analytics.capture(_:properties:)`. `Analytics.identify(userID:)` takes only the user id; never send names, emails or phone numbers. Screen views, app lifecycle and push events, session replay and surveys are off. The project token comes from the `POSTHOG_PROJECT_TOKEN` build setting through `Info.plist`, set for Release.

## Debug builds and tests

Debug builds and test runs send nothing to Sentry or PostHog: `SENTRY_DSN` and `POSTHOG_PROJECT_TOKEN` are empty in Debug ([`Config/Debug.xcconfig`](Config/Debug.xcconfig)), and the app starts neither under XCTest. To try either from a Debug build, create the git-ignored `Config/Local.xcconfig` with the values from the Release build settings, writing `//` as `/$()/` because xcconfig treats `//` as a comment:

```
SENTRY_DSN = https:/$()/<key>@o4512596558086144.ingest.us.sentry.io/4512596564967424
POSTHOG_PROJECT_TOKEN = <project token>
```

Sentry then reports to the `debug` environment and keeps every trace. Delete the file when you're done.

## dSYM upload

The **Upload dSYMs to Sentry** build phase runs [`scripts/upload-dsyms-to-sentry`](scripts/upload-dsyms-to-sentry) for builds with dSYMs (Release by default). It needs the [Sentry CLI](https://cli.sentry.dev/getting-started/) and either a `SENTRY_AUTH_TOKEN` environment variable (CI) or the CLI's own login (`sentry auth login`, enough for Xcode on your Mac). With neither it skips with a build warning, and crashes from that build show unsymbolicated frames.
