# TachiyomiSY iOS

Native SwiftUI port of [TachiyomiSY](https://github.com/jobobby04/tachiyomisy).
See [PORTING.md](PORTING.md) for the feature matrix, architecture mapping and
known limitations.

## Quick start

```sh
xcodegen generate
open TachiyomiSY.xcodeproj
```

Or from the command line:

```sh
xcodebuild -project TachiyomiSY.xcodeproj -scheme TachiyomiSY \
  -destination 'platform=iOS Simulator,name=iPhone 16 Pro' test
```

- Bundle ID: `eu.kanade.tachiyomisy.ios`
- Deployment target: iOS 17
- No third-party dependencies
