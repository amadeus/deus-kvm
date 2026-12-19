# Project instructions

## Git workflow

- Commit completed, verified work in logical commits unless the user explicitly asks to leave changes uncommitted.
- Keep outstanding hardware validation recorded in the plan; do not describe it as passed merely because the code is committed.

## Release downloads

- When changes affect either shipped app, keep the latest verified builds committed in the repo. Installing a build on a machine still requires updating the tracked downloads.
- Use `python3 scripts/release-pair.py --build` to refresh both downloads. If verified installers already exist, package those same builds and update the manifest hashes. Preserve the current counterpart for a single-platform update.
- For the Mac download, use the `deuskvm` profile for Apple notarization and staple the ticket. Verify the extracted app with `codesign`, `stapler validate`, Gatekeeper and `lipo -archs`. Verify the archived Windows installer matches the tested launcher.
- Run `python3 scripts/release-pair.py` and commit the changed root archives (`DeusKVM-mac-arm64.zip` and `DeusKVM-Companion-win-x64.zip`) together with `protocol/release-pair.json`. Check the commit includes the artifacts before reporting completion.

## macOS builds

- Build and package macOS apps for Apple Silicon (`arm64`) only.
- Do not create Intel (`x86_64`) or universal macOS builds unless the user explicitly requests a change to this requirement.
- Verify the packaged app contains only `arm64` before delivering a macOS release.
