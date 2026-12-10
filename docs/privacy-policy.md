# Privacy Policy: Pocket — GBA Emulator

**Last updated:** November 2026

Pocket — GBA Emulator ("the app") is developed by **White Bull Studio**, an
individual developer based in **Costa Rica**. This policy explains what the app
does and does not do with your information.

Contact: **jpduartewhitebullstudio@gmail.com**

## Summary

- The app does **not** collect, transmit, or sell any personal data to the
  developer or any third party.
- Your games (ROMs), battery saves, save states, and cheats are stored **on your
  device**.
- **Cloud saves are optional and off by default.** If you turn them on, your
  saves/states/cheats (never your ROMs) are backed up to **your own** Google
  Drive, in a private folder that only this app can access. The developer never
  receives this data.
- **Link play is device-to-device only.** When you link with another phone over
  Wi-Fi or Bluetooth, game data is exchanged **directly between the two phones**;
  nothing is sent to the developer or any server, and nothing is recorded.
- There are **no ads** and **no analytics/crash reporting** in version 1.0.

## What the app stores on your device

When you import a game, the app copies the ROM into its private app storage and
keeps your battery save, save states, thumbnails, and cheats there. This data
never leaves your device unless you explicitly enable Cloud saves (below). You
must supply your own, legally obtained game files — no games are included.

## Cloud saves (optional, off by default)

If you enable **Settings → Cloud saves → Sign in with Google**:

- The app uses Google Sign-In solely to access a **hidden, app-specific folder
  in your own Google Drive** (the `drive.appdata` scope — the **only** scope the
  app requests). The app **cannot** see any other file in your Drive.
- It backs up and restores your **battery saves, save states, thumbnails, and
  cheats**, plus a small manifest (game id, display name, last-updated time,
  your device name, and file checksums). **ROMs are never uploaded.**
- This data is stored in **your** Google account, under your control. The
  developer operates **no server** and never receives or stores your data.
  Google's handling of your Drive data is governed by
  [Google's Privacy Policy](https://policies.google.com/privacy).
- Your Google account email is shown in the app only so you know which account
  is connected. It is not stored or sent anywhere else.
- **Sign out** keeps all local data. **Delete cloud data** removes the app's
  folder from your Drive after you confirm.

The app's use of information received from Google APIs adheres to the
[Google API Services User Data Policy](https://developers.google.com/terms/api-services-user-data-policy),
including the Limited Use requirements.

## Link play (Wi-Fi and Bluetooth)

The app can link two phones to trade/battle between two games, the same as a real
GBA link cable. This is a **direct connection between the two devices**:

- **Wi-Fi** — the two phones connect over your **local network** (LAN sockets), and
  the host is announced on the local network (mDNS) only so the other phone can find
  it without typing an IP. No internet server is involved.
- **Bluetooth** — the two phones connect directly over **Bluetooth** (RFCOMM). The
  "nearby devices" permission is used **only** to find, pair with, and connect to the
  other phone for the link; it is never used to determine your location, and no scan
  results leave the device.

In both cases only the game's own link data is exchanged, **only between the two
phones**, only while a link session is active. None of it is collected, stored off
your device, or sent to the developer or any third party.

## Permissions

- **Vibration** — for cartridge rumble.
- Motion/light **sensors** — read on-device only, to drive tilt/gyro/solar
  cartridge features; never recorded or transmitted.
- **Internet / local network** — the optional Cloud saves feature, and
  device-to-device **Wi-Fi link play** on your local network. No gameplay data is
  sent to any server.
- **Nearby devices (Bluetooth)** — only to find, pair with, and connect to the other
  phone for **Bluetooth link play**. Declared `neverForLocation`; not used to derive
  location.

## Children's privacy

The app does not knowingly collect personal data from anyone, including
children. See the target-age guidance in the store listing.

## Data protection framework

As the developer is based in Costa Rica, the applicable data-protection
framework is **Costa Rica's Ley N.° 8968** ("Ley de Protección de la Persona
frente al tratamiento de sus datos personales"). Because v1.0 collects no
personal data on the developer's side, no registration of a database applies;
this will be reassessed if that changes (see "Future changes").

## Future changes (planned for v1.1)

A future version **may** add **advertising** and **crash reporting**
(e.g. Firebase Crashlytics). If and when that happens, this policy and the Play
Data Safety form will be updated **before** those features ship, describing
exactly what is collected and the choices you have.

## Changes to this policy

Material changes will be posted here with an updated date. Continued use after
an update constitutes acceptance of the revised policy.
