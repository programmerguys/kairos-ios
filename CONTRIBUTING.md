# Contributing to Kairos

Thanks for helping. Kairos drives a real phone on a real person's behalf, so the bar is
correctness first, then clarity, then speed.

## Ground rules

- **No secrets, ever.** No API keys, certificates, provisioning profiles, private IPs, device IDs
  or personal data in code, tests, fixtures, screenshots or commit messages. Keys go through
  `KeychainSecretProvider`; endpoints go through configuration.
- **No hard limits in the loop.** The agent loop has no keyword lists and no step, time or cost
  cutoffs. A safety rule belongs in the model contract (`confirm`) or the risk countdown.
- **No third-party branding.** Do not add logos, icons or artwork from other projects. Code under
  a compatible license is welcome: keep its header and add a row to `THIRD_PARTY_NOTICES.md`.
- **Modules stay independent.** Packages depend on protocols, not on each other's concrete types.
  Concrete types meet only in `App/Sources/Integration/KairosAppCoordinator.swift`.

## Setup

```sh
brew install xcodegen
for p in Packages/*; do (cd "$p" && swift test); done
xcodegen generate
xcodebuild -project Kairos.xcodeproj -scheme KairosApp \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

## Pull requests

1. One topic per PR. Explain *why*, what you verified and what you did not.
2. Add or update tests in the package you touched. CI runs every package's `swift test` and an
   unsigned simulator build of all three targets.
3. UI changes: attach simulator screenshots of the states you changed (idle, running, countdown,
   drawer). Launch arguments `-kairos-drawer medium|large` and `-kairos-drawer-expanded` help.
4. Swift 6 strict concurrency must stay clean, with no new warnings.
5. Update `CHANGELOG.md` under *Unreleased*.

By contributing you agree that your contributions are licensed under the Apache License 2.0.
