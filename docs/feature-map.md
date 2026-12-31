# Feature map

Every screen and route by name, from the user's point of view. Use these names in issues, PRs, verification briefs and code (view and route names). Flow details live in the [MVP Product Spec](https://linear.app/sahbuilds/document/mvp-product-spec-0932d2131439); designs in the [design canvas](https://claude.ai/artifact/6Kia5kJQgc8aazJ4gbwahR).

## iOS app

Three tabs on a floating tab bar: **Friends**, **Explore**, **Profile**.

### Onboarding (spec §4.1)

| Screen | What it is |
|---|---|
| Welcome | Staged profile preview, Continue with Apple / Google |
| Make your profile | Step 1 of 3: name, username, photo, pronouns |
| Phone | Not built yet, so not counted. Optional: enter a number or skip |
| Verify code | Not built yet, so not counted: the SMS code |
| Pick your taste | Step 2 of 3: 5+ style and category picks, optional browse lean |
| Add friends | Step 3 of 3: username search, contacts, invite link |
| Empty profile | First landing after onboarding: start a board or browse Explore |

### Friends tab (spec §4.6)

| Screen | What it is |
|---|---|
| Friends feed | One card per friend (their latest 5 Tags across boards) plus "shared a new board" cards, each a row of Tags to swipe through |
| Friends list | How many friends you have, with search by name or username, rows for Add friends and Friend requests, and everyone by name: open their profile, or Unfriend from the … button. Opens from the button beside the Friends feed's title |
| Empty feed | No friends, or friends with no activity |
| Friend requests | Incoming requests: Accept / Decline. Opens from the Friends list; a dot on the Friends feed's button says some are waiting |
| Add friends | Username search: Add, Requested (tap to cancel) or Accept. Opens from the Friends list and the empty feed; also onboarding's step 3 |
| Friend profile | A friend's friends-visible boards, read-only; Unfriend in the overflow menu |
| Friend board | One of a friend's boards, read-only |

### Explore tab (spec §4.5)

| Screen | What it is |
|---|---|
| Explore | One ranked masonry feed. Press and hold a card, or tap its …, for the Quick actions menu |
| Search | Search bar with recent and suggested searches, before any results |
| Search results | Results with Filters · Department · Color · Price chips |
| Filters sheet | Sort, Department, Color, Price, "Show N results" |

### Profile tab (spec §4.3, §4.4, §4.7)

| Screen | What it is |
|---|---|
| Boards | Your boards: Recent / Custom sort, Compact / Default / Wide |
| Tags | Your private list of every Tag, with where each lives |
| Board | One of your boards in view mode: layouts, visibility, Share, Add Tags |
| Board edit | Reorder and remove Tags, delete the board |
| Name board sheet | Name a new board |
| Add Tags picker | Pick from your Tags to add to a board |
| Profile search | One search across your boards and Tags |
| Edit profile | Opened by your photo and name: photo, name, username, pronouns |
| Settings | Your style, sign out, delete account |
| Your style | Your picks from Pick your taste, to change later |

### Shared across tabs

| Screen | What it is |
|---|---|
| Move and Scale | Opens on a photo picked in Make your profile or Edit profile: drag, pinch or double-tap to choose the part inside the circle, then Choose or Cancel |
| Product card | The card on every grid: photo, title, price · store, Tag button |
| Quick actions menu | One item, Suggest less like this: hides the product from Explore, with Undo in the toast. On an Explore card (press and hold, or the … beside its text; Compact has press and hold only) and on Tag detail (the … level with the store name), until the product is tagged |
| Save sheet | Opened by the Tag button: pick boards, + New board, Skip, Remove from my Tags |
| Tag detail | Full product view: photos, price, department, fit note, View at [store], style label once saved. For a hidden brand: no photos, "No longer available", and no View at [store] |
| Board preview | What a non-friend sees from a shared board link: name and owner, add-friend prompt |

## Web (thin)

| Route | Page |
|---|---|
| `/` | Landing |
| `/i/:code` | Invite page |
| `/sign-in` | Sign in |
| `/u/:username` | Friend profile, read-only |
| `/b/:id` | Friend board, or Board preview for non-friends |

## Admin app (internal)

| Page | What it is |
|---|---|
| Sources | The brand list: add, pause, hide or show a brand in the whole app, import now |
| Import health | Last runs, failures, validation rate |
| Labeling | Products labeled and cost per month, how many are waiting, and why it stopped |
| Label queue | Candidates to approve, reject or merge |
| Labels | All labels, definitions, hidden → visible |
| Onboarding list | Which visible labels onboarding shows, in order |
| Spot-check | Random products per brand with their labels |
