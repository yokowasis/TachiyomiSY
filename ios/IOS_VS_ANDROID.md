# iOS vs Android: what the iOS version has that Android doesn't

The iOS app is a native port of TachiyomiSY, and most of its features are ports of
Android features (see [PORTING.md](PORTING.md) for the full ported / not-ported
matrix). This document covers the opposite direction: the things the iOS version
does that the Android app does not.

## 1. Suwayomi server as a native source

Android only supports Suwayomi as a **tracker** (`app/.../data/track/suwayomi`):
it pushes reading status and progress for a manga to the server. Extensions run
on the Android device itself as APKs.

On iOS, `SuwayomiSource` is a first-class source backed by the server's GraphQL API
(`/api/graphql`):

- The server library is browsable, searchable and readable like any other source.
- Chapters and pages come from the server, including scanlator metadata.
- Every source installed on the server is available through the app without
  installing anything on the phone.

## 2. Two-way library sync with the server

`SuwayomiLibrarySync` keeps the phone's library and the server library in step:

- Favorites added on the phone are added on the server, and vice versa.
- Entries removed on the server are un-favorited on the phone.
- Deletions made on the phone are pushed to the server using **explicit
  tombstones** (recorded when you actually remove a manga), so a stale or wiped
  local database can never delete the server library.
- Sync runs automatically on app start/resume (throttled) and on pull-to-refresh
  in the Library.

Android has no equivalent; its Suwayomi integration does not manage library
membership.

## 3. Two-way read-state sync

Read state is synchronized per chapter with the server:

- Reading a chapter pushes `isRead` and `lastPageRead` to the server.
- Pulling merges the server state monotonically: a chapter never goes back to
  unread locally, and the furthest page read wins.
- Progress is pushed as you read (serialized per chapter, so updates never race).

## 4. Global search across all server-side sources

Android's global search searches the extensions installed on the device. iOS
global search does that for the native sources **and** fans out to every source
installed on the Suwayomi server concurrently, grouping results by source.
Search results from the server are lightweight stubs; opening one fetches its
details and chapters on demand.

## 5. Extensions are compiled in, not installed

On Android each source is an extension APK that is installed and updated
individually. On iOS the sources are native Swift compiled into the app (Local,
MangaDex, MangaK, Komiku, Goda, Weeb Central, Suwayomi), so there is no extension
install/update step, and sources can be hidden or shown per source in Settings.
The Suwayomi server supplies the wider extension ecosystem instead.

## 6. Files app access to local manga and downloads

`UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace` expose the app's
Documents folder in the iOS Files app, so CBZ/ZIP archives can be dropped in from
Finder or Files, and downloaded chapters can be taken out, without a document
picker round-trip. Local manga lives in `Documents/LocalManga`, downloads in
`Documents/Downloads`.

## Notable behavioural differences (same feature, different implementation)

| Area | Android | iOS |
| --- | --- | --- |
| Image decoding | Samples to view size (`ImageDecoder.calculateInSampleSize`), optional lower color depth on low-RAM devices | Never re-encodes; original bytes are cached, decoded at source resolution with only a 2000 px width cap |
| Suwayomi support | Tracker (status/progress) | Native source + library/read-state sync |
| Extensions | APK installs/updates | Compiled-in native sources, plus the server ecosystem |
| Downloads | DownloadManager with a queue | Download queue (single/bulk/unread/next 10) writing to a temp folder and moving into place atomically |
| Persistence | SQLDelight | SwiftData |
| UI | Jetpack Compose | SwiftUI |

## What Android has that iOS does not (yet)

Trackers (MAL, AniList, Kitsu...), advanced reader features (double pages, zoom,
GPU image processing), background library updates (WorkManager), Google Drive /
SyncYomi sync, dynamic categories, recommendations, tablet-specific layouts and
the on-device extension ecosystem. See [PORTING.md](PORTING.md).
