# Security policy

Kairos can tap, type and read the screen of a real phone. Please treat issues that could make it
act without the user's intent, leak screen contents or leak keys as security issues.

## Reporting

Please **do not open a public issue.** Use GitHub's private vulnerability reporting (the
**Security** tab → **Report a vulnerability**) on this repository. Include steps to reproduce,
the affected version or commit, and the impact you see.

You will get an acknowledgement within 7 days. Fixes for confirmed issues are prioritised over
feature work, and you are credited in the release notes unless you prefer not to be.

## In scope

- Actions performed without an utterance, or a risky action that skips the countdown
- API keys leaving the Keychain (logs, diagnostics, crash reports, pasteboard, network)
- Screenshots or typed text reaching anything other than the selected brain
- The loopback replacing or reconfiguring a VPN it did not start
- Malicious model output escaping `PhoneAction` validation (bounds, text, gesture limits)

## Supported versions

Only the latest release and `main` receive fixes while Kairos is in 0.x.
