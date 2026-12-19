# Keiyoushi index sync + native source mapping

Direction chosen: **B** - sync the Keiyoushi extension catalog (`index.pb`) into the
iOS app, and map catalog entries to native Swift sources. Extensions without a
native implementation are shown as unavailable on iOS (APKs can't run here).

## Why this shape

`index.pb` (https://github.com/keiyoushi/extensions/raw/repo/index.pb) is a
gzip-compressed protobuf describing ~1,700 Keiyoushi extensions: name, package,
version, language, icon URL, APK/JAR URLs, and the sources each extension
provides (`id`, `name`, `lang`, `homeUrl`). It is data, so iOS can sync and
display it. The APKs it points to are Android DEX code, which iOS cannot load -
hence the native mapping layer.

## Architecture

```
Keiyoushi/
  ExtensionIndex.swift      Codable catalog models
  GzipDecoder.swift         gzip header/trailer + raw DEFLATE (Compression)
  ProtobufReader.swift      minimal protobuf wire-format reader
  ExtensionIndexParser.swift  decodes ExtensionRepoIndex (also accepts index.json)
  ExtensionCatalogStore.swift caches catalog JSON in Application Support
  NativeSourceRegistry.swift  source id / package -> native Swift source
  ExtensionCatalogView.swift  catalog UI (Browse or More -> Extensions)
```

### Sync

- Repo URL configurable in Settings, default the Keiyoushi `index.pb`.
- `URLSession` fetch -> gunzip -> protobuf decode -> cache as JSON + `lastSync`.
- Manual "Sync now" plus refresh-on-open when stale (> 24h); errors keep cache.
- Also support `index.json` (same data) for fallback/debugging.

### Native mapping

```swift
enum NativeSourceRegistry {
    static let factories: [Int64: () -> any Source] = [
        4_838_485_846_640_015_979: { KomikuSource() },
        5_020_395_055_978_987_501: { MangaKSource() },
        4_273_874_799_952_447_458: { GodaSource() },
        // ...
    ]
    static func packageName(for sourceId: Int64) -> String?
}
```

- `SourceManager` becomes dynamic: `LocalSource` always; online sources are
  enabled by source id (UserDefaults), defaulting to the currently compiled ones.
- Adding/removing an extension in the catalog toggles the mapped source ids.
- Extension rows show "Native" vs "Not available on iOS"; the detail sheet lists
  each source with its status.
- No APK download, no code execution - only native sources are ever enabled.

### UI

- New screen: **Browse -> Extensions** (catalog) with search, language sections,
  icon, version, source count, sync status.
- Extension detail: description, version, source list with native badges and an
  Add/Remove button when at least one source is native.
- Note in the footer explaining the APK limitation.

## Milestones

- **M1 - Decoder**: gzip + protobuf parsing of the real `index.pb`, verified by
  unit tests (extension count, known entries like MangaK/Komiku, source ids).
- **M2 - Catalog UI**: sync/caching, list, search, detail sheet.
- **M3 - Native mapping**: registry + dynamic `SourceManager` + Add/Remove.
- **M4 - Tests + device**: UI test for the catalog, full suite, install on iPhone.

## Risks

- Protobuf field numbers are undocumented in the repo: derive them from Mihon's
  generator or cross-check against `index.json` from the same repo.
- Large catalog (878 KB decoded): parse off the main thread; cache the decoded
  JSON rather than the raw protobuf.
- Cloudflare-gated sites still can't be read without a WKWebView challenge
  solver, independent of this catalog work.
