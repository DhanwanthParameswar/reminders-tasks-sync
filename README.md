# Tasks Sync — Apple Reminders ⇄ Google Tasks

A small iOS app that keeps Apple Reminders and Google Tasks in two-way sync. Reminders is the primary app; Google Tasks mirrors it so tasks show up in Gmail and Google Calendar.

```
GTasksSync/
├── project.yml          xcodegen spec
├── Config.xcconfig      ← your Google client ID / bundle ID / team
├── App/                 SwiftUI app, App Intent, background refresh
└── SyncCore/            Swift package: sync engine, EventKit + Google clients, OAuth (unit tested)
```

## 1. Google Cloud setup (one time, ~5 min)

1. Go to <https://console.cloud.google.com/> and create a project, e.g. "Tasks Sync".
2. **APIs & Services → Library** → search for **Google Tasks API** → **Enable**.
3. **APIs & Services → OAuth consent screen** (now called "Google Auth Platform"):
   - User type **External**. Fill in an app name and your email.
   - **Scopes**: add `https://www.googleapis.com/auth/tasks`.
   - **Audience / Test users**: add your own Google account.
   - **Publish the app** (set the status to **In production**). In "Testing" status, Google expires refresh tokens after 7 days and you'd have to sign in again weekly. You don't need verification for personal use: you'll see an "unverified app" warning once at sign-in. Click *Advanced → Go to …*.
4. **Credentials → Create credentials → OAuth client ID**:
   - Application type **iOS**.
   - Bundle ID: pick one, e.g. `com.yourname.tasksync`. It must match `BUNDLE_ID` below.
   - Copy the **Client ID**. There's no client secret for iOS clients, and none is needed.

## 2. Build

```bash
brew install xcodegen   # if needed
```

Edit `Config.xcconfig`:

```
GOOGLE_CLIENT_ID = 1234567890-abc123.apps.googleusercontent.com
BUNDLE_ID = com.yourname.tasksync
DEVELOPMENT_TEAM = ABCDE12345      # optional; can also pick in Xcode
```

```bash
xcodegen generate
```

```bash
open GTasksSync.xcodeproj
```

Plug in your iPhone, select it, and hit Run.

- With a **free Apple ID** the app stops launching after 7 days and you need to re-run from Xcode. With a paid developer account it lasts a year. Re-running from Xcode keeps your sync state and sign-in. Deleting the app clears the pairings, and the next sync re-matches by name.
- After changing `Config.xcconfig`, run `xcodegen generate` again.

### Or build an IPA (for Feather, AltStore, etc.)

```bash
xcodebuild -project GTasksSync.xcodeproj -scheme GTasksSync -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath build/dd -allowProvisioningUpdates build
```

```bash
mkdir -p build/ipa/Payload && cp -R build/dd/Build/Products/Release-iphoneos/GTasksSync.app build/ipa/Payload/ && (cd build/ipa && zip -qry ../TasksSync.ipa Payload)
```

When re-signing, keep the bundle ID unchanged, because the Google OAuth client is tied to it. To update, sign the new build with the same certificate so your Google sign-in (stored in the Keychain) carries over.

## 3. First run

1. Tap **Allow Reminders Access** and choose *Allow Full Access*.
2. Tap **Sign in with Google**.
3. The first sync runs automatically:
   - Your default Reminders list pairs with Google's default list ("My Tasks").
   - Other lists pair by name. A Google list is created for any Reminders list that has no match, and vice versa.
   - Tasks with the same title in paired lists are matched rather than duplicated.
4. Turn off any lists you don't want synced, such as Groceries or shared family lists.

## 4. Make it automatic: Shortcuts automations

iOS won't let third-party apps watch Reminders in the background, so sync is triggered by Shortcuts. In the **Shortcuts** app go to **Automation → + → Create Personal Automation** and make each of these:

| Trigger | Why |
|---|---|
| **App → Reminders → Is Closed** | pushes your edits to Google right away |
| **App → Reminders → Is Opened** | pulls changes made in Gmail/Calendar before you look |
| **App → Gmail, Google Calendar → Is Closed** | pushes Google-side edits to Reminders |
| **Time of Day** (e.g. 8:00, 13:00, 18:00, 22:00) | catches Siri and Watch edits and other stragglers |

For each one: action **Sync Reminders with Google Tasks** (search "Tasks Sync"), and set **Run Immediately** with *Notify When Run* turned off.

Background App Refresh is also scheduled as a fallback, but iOS runs it rarely and unpredictably, so don't rely on it. While the app is open, it also syncs a few seconds after any Reminders change.

## How sync behaves

- **Two-way, per field.** Title, notes, due date and completion sync in both directions. If both sides changed *different* fields, both edits are kept. If both changed the *same* field, the most recent edit wins.
- **Deletes** carry over in both directions. If one side deletes and the other edits, the edit wins and the item is recreated.
- **Moving a reminder to another list** moves it in Google too, and the reverse.
- **Recurring reminders**: Google Tasks' API has no recurrence, so only the *next occurrence* is mirrored. Its notes get a `🔁 Repeats — managed in Apple Reminders` line, which never shows up in Reminders.
  - Tick it off in Google, and the app completes that occurrence in Reminders and moves the reminder to the next date. A fresh Google task then appears for that date.
  - Tick it off in Reminders, and Reminders moves to the next date itself. The Google task follows.
- **Safety guard.** If one sync would delete more than 30% of linked items (minimum 10), it stops and shows **Allow these deletions and sync** in the app. This protects against things like a list accidentally being emptied.
- **Deleting a list** on either side deletes it, with its tasks, on the other side too. Both deletions are permanent. Exceptions:
  - If *every* synced list disappears from one side at once, it's treated as an account or iCloud glitch: nothing is deleted, and syncing resumes when the lists come back.
  - If the Reminders account holding a list is removed from the phone, the Google list is kept.
  - Google's default list ("My Tasks") can't be deleted. If its Reminders partner is deleted, it's just unpaired.
  - Switching a list off in the app never deletes anything.
- Completed items that are completed on both sides are forgotten after 30 days.
- History of the last 30 sync runs (with warnings) is shown in the app.

## Known limitations

- **Due times**: Google Tasks only stores a date, so a time set in Reminders isn't visible in Google. It's kept in Reminders, and changing the date from Google keeps the time.
- **Alerts, priority, flags, tags, URLs, locations, images and subtasks** exist only in Reminders and aren't synced. They are left untouched.
- **Repeating tasks created in Google** aren't seen as repeating, because the API doesn't expose it. Create repeating items in Reminders.
- Recurrence like "2nd Tuesday of the month" or "ends after 5 times" can't be computed by the app. Ticking such an item off in Google just completes it in Reminders. Ticking it off in Reminders works normally.
- **Renaming a list** isn't propagated. Rename it on both sides; the pairing stays.
- Edits made in Gmail/Calendar reach Reminders at the next trigger (when you open Reminders, or a scheduled time), not instantly.

## Troubleshooting

- **"Google sign-in expired"**: the consent screen is probably still in *Testing*. Publish it (step 1.3) and sign in again.
- **Duplicates after restoring a phone**: use *Reset pairings* in the app. It re-matches lists and tasks by name.
- **Automation doesn't fire**: check that *Run Immediately* is set. Also check that Tasks Sync has been opened at least once since install, so iOS registers the action.

## Development

The app icon is a layered Liquid Glass icon (`App/AppIcon.icon`, editable in Xcode's Icon Composer). Its artwork is generated by `python3 scripts/make-icon.py`.

```bash
cd SyncCore
```

```bash
swift test
```

The engine (`SyncEngine.swift`) is pure logic over two protocols (`RemindersBackend`, `TasksBackend`). Tests use in-memory fakes, so they run on macOS without any accounts.
