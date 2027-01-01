# Feature map

Every screen and route by name, from the user's point of view. Use these names in issues, PRs, verification briefs and code (view and route names). Flow details live in the [MVP Product Spec](https://linear.app/sahbuilds/document/mvp-product-spec-0932d2131439); designs in the [design canvas](https://claude.ai/artifact/6Kia5kJQgc8aazJ4gbwahR).

**Code** names the file that implements each screen. **Not built yet** there means nothing in the app does it today. When only part of a screen is missing, its description ends with "Not built yet:" and the part.

## How the screens connect

Solid boxes are built. Dashed boxes are planned: [Send to Tag](adr/0001-send-to-tag.md). Other screens that aren't built are only in the tables below.

```mermaid
flowchart TB
  open(["Open the app"])
  open -->|signed out| welcome["Welcome"]
  open -->|has friends| feed
  open -->|no friends yet| boards

  subgraph onboarding["Onboarding"]
    welcome --> make["Make your profile"] --> taste["Pick your taste"] --> addob["Add friends"]
  end
  addob --> boards

  subgraph friendsTab["Friends tab"]
    feed["Friends feed"] --> flist["Friends list"]
    flist --> requests["Friend requests"]
    flist --> add["Add friends"]
    flist --> fprofile["Friend profile"]
    feed --> fprofile
    feed --> fboard["Friend board"]
    fprofile --> fboard
  end

  subgraph exploreTab["Explore tab"]
    explore["Explore"] --> search["Search"] --> results["Search results"] --> filters["Filters sheet"]
  end

  subgraph profileTab["Profile tab"]
    boards["Boards"] --> board["Board"] --> edit["Board edit"]
    boards --> name["Name board sheet"] --> board
    boards --> reorder["Reorder boards"]
    board --> picker["Add Tags picker"]
    tags["Tags"]
    boards <--> tags
    boards --> psearch["Profile search"]
    boards --> editp["Edit profile"]
    boards --> settings["Settings"] --> ystyle["Your style"]
  end

  subgraph shared["From any product card"]
    detail["Tag detail"] --> save["Save sheet"]
    detail --> store["Store page"]
  end

  subgraph planned["Planned: Send to Tag"]
    paste["Add a Tag"]
    share["Share to Tag<br/>(iPhone share menu)"]
  end

  feed --> detail
  fboard --> detail
  explore --> detail
  results --> detail
  board --> detail
  tags --> detail
  psearch --> detail
  boards -.->|"+ in the header"| paste
  paste -.-> save
  share -.-> save

  classDef plan fill:#ede7ff,stroke:#6b4fd8,stroke-width:2px,stroke-dasharray:6 4,color:#1d1433
  class paste,share plan
```

Boards and Tags share one header, so Profile search, Edit profile, Settings and the Name board sheet open from both. The Tag button on a product card opens the Save sheet without going through Tag detail.

## iOS app

Paths are under `apps/ios/Tag/`.

Three tabs on a floating tab bar: **Friends**, **Explore**, **Profile** (`App/RootView.swift`). The app opens on Friends for someone who has friends, else on Profile (`App/AppRouter.swift`). Signed out, it opens on Welcome; with onboarding unfinished, on the step they left. If the API can't be reached at launch, it shows "Can't reach Tag" with Try again.

### Onboarding (spec §4.1)

| Screen | What it is | Code |
|---|---|---|
| Welcome | Staged profile preview, Continue with Google. Not built yet: Continue with Apple | `Onboarding/WelcomeView.swift` |
| Make your profile | Step 1 of 3: name, username, photo, pronouns | `Onboarding/MakeProfileView.swift` |
| Phone | Optional: enter a number or skip. Not counted in the steps | **Not built yet** |
| Verify code | The SMS code. Not counted in the steps | **Not built yet** |
| Pick your taste | Step 2 of 3: 5+ style and category picks, optional "What do you usually browse?" | `Onboarding/PickTasteView.swift` |
| Add friends | Step 3 of 3: username search. Not built yet: contacts, invite link | `Onboarding/AddFriendsView.swift` |
| Empty profile | Boards with nothing saved, where onboarding lands someone with no friends yet: start a board or browse Explore. Not built yet: Add a Tag from a link, under Start a board | `Profile/ProfileView.swift` |

### Friends tab (spec §4.6)

| Screen | What it is | Code |
|---|---|---|
| Friends feed | One card per friend (their latest 5 Tags across boards) plus "shared a new board" cards, each a row of Tags to swipe through | `Friends/FriendsFeedView.swift` |
| Friends list | How many friends you have, with search by name or username, rows for Add friends and Friend requests, and everyone by name: open their profile, or Unfriend from the … button. Opens from the button beside the Friends feed's title | `Friends/FriendsListView.swift` |
| Empty feed | No friends (your username to copy, Find friends by username), or friends who have shared nothing with you yet | `Friends/FriendsFeedView.swift` |
| Friend requests | Incoming requests: Accept / Decline. Opens from the Friends list; a dot on the Friends feed's button says some are waiting | `Friends/FriendRequestsView.swift` |
| Add friends | Username search: Add, Requested (tap to cancel) or Accept. Opens from the Friends list and the empty feed; also onboarding's step 3 | `Friends/PeopleSearchView.swift` |
| Friend profile | A friend's friends-visible boards, read-only; Unfriend in the overflow menu | `Friends/FriendProfileView.swift` |
| Friend board | One of a friend's boards, read-only | `Friends/FriendBoardView.swift` |

### Explore tab (spec §4.5)

| Screen | What it is | Code |
|---|---|---|
| Explore | One ranked masonry feed. Press and hold a card, or tap its …, for the Quick actions menu | `Explore/ExploreView.swift` |
| Search | Search bar with recent and suggested searches, before any results | `Explore/SearchView.swift` |
| Search results | Results with Filters · Department · Color · Price chips | `Explore/SearchView.swift` |
| Filters sheet | Sort, Department, Color, Price, "Show N results" | `Explore/FiltersSheet.swift` |

### Profile tab (spec §4.3, §4.4, §4.7)

| Screen | What it is | Code |
|---|---|---|
| Boards | Your boards: Recent / Custom sort, Compact / Default / Wide | `Profile/ProfileView.swift` |
| Reorder boards | Drag your boards into order. Opens from the arrows beside the sort, only on Custom | `Profile/ReorderBoardsSheet.swift` |
| Tags | Your private list of every Tag, with where each lives | `Profile/ProfileView.swift` |
| Board | One of your boards in view mode: layouts, visibility, Add Tags. Not built yet: Share, which stays hidden until the web app has an address | `Profile/BoardView.swift` |
| Board edit | Rename the board, reorder and remove Tags, delete the board | `Profile/BoardView.swift` |
| Name board sheet | Name a new board and pick Private or Friends | `Profile/NameBoardSheet.swift` |
| Add Tags picker | Pick from your Tags to add to a board | `Profile/AddTagsView.swift` |
| Profile search | One search across your boards and Tags | `Profile/ProfileSearchView.swift` |
| Edit profile | Opened by your photo and name: photo, name, username, pronouns | `EditProfile/EditProfileView.swift` |
| Settings | Your style, sign out, delete account. Debug builds add API environment (`Dev/DevEnvironmentView.swift`) | `Settings/SettingsView.swift` |
| Your style | Your picks from Pick your taste, to change later. Opens from Settings | `EditProfile/YourStyleView.swift` |
| Add a Tag | Paste a store's product link to save it. Opens from the + in the header of your own Profile tab, which becomes a menu: Add a Tag first, then New board on Boards or Find in Explore on Tags. Also opens from the Empty profile ([Send to Tag](adr/0001-send-to-tag.md)) | **Not built yet** |

### Shared across tabs

| Screen | What it is | Code |
|---|---|---|
| Move and Scale | Opens on a photo picked in Make your profile or Edit profile: drag, pinch or double-tap to choose the part inside the circle, then Choose or Cancel | `Shared/MoveAndScaleView.swift` |
| Product card | The card on Explore, search and friend board grids: photo, title, price · store, Tag button. Compact shows only the photo and button. Boards and Tags use their own version (`Profile/SavedTagCardView.swift`) | `Shared/ProductCardView.swift` |
| Quick actions menu | One item, Suggest less like this: hides the product from Explore, with Undo in the toast. On an Explore card (press and hold, or the … beside its text; Compact has press and hold only) and on Tag detail (the … level with the store name), until the product is tagged | `Shared/QuickActions.swift` |
| Save sheet | Opened by the Tag button: pick boards, + New board (name it and pick Private or Friends), Skip, Remove from my Tags | `Tagging/SaveSheet.swift` |
| Tag detail | Full product view: photos, price, department, fit note, View at [store], style label once saved. For a hidden brand: no photos, "No longer available", and no View at [store]. From a friend it also says whose board it came from (`Friends/FriendTagDetailView.swift`) | `Shared/TagDetailView.swift` |
| Store page | The product at its store, in a browser inside the app. Opens from View at [store] | `Shared/SafariView.swift` |
| Board preview | What a non-friend sees from a shared board link: name and owner, add-friend prompt | **Not built yet** |
| Share to Tag | Tag in the iPhone share menu: send a product page from another app ([Send to Tag](adr/0001-send-to-tag.md)) | **Not built yet** |

## Web (thin)

`apps/web/` holds only a README so far.

| Route | Page | Code |
|---|---|---|
| `/` | Landing | **Not built yet** |
| `/i/:code` | Invite page | **Not built yet** |
| `/sign-in` | Sign in | **Not built yet** |
| `/u/:username` | Friend profile, read-only | **Not built yet** |
| `/b/:id` | Friend board, or Board preview for non-friends | **Not built yet** |

## Admin app (internal)

Paths are under `services/pipeline/src/tag_pipeline/admin/`. It opens on Sources.

| Page | What it is | Code |
|---|---|---|
| Sources | The brand list: add, pause, hide or show a brand in the whole app, permission note, import now | `sources_page.py` |
| Bulk add | On Sources: paste up to 100 domains; each working Shopify store is added and its import queued. Production only | `sources_page.py`, `bulk_add.py` |
| Import health | Last runs, failures, validation rate | `import_health_page.py` |
| Labeling | Products labeled and cost per month, how many are waiting, and why it stopped | `labeling_page.py` |
| Spot-check | Random products per brand with their labels | `spot_check_page.py` |
| Label queue | Candidates to approve, reject or merge | **Not built yet** |
| Labels | All labels, definitions, hidden → visible | **Not built yet** |
| Onboarding list | Which visible labels onboarding shows, in order | **Not built yet** |
| Sent stores | Stores people sent links from, and why each was turned away; clear one ([Send to Tag](adr/0001-send-to-tag.md)) | **Not built yet** |
