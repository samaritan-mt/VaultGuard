# Build, install, test, and uninstall from source

VaultGuard is a macOS app with a Finder extension. These steps require macOS and Xcode; they cannot be performed on Linux. The project targets macOS 13.0 or later. Makefile builds use the arm64 macOS destination (`platform=macOS,arch=arm64`), so they are intended for Apple silicon. The project file contains a signing team value; before building, open the project in Xcode and set your own team for the app, extension, and tests as applicable. Signing and provisioning are your responsibility.

## Prerequisites and checkout

Install Xcode with its command-line tools, then clone the source repository and enter its directory. Run the commands below from the repository root. The Makefile expects Xcode at `/Applications/Xcode.app`.

```sh
make help
make build
```

`make build` clears extended attributes from the source tree and builds the app and Finder extension using the configured scheme and selected configuration (`Debug` by default). Build diagnostics are filtered to errors, warnings, and build status lines. There is no sample build output here: results depend on the local Xcode installation and signing setup.

## Makefile targets

- `make build`: build the app and Finder extension.
- `make run`: build, copy the app to `/Applications/VaultGuard.app`, then launch it.
- `make test`: build and run the automated tests, filtering test results and errors.
- `make clean`: stop VaultGuard processes, disable the Finder extension, remove `/Applications/VaultGuard.app` if present, and clean Xcode derived data. **This target removes `/Applications/VaultGuard.app`; do not run it if you want to keep that installation.**
- `make open`: open the Xcode project.
- `make logs`: stream VaultGuard and Finder-extension logs; press Ctrl-C to stop.
- `make ext`: build and install the app, register/select the Finder extension, restart Finder, and open VaultGuard.
- `make pkg`: run `build_pkg.sh` to build a Release app and create `VaultGuard.pkg` and `VaultGuard.pkg.sha256` in the repository root. It needs no certificate: the app is ad-hoc signed and not notarized. The script stages files in a temporary directory and removes it when it ends.
- `make help`: list the targets documented by Makefile comments.
- `_install`: internal Makefile target used by `run` and `ext` to copy the built app to `/Applications/VaultGuard.app`. Normally use `make run` or `make ext` instead of invoking it directly.

## Test

Run the test scheme on macOS:

```sh
make test
```

This invokes `xcodebuild test` for the Makefile's arm64 macOS destination. The tests use throwaway folders and a throwaway keychain, not your vaults or settings. Test success cannot be guaranteed in advance; inspect the command's result on your machine.

## Install and Finder extension

For an app-only installation, run:

```sh
make run
```

This builds, copies the app to `/Applications/VaultGuard.app`, and opens it. To register and activate its Finder extension as well, use:

```sh
make ext
```

Alternatively, `make build` creates the build product in Xcode's derived-data location; locate `VaultGuard.app` there and copy it to `/Applications` yourself. Run the app and enable VaultGuard under System Settings > General > Login Items & Extensions if needed. Full Disk Access may be needed for locations outside standard directories. The `pkg` target builds a package installer rather than installing it.

## Uninstall

Quit VaultGuard, then remove the installed app and disable its Finder extension. The Makefile's `clean` target does this along with stopping matching processes and cleaning derived data:

```sh
make clean
```

Be aware that it deletes `/Applications/VaultGuard.app`, regardless of how that app was installed. If you only want to uninstall the app without cleaning derived data, remove `/Applications/VaultGuard.app` manually and disable the extension in System Settings > General > Login Items & Extensions.

Uninstalling does not delete your vaults. Restore them, or save their recovery keys, first.
