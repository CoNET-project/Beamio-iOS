# Beamio iOS host packaging

This file describes how formal iOS packages are built and how the gates are run.

## Product rule (formal)

All formal iOS packages must be produced by `scripts/build-ios-formal.sh` (or another packaging script that uses the same gates). Any other packaging path is refused.

## Formal packaging steps

1. Sync the frozen PWA ZIP into the host tree (`scripts/syncEmbeddedPwaZipToNativeShells.sh`).
2. Run the authoritative gate (`$BEAMIO_SHELL_GATE/verify-shell-pwa-version.sh`) in **ios-prebuild** mode. `scripts/build-ios-formal.sh` accepts **only exit 0** for this stage (`scripts/ios-gate-exit-map.sh` → `gate_exit_decision formal`). Any other exit code is rejected and the formal build stops with exit 1; no IPA is produced.
3. Build and export the IPA.
4. Run the same authoritative gate in **ios-artifact** mode against the built `.app` / `.ipa`. Again, only exit 0 is accepted for the formal product.
5. The formal product file is always named `CashTrees_iOS.ipa` (optional second export: `CashTrees_iOS-<method>.ipa`). `scripts/build-ios-formal.sh` does **not** rename the IPA for non-zero gate results, because those results never reach a successful formal export.

## Required environment

The three gate files must match these pins before the formal build runs. Any mismatch stops the build, and the pin checks run before the output directory is created:

- `verify-shell-pwa-version.sh` `2688b0e49c67563460f6c100aca7b12485400bb0a65143f770d651f4ac8d16b5` (`PIN_GATE`)
- `verify-delegated-freeze.py` `26a43f7f19c3557bb673215815ffdf2a905aed70db2a2c560b4fe5e8c555b270` (`PIN_FREEZE`)
- `verify-ios-single-zip.sh` `990cb82bbc69949d5fb5606722e6c5e3f32d3d22015f011aad0606ed1bbb3a6a` (`PIN_SINGLE`)

Before any `xcodebuild` call, the `ios-prebuild` gate result must be exit 0. Any other exit code stops the build.

- `BEAMIO_SHELL_GATE` must point at the directory that holds the authoritative gate scripts (`verify-shell-pwa-version.sh`, `verify-delegated-freeze.py`, and the matching single-ZIP helpers).
- `BEAMIO_PWA_EXPECTED_ZIP_SHA256` must be the 64-hex SHA-256 of the frozen SilentPassUI ZIP that is embedded in the package.
- For a formal package, the repository-root `pwa-freeze-manifest.json` must match that ZIP (see the freeze / single-ZIP rules).

## Single-ZIP pin (this host)

`scripts/verify-ios-single-zip.sh` is a host-side copy of the single-ZIP gate. Its content SHA-256 must stay pinned to:

`990cb82bbc69949d5fb5606722e6c5e3f32d3d22015f011aad0606ed1bbb3a6a`

If that file changes, update `PIN_SINGLE` in `scripts/build-ios-formal.sh` (near line 47) in the same change and re-run the packaging gates.

## Authority note

The freeze / version / single-ZIP **verdict** always comes from `$BEAMIO_SHELL_GATE`. Host-side copies under `scripts/` are for local wiring and pin checks only; they must not invent a second packaging policy.
