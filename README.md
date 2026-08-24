# MDViewer

A native macOS app: Swift 6 + SwiftUI, built with SwiftPM. Scaffolded from
`macapp-template`; see `CLAUDE.md` for the project layout and conventions.

## Build and run

```sh
make run      # build, bundle, launch
make test     # run the AppCore test suite
make shot     # screenshot the window to build/screenshot.png
make install  # copy a release build to /Applications
```

Run `make` alone for the full list of targets.

There is no `.xcodeproj`: this is a plain SwiftPM package, and
`Scripts/bundle.sh` assembles the `.app` around the built executable.
Adding a source file means creating it under `Sources/AppCore/`.

Requires macOS 26+ and Xcode 26+. Builds are ad-hoc signed and unsandboxed.
