# Play Console & Google Cloud setup: Pocket — GBA Emulator

Guidance for configuring the Play Console listing/compliance and the Google Cloud
OAuth client that Cloud saves (M5) needs. You do the Console/Cloud steps; this
file is the recommended answers and reasoning. **Verify against current Google
policy at publish time** — these change.

> Note: the **store-listing text, feature graphic, and signed AAB** (the rest of
> Milestone 2b) are produced separately. This file covers Data Safety, content
> rating, target audience, app access, and the Cloud-saves OAuth setup.

---

## 1. Data Safety form

**v1.0 (current):**

- **Does your app collect or share any of the required user data types?**
  → **No.** v1.0 collects/shares **no** data with the developer or third
  parties. Everything is stored on-device.
- **Cloud saves nuance:** optional Cloud saves write your saves/states/cheats to
  **your own** Google Drive app folder (`drive.appdata`). This is the user's own
  storage; the developer runs no server and never receives the data, so it is
  **not** "collected" or "shared" in the Data Safety sense. If Google's
  reviewer asks, describe it as: *"optional user-initiated backup to the user's
  own Google Drive; no data is sent to the developer."*
- **Is all user data encrypted in transit?** → Yes (Drive API is HTTPS).
- **Do you provide a way to request data deletion?** → Yes — **Settings → Cloud
  saves → Delete cloud data**, plus the user can delete the app folder from their
  own Drive.
- **Account creation:** the app has no account of its own; Cloud saves use the
  user's existing Google account.
- **Link play (Wi-Fi/Bluetooth) nuance:** linking two phones exchanges game link
  data **directly between the two devices** (LAN sockets for Wi-Fi; RFCOMM for
  Bluetooth). The developer runs no server and receives nothing, and nothing is
  stored off-device, so it is **not** "collected" or "shared" in the Data Safety
  sense. If the reviewer asks, describe it as: *"direct device-to-device link play;
  no data leaves the two phones and none reaches the developer."*

**Nearby-devices permission (v2.0, Bluetooth link):** the app declares
`BLUETOOTH_CONNECT`, `BLUETOOTH_SCAN` (with `neverForLocation`), and
`BLUETOOTH_ADVERTISE` (Android 12+; legacy `BLUETOOTH`/`BLUETOOTH_ADMIN` + fine
location on ≤ 11). These are used **only** to find, pair with, and connect to the
other phone for link play. Because `BLUETOOTH_SCAN` is flagged `neverForLocation`,
**no location-permission declaration is required** and the Data Safety answer for
Location stays **No**. If asked why nearby-devices is requested: *"to connect two
phones for local Bluetooth link play; not used for location; requested only when the
player chooses Bluetooth."*

**What changes when M5's optional telemetry/ads arrive (v1.1):** if you add
**ads** you must declare the ad SDK's data collection (device/advertising ID,
approximate location, etc. per the SDK); if you add **Crashlytics** you must
declare **Crash logs** and **Diagnostics** as "Collected". Update this form and
the privacy policy **before** shipping those.

---

## 2. Content rating questionnaire

- It's a **utility/emulator**, not a game with content. Answer the violence /
  sexual / profanity / drugs questions **No** — the app ships **no** game content
  (users supply their own ROMs).
- **User-generated content / sharing:** No in-app social features; Cloud saves
  are private to the user's own account, not shared.
- **Does it share the user's location / personal info?** No.
- Expect a rating around **Everyone / PEGI 3 / ESRB Everyone**. The questionnaire,
  not you, assigns the final rating.

---

## 3. Target audience & content

- **Recommendation: target 13+ (Teen).** Reasoning:
  - Choosing **any age band that includes under-13** opts you into Google Play's
    **Families / "Designed for Families"** program, which adds strict
    requirements (ad-SDK allow-list, stronger data rules, content review). An
    emulator is awkward there and it adds friction for a closed test.
  - **13+** keeps you out of the Families program while remaining broadly
    available. **18+** is also fine if you prefer to be conservative (emulators
    sit in a legal grey area for some), at the cost of a smaller audience.
- **Do not** mark the app as "appealing to children."
- **Target audience selection:** pick **13+** (or 18+), not the "under 13"
  bands.

---

## 4. App access

- All functionality is available **without a login**. Cloud saves is optional and
  behind Google Sign-In, but it is **not required** to use the app.
- Under **App access**, choose **"All functionality is available without special
  access"** — reviewers don't need test credentials, because the core app (import
  ROM, play, saves) works with no sign-in. (If a reviewer wants to exercise Cloud
  saves, note they can sign in with any Google account once the OAuth client is
  configured — see below.)

---

## 5. Google Cloud OAuth setup (required for Cloud saves)

Cloud saves won't sign in until you configure an OAuth client for this app. On
Android, google_sign_in matches by **package name + signing-certificate SHA-1**
— no client ID is embedded in the app.

1. **Google Cloud Console** → create a project (e.g. "Pocket GBA Emulator").
2. **APIs & Services → Library →** enable the **Google Drive API**.
3. **OAuth consent screen:**
   - User type **External**.
   - App name **Pocket — GBA Emulator**, your support email, developer contact email.
   - **Scopes:** add **only** `.../auth/drive.appdata`. Do **not** add broader
     Drive scopes (keeps you out of Google's restricted-scope verification).
   - While in testing, add your testers under **Test users** (the same people as
     your Play closed test).
4. **Credentials → Create credentials → OAuth client ID → Android.** Create one
   for **each** signing certificate's SHA-1:
   - **Package name:** `com.whitebullstudio.gbabullemulator`
   - **SHA-1 of your upload key** (for builds you install directly):
     ```bash
     keytool -list -v -keystore upload-keystore.jks -alias upload
     ```
   - **SHA-1 of Play App Signing** (for the build Google distributes): Play
     Console → your app → **Setup → App signing** → copy the **App signing key
     certificate** SHA-1. Add a second Android OAuth client with the same package
     name and this SHA-1.

   Both SHA-1s must be registered, or sign-in fails on one of the two build
   paths (local vs Play-distributed).
5. No `google-services.json` or client ID needs to go in the app for Android
   google_sign_in with these scopes — the match is by package + SHA-1. (If you
   later add Firebase, that changes.)

**Scope minimization:** the app requests `drive.appdata` only, so it can see
**only** its own hidden folder — not the user's other Drive files. This is the
privacy-friendliest Drive integration and avoids restricted-scope review.
