# Contributing to Spyglass

## Reporting a bug

[Open an issue](https://github.com/Wodiom/Spyglass/issues/new/choose) and include your Spyglass version, your macOS version, what happened and how to make it happen again. If a file previews wrong, attach a small sample file when you can share it.

Security problems go through [SECURITY.md](SECURITY.md), not a public issue.

## Building from source

You need Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`). `project.yml` is the source of truth; the Xcode project is generated from it.

1. Create `Secrets.xcconfig` at the root with your own signing team: `DEVELOPMENT_TEAM = <your team ID>`.
2. Copy `GoogleOAuth.plist.example` to `GoogleOAuth.plist`. Fill in your own Google OAuth client only if you work on the Google Drive previews.
3. Generate the project and build:

   ```sh
   xcodegen generate
   xcodebuild -project Spyglass.xcodeproj -scheme Spyglass -configuration Debug -derivedDataPath /tmp/spyglass-dd build
   ```

   `scripts/build.sh` does the same and installs the Debug build into `/Applications`.

4. Run the tests:

   ```sh
   xcodebuild -project Spyglass.xcodeproj -scheme SpyglassKit -destination 'platform=macOS' -derivedDataPath /tmp/spyglass-dd test
   ```

Keep build output outside the checkout if it lives in an iCloud-synced folder such as `~/Desktop`. iCloud adds file attributes that make codesign fail with "resource fork, Finder information, or similar detritus not allowed".

## Pull requests

Pull requests that fix bugs are welcome. For a new feature or format, open an issue first so we can talk about it before you spend time on it.

## License

Spyglass is licensed under [PolyForm Shield 1.0.0](LICENSE). By sending a pull request you agree that your contribution is released under the same license.
