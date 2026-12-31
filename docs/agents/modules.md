# Modules

Vane is split into Swift modules so no single release compile needs more memory than a CI
runner has (the one-module app needed 10.9 GB; runners have 7 GB). Read this before adding
a file, moving code between modules, or adding a dependency between them.

## Layers

Lowest first. A module may only import the ones below it.

| Module | Holds |
| --- | --- |
| `VaneCore` | No UI. Also compiled into the iOS app (`iOS/project.yml`), so it is `public` and imports no AppKit/UIKit. |
| `vane` (Sources/Vane) | The browser: engine, tabs, sidebar, windows, spaces, design (`Look`, `Motion`, `UI`). Everything that runs per frame. |
| Feature modules (`Vane<Feature>`) | Cold-path features: settings panes, imports, updater, devices, AI, sync, extensions, passwords… Each imports `vane` (and lower features if needed). |
| `VaneApp` (Sources/VaneApp) | The executable: `main.swift` and the launch sequence. Imports everything and connects features to `vane`. |

## Performance rule: per-frame code stays in `vane`

`vane` is built without `-cross-module-optimization`: with it, the optimizer compiled 1,297
per-frame functions inside `vane` differently. So calls from other modules into `vane` are
not inlined, and even with the flag the compiler cannot inline some calls across a module
boundary (for example `==` on an enum with a `String` raw value, or
anything reading private task-local storage). So code that runs during animation, scrolling,
sidebar layout, tab switching or page resizing must live in `vane` together with what it
calls. Only user-action and background paths (opening a pane, importing, syncing, checking
for updates) may cross a boundary.

Any change shifts the optimizer's global inlining and function-merging choices, so per-frame
functions never compile byte-identically across a module move (in both directions: some
now inline a helper they used to call). The gate is timing, not machine code: run the
headless animation suite on the base and the new release test build, alternating, and
compare `median_cpu_ms` and `dropped_pct` per case:

    swift build -c release --build-tests -Xswiftc -enable-testing -Xswiftc -DDEBUG
    VANE_UI_PERFORMANCE=1 VANE_UI_HEADLESS=1 swift test -c release --skip-build \
        -Xswiftc -enable-testing -Xswiftc -DDEBUG --filter AnimationSuitePerformanceTests

`scripts/compare-release-code.py BASE NEW --hot REGEX` lists which per-frame functions
compiled differently, to explain a timing difference; it is not a pass/fail gate.

## Access

- Code in a feature module uses `vane` declarations marked `package`, not `public`.
  Add `package` only to what is used across the boundary.
- A class that becomes `package` and has no subclasses gets `final`. Otherwise the
  optimizer must assume another module may subclass it and stops devirtualizing calls.
- `VaneCore` stays `public` (the iOS app compiles it into its own module).
- A struct's synthesized memberwise initializer is never `package`. If a feature module
  needs to construct a `vane` struct, write a `package init` with the same labels and
  defaults (an Optional `var` defaults to `nil`) inside the struct, so `vane`'s own calls
  keep working; or, for a shorter signature, put it in an extension so the memberwise one
  stays. A call that can't see the initializer reports "missing argument for parameter
  'from'": it fell through to `Decodable`'s `init(from:)`.
- A SwiftUI body that "cannot be type-checked in reasonable time" after a move usually hides
  an inaccessible member; check each `vane` member the view uses.
- SwiftUI also declares `Tab`. Each feature module that imports both has a
  `TabAlias.swift` (`typealias Tab = vane.Tab`); being internal, it can't appear in a
  `package` signature, so write `vane.Tab` there.
- Making a `vane` function `package` stops the optimizer from changing its signature (dead
  arguments, ownership). Mark only what another module calls, and keep per-frame helpers
  internal.

## When `vane` needs a feature

`vane` cannot import a feature module. Where `vane` calls into a feature, declare a hook in
`vane` (`Sources/Vane/<Feature>Hooks.swift`): a `package` protocol or `package static var`
closure with a safe default. The feature module's `package static func install()` fills it,
and `installFeatures()` (Sources/VaneApp/Features.swift, called at launch and by the test
bundle) calls every `install()`. Hooks are for user actions and background work only, never
per-frame code.

## Tests

The test target imports every module (`@testable import`). The test bundle installs the
feature hooks before the first test (Tests/VaneTests/InstallFeatures.swift), so tests that
drive `vane` reach the real features.

## Budgets

`scripts/check-modules.py` (run by [the project rules](enforcement.md)) fails when a module grows past its line
budget, when `VaneCore` imports a UI framework, or when a script or workflow names a source
path that no longer exists. When `vane` nears its budget, move a cold-path feature out.
