# Nami App Store submission checklist

## Prepared in this repository

- Bundle ID: `me.stageguard.Nami`
- Version: `1.0`
- Build: `1`
- Minimum OS: iOS/iPadOS 17.0
- App icon: 1024 x 1024, opaque RGB
- Screenshots: five opaque JPEGs for 6.9-inch iPhone and 13-inch iPad
- English listing copy and App Review notes
- Privacy-policy URL: `https://github.com/StageGuard/NamiBroadcaster/blob/main/PRIVACY.md`
- Support URL: `https://github.com/StageGuard/NamiBroadcaster/blob/main/SUPPORT.md`
- Privacy and support contact: `sg@mamoe.net`
- Copyright: `2026 StageGuard`
- Privacy manifest and required-reason API declarations
- Camera, microphone, and local-network usage descriptions
- App Store distribution export configuration

## Required from the account owner

- Confirm that `Nami` is available and create or identify the App Store Connect app record.
- Commit and push `PRIVACY.md` and `SUPPORT.md` to the public `main` branch,
  then verify both URLs without signing in to GitHub.
- Confirm that the App Store Connect account's legal seller identity is correct;
  the storefront seller name is controlled by that account rather than app metadata.
- Confirm price, territories, primary category, age-rating answers, and release method.
- Complete App Privacy answers in App Store Connect. The current implementation declares no tracking and no data collected by the developer.
- Complete export-compliance questions. Nami includes SRT with OpenSSL, so the encryption answer must be based on the account owner's distribution plan and legal determination; do not claim an exemption without verifying it.
- Review and approve the generated app icon, screenshots, and listing copy before the first upload because an uploaded build number cannot be replaced.

## Suggested defaults awaiting approval

- Price: Free
- Primary category: Photo & Video
- Availability: Worldwide, subject to export-compliance requirements
- Release: Manually release after App Review approval
