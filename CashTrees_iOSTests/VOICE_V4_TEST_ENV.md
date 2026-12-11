# Voice V4 host test environment (CashTrees_iOSTests)

This note lives under the test target so main packaging docs do not need host-only fixture environment names. Literals below are the real names used by fixture scripts and XCTest wiring.

## Isolated V4 SI fixture

For the isolated V4 SI fixture (loopback `/post`, not the public SI fleet):

```bash
V4_SI_PWA_LOOPBACK=1 V4_SI_FIXTURE_PORT=18765 BEAMIO_ISOLATED_V4_TEST=1 \
  ./scripts/run-v4-si-isolated-fixture.sh
```

Optional: set `V4_SI_FIXTURE_PORT` to a free local port. The fixture is for host tests only.

## XCTest / build-for-testing

When running the host unit suite that needs the XCTest relay compile flags:

```bash
# Example: Debug + BEAMIO_TEST_HOOKS (same shape as CI / local full suite)
xcodebuild test \
  -project CashTrees_iOS.xcodeproj \
  -scheme CashTrees_iOS \
  -destination 'platform=iOS Simulator,id=<UDID>' \
  OTHER_SWIFT_FLAGS='$(inherited) -DBEAMIO_TEST_HOOKS'
```

`BEAMIO_ISOLATED_V4_TEST=1` may be set alongside fixture scripts that the suite starts.

## Loopback SI notes

`V4_SI_LOOPBACK=1` enables the test-only `/post` loopback used by Voice V4 host fixtures. Do not point production packaging at this path.
