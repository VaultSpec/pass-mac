# VaultSpec Pass for Mac

VaultSpec Pass is an end-to-end encrypted password manager for passwords, passkeys, two-factor codes, secure notes
and SSH keys. Everything is encrypted on your Mac before it's synced, so the server only ever stores ciphertext.

This repository has the Mac app:

- **The app**: your vaults in a native Mac window, a menu bar item, and opening at login. It updates itself (Sparkle).
- **AutoFill** for passwords, passkeys and one-time codes, in Safari and other apps.
- **Safari**: the VaultSpec Pass browser extension, bundled in the app.
- **Developer features**: a built-in SSH agent that asks before any key is used, git commit signing, and the `vsp`
  command-line tool. See [DEVELOPER.md](DEVELOPER.md).

The iPhone and iPad app is in [pass-ios](https://github.com/VaultSpec/pass-ios), the Android app in
[pass-android](https://github.com/VaultSpec/pass-android), and the web app and protocol specification in
[pass-FE](https://github.com/VaultSpec/pass-FE).

## Building

You need Xcode 26 or later and macOS 26.

```bash
open VaultSpecPass.xcodeproj                       # run the VaultSpecPassMac scheme
xcodebuild test -project VaultSpecPass.xcodeproj -scheme PassCore -destination 'platform=macOS'
```

To build on your own Mac, set your own development team and bundle identifiers in Signing & Capabilities.

`scripts/release-mac.sh` archives, signs, notarizes and packages a release as a DMG (`--dry-run` makes an unsigned
one).

### Safari extension

The Safari extension is the VaultSpec Pass browser extension from
[pass-extension](https://github.com/VaultSpec/pass-extension), the same code as the Chrome and Firefox builds. Its
built files are kept in `SafariExtensionResources/`, so the app builds without it. To update them after changing the
extension:

```bash
scripts/sync-safari-extension.sh path/to/pass-extension
```

Then build the app, and turn the extension on in Safari ▸ Settings ▸ Extensions.

## Layout

| Path | What |
|---|---|
| `Mac/` | The Mac app |
| `MacAutoFill/`, `AutoFill/` | The AutoFill extension (`AutoFill/` holds its model) |
| `MacCLI/` | The `vsp` command-line tool |
| `SafariExtension/`, `SafariExtensionResources/` | The Safari Web Extension target and the extension it bundles |
| `PassCore/` | Shared code: the protocol (`Crypto/VSP.swift`), API client, storage, sync, SSH agent, health checks |
| `Shared/`, `AppResources/` | Views, design, fonts and icons shared with the iPhone app |
| `spec/` | Protocol, API and test vectors, shared by every client |

`PassCore/`, `Shared/` and `spec/` are shared with [pass-ios](https://github.com/VaultSpec/pass-ios), so PassCore
still builds for iOS too. Changes to them belong in both repositories.

The tests check the protocol against every vector in `spec/`.

## Security

Please report vulnerabilities privately to support@vaultspec.in or through a
[GitHub security advisory](https://github.com/VaultSpec/pass-mac/security/advisories/new), not in a public issue.
How Pass keeps your data private: [vaultspec.me/privacy](https://vaultspec.me/privacy/).

## Licence

[GPL-3.0](LICENSE). The bundled Argon2 reference implementation is CC0, and brand icons come from
[Simple Icons](https://simpleicons.org) (CC0), and item and field icons are [Phosphor Icons](https://phosphoricons.com)
(MIT). Brand names and logos remain trademarks of their owners. Sources of each card and bank logo: [ICONS.md](ICONS.md).
