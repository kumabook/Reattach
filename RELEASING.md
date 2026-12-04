# Releasing Reattach 2.0

## Release contents

- iOS: 2.0.0, build 43. Build 42 is already uploaded but does not include the final split-pane changes.
- Daemon: 2.0.0. Ship it before releasing the iOS app so users can obtain the matching tmux and clipboard features.
- English/Japanese App Store text: `fastlane/metadata/{en-US,ja}/`.
- TestFlight testing notes: `fastlane/changelog.txt`.
- GitHub release notes and upgrade details: `CHANGELOG.md`.
- Website: `docs/index.html` and `docs/ja/index.html`. Both currently label 2.0 as being prepared for release.

## Verification

Use Xcode 27.2 or later for the iPhone Duo release build. Check the app target's version and build in both Debug and Release configurations; test targets have separate version numbers.

```sh
cargo test --manifest-path reattachd/Cargo.toml --locked
cargo test --manifest-path reattachd/Cargo.toml --locked -- --ignored
xcodebuild -project ios/Reattach.xcodeproj -scheme Reattach \
  -destination 'platform=iOS Simulator,name=iPhone Duo,OS=27.2' test
```

The ignored Rust tests start isolated tmux servers. Verify the app on a real device before submitting: custom prefix navigation, copy-mode selection and clipboard transfer, Japanese composition, disconnect/reconnect, and returning from the background. Confirm iPad navigation and English/Japanese layouts as well.

## App Store preparation (Xcode Cloud)

1. Use the existing enabled `Default` Xcode Cloud workflow for the Reattach product. It watches `main` changes under `ios/` and archives the `Reattach` scheme for App Store distribution.
2. Confirm the **Xcode Cloud build number** exceeds the highest build already uploaded to App Store Connect. Cloud numbering is separate from `CURRENT_PROJECT_VERSION`; changing the project number does not fix a Cloud number collision. Avoid manual uploads during this workflow.
3. Push the release commit and wait for the Cloud archive and App Store Connect processing. Verify the source commit and select the resulting valid build for the 2.0.0 draft. Add English/Japanese TestFlight notes from the metadata directory.
4. Review the English/Japanese description, promotional text, release notes, screenshots, review contact, authentication instructions, and QR attachment. Existing screenshots have not been refreshed for 2.0.
5. Verify the public review server using the credentials already in the review notes. Use an app-style User-Agent for scripted checks: Cloudflare may reject Python's default User-Agent even when the credentials are valid.
6. Keep release mode manual. Complete any newly required App Store attributes and submit the selected build for App Review. Do not manually release the iOS app before approval and final verification.

## Daemon and website publication

1. Commit only the release files and intended signing configuration changes. Keep unrelated Android work and unverified local Xcode Cloud manifest changes separate.
2. Push the release commit to `main`. Changes under `docs/` deploy automatically to GitHub Pages; retain the preparation wording until the app is available.
3. Create and push `v2.0.0` only when ready to publish daemon binaries. The tag workflow builds five targets, publishes a GitHub release, and updates the Homebrew tap when its token is configured.
4. Verify all daemon release assets and the Homebrew update, and use the curated 2.0.0 changelog in the GitHub release description.
5. After App Review approval and final testing, release the app manually. Remove the website's preparation wording and mark the changelog with the actual release date.

Never commit App Store Connect keys, generated API credentials, local build artifacts, or review contact details.


### Build 43 follow-up

Build 42 does not contain the final split-pane layout features. Submit build 43, which includes independent scrolling, tmux border colours, the display-mode menu, external keyboard focus fixes, and slow-response status.

Update the review server daemon to the same source revision. Older daemons retain single-pane display.

Validation before packaging: 43 iOS unit tests; display-mode menu, split selection, and rotation UI test; 36 Rust unit tests and isolated tmux border inheritance/change tests. English and Japanese strings were checked against the built app.

## Submission record — 2026-11-09

- Source: `7d1f1feed09a92a57e53ba900b6b3a9ae1a2e478`.
- Daemon: `v2.0.0` published by GitHub Actions; all five builds and the Homebrew tap update succeeded. The review server now runs the published Linux musl artifact.
- Xcode Cloud build 42 collided with the previously uploaded manual build. Retrying the same release commit produced build 43, now valid in App Store Connect.
- iOS 2.0.0 (43): `WAITING_FOR_REVIEW`, manual release. Submission: `a49ad643-eb85-4bb8-b42f-3b7738d6c419`.
- Completed the newly required `socialMedia` age-rating attribute as false; other rating answers were preserved.
- Verified public registration, terminal output, pane geometry/borders, and WebSocket tmux/clipboard capabilities using the review-note Cloudflare credentials. Existing QR attachment and store screenshots are complete.

## Resubmission record — 2026-11-10

- Selected Xcode Cloud build 44, source `97a57ddfcdbcbe56e138642ec2ab3e4a4401fd3c`, for 2.0.0. Release mode remains manual.
- The rejection reports a crash after initial launch. The cause remains unknown; no crash report or device/OS details were included in the message received. The review notes explicitly state that a crash fix has not been confirmed and request those details if it recurs.
- Local Xcode 27.2 Release builds reached initial setup on a fresh iPhone 17 simulator (iOS 27.2) and on the physical iPhone Duo. The device used temporary launch defaults to display the unconfigured state without deleting user data. These checks do not establish that the App Store-distributed build is free of the reported crash.
- Reverified public registration, terminal output, and authenticated WebSocket support using the existing review credentials.
- Added English/Japanese permission card screenshots and release notes. The screenshot UI test passed for both languages. The Japanese iPhone set preserves the five previously inherited English images and adds the Japanese card image; the existing iPad set remains unchanged.
- Screenshot capture fixtures added locally after build 44 are debug-test-only and are not part of that submitted binary. See `fastlane/screenshot_sources/README.md` for reproduction.
- Resubmitted at 19:11 JST. Version and submission state are `WAITING_FOR_REVIEW`; selected build is 44 and release mode is `MANUAL`. Submission: `a49ad643-eb85-4bb8-b42f-3b7738d6c419`.
- All screenshots finished processing: six iPhone images per locale and four existing English iPad images. The review QR attachment remains complete.

## Resubmission record — 2026-11-10 (build 45)

- Withdrew the build 44 submission and selected Xcode Cloud build 45, source `bdf5efe`, for 2.0.0. Release mode remains manual.
- Build 45 adds pane splitting from the tmux layout display mode, shown only when the daemon advertises `pane_split`, and window creation without a selected pane.
- Published daemon `v2.0.1`; all five builds and the Homebrew tap update succeeded. The review server now runs the 2.0.1 Linux musl artifact (previous binary kept as `/usr/local/bin/reattachd.2.0.0`). Verified its pane stream advertises `pane_split` and that Cloudflare Access forwards authenticated requests.
- Reduced the iPhone screenshots to five per locale (the one-tap command image was removed), aligned the permission card with the shared device frame, and localized the Japanese headlines. Generation: `fastlane/screenshot_sources/render_iphone.py`. Three uploads stalled in processing and were re-uploaded; all 14 images are complete and ordered.
- Updated the release notes for pane splitting and reattachd 2.0.1, and the review notes for build 45.
- Submitted for review. State `WAITING_FOR_REVIEW`; submission `9e8e5428-830e-4a23-ae6e-ce8bc49757f9`.

## Submission record — 2026-11-17 (iOS 2.0.1 and Mac 2.0.1)

### iOS 2.0.1 (48)

- Selected Xcode Cloud build 48, source `dfda3b8`. It shows running coding agents, follows tmux activity for unread panes, opens the permission inbox from permission notifications, and polls each server independently. Build 47 (`9ee75bc`) was superseded and not used.
- Published daemon `v2.0.4`; all five builds and the Homebrew tap update succeeded. The review server was running 2.0.2 and now runs the 2.0.4 Linux musl artifact (previous binary kept as `/usr/local/bin/reattachd.2.0.2`).
- The review server's EC2 public IP changed to `54.238.255.128` (no Elastic IP); the `reattach-demo` SSH host entry was updated. The app connects through Cloudflare, so the IP change does not affect review.
- Verified through Cloudflare with the review-note credentials: no credentials returns 403, Access credentials without a device token return 401, registration with the reusable setup token succeeds, and `/sessions`, `/activity` and `/attention` return 200. A `release-check-2.0.1` device remains registered on the review server.
- The 2.0.0 QR attachment cannot be downloaded through the API, so the same setup URL was regenerated from the review server's reusable token and attached as `Reattach-2.0.1-review-QR.png` (decoded and verified before upload).
- Release notes and review notes updated for 2.0.1 and reattachd 2.0.4. Release mode `MANUAL`.
- Submitted: state `WAITING_FOR_REVIEW`; submission `dbd639e3-b4f6-4df7-85b2-4d7f46c3242b`.

### Mac 2.0.1 (3) — first Mac submission

- Source `55ac55f`. Added Cloudflare Access service-token fields (Client ID and Client Secret, stored in Keychain per server URL) to the Connection settings so reviewers can reach the review server. Verified registration and API access against the review server with the same connection code; the Settings UI entry flow itself was not exercised against the review server.
- Archived locally and uploaded with `xcodebuild -exportArchive` (destination `upload`). Renamed the App Store version record from 1.0 to 2.0.1, set release mode `MANUAL`, copied copyright and support/marketing URLs from iOS, and uploaded the descriptions and promotional text from `macos/AppStore/`.
- Screenshots: two per locale at 2880x1800 in `fastlane/screenshots_mac/`, rendered by `fastlane/screenshot_sources/render_mac.py` from panel-window captures of the app connected to a local demo reattachd with sample tmux sessions. Only the app window was captured.
- Review notes describe the menu bar app and the Settings steps: address and port, Cloudflare Access credentials, and the reusable setup token.
- Submitted: state `WAITING_FOR_REVIEW`; submission `bf80a579-7511-435d-9e22-98464e6d601f`.
- When preparing demo tmux sessions, always target the demo socket with `tmux -S <socket>` and unset `TMUX`; otherwise commands such as `kill-server` reach the developer's own tmux server.

## Submission record — 2026-11-29 (iOS 2.1.0 and Mac 2.1.0)

### iOS 2.1.0 (62)

- Selected Xcode Cloud build 62, source `1279335`. The push did not trigger Xcode Cloud (the head commit did not touch `ios/`), so the run was started through the App Store Connect API. Archive, internal and external TestFlight all succeeded.
- 2.1 adds the first-run setup guide (`reattachd init` and the QR code), helper keys above the on-screen keyboard in direct input mode, ⌘⇧P / ⌘⇧I shortcuts, and replies from Apple Watch behind Reattach Pro. Command history keeps 100 entries for everyone; the Mac app stays free.
- Published daemon `v2.1.0` and `v2.1.1` (`reattachd init`, Mac app pairing via `reattach-mac://`). The review server ran 2.0.4 and now runs the 2.1.1 Linux musl artifact (previous binary kept as `/usr/local/bin/reattachd.2.0.4`).
- The Cloudflare Access service token was rotated on 2026-11-28. The old secret was still in the review notes, and the 2.1.0 review notes had lost the connection steps and the QR attachment. Rewrote the notes with the new secret, regenerated the setup URL QR from the reusable token as `Reattach-2.1.0-review-QR.png` (decoded and verified) and attached it.
- Verified through Cloudflare with the new credentials: registration with the reusable setup token succeeds and `/sessions`, `/activity` and `/attention` return 200. The check devices and older `release-check-*` / `App Review build43 verification` devices were revoked afterwards.
- Store: new text and screenshots uploaded with deliver (fastlane 2.242.0). iPhone 6.9", iPhone Duo (outer display, with the pane layout on the opened inner display in landscape), iPad 13" and Apple Watch 46mm; six images per device and locale, two for Watch. The product page header and search result image (universal 5244x2950) was uploaded and placed with `fastlane/upload_creative_assets.rb`, since deliver does not support it yet.
- Release mode `MANUAL`. Submitted: state `WAITING_FOR_REVIEW`; submission `685d543c-2ec4-42a1-84f4-e8e6a61bf0ca`.
- At release, revert `1279335` to publish the new top page.
- Approved and released manually, iOS only. The top page revert waited until Mac 2.1.0 was released.

### Mac 2.1.0 (4)

- Source `ff06d58`. Adds pasting a setup URL into Settings > Connection ("Setup URL or Token") and the `reattach-mac://pair` link that `reattachd init` opens, with a confirmation before connecting. `macos/Tests/run.sh` passed.
- Archived locally and uploaded with `xcodebuild -exportArchive` (destination `upload`). Created the 2.1.0 version through the API, uploaded the descriptions and promotional text from `macos/AppStore/` and wrote the what's new text. Screenshots were inherited from 2.0.1.
- Review notes updated for 2.1.0 and the rotated Cloudflare Access secret.
- Release mode `MANUAL`. Submitted: state `WAITING_FOR_REVIEW`; submission `68d88ecd-6f14-48c9-93d2-7a94cd93c659`.
- Approved and released manually on 2026-11-30, together with iOS 2.1.1. Reverted `1279335` to publish the new top page.

## Submission record — 2026-11-30 (iOS 2.1.1)

### iOS 2.1.1 (66)

- Selected Xcode Cloud build 66, source `8d1abd1` (the push to `main` triggered the run).
- Fixes Apple Watch staying locked after buying Reattach Pro on iPhone: the iPhone now sends its purchase state with the server connections through WatchConnectivity, and the Watch keeps it alongside its own StoreKit entitlement. DEBUG builds always unlock Pro, so this needs checking with the store build.
- Adds a Reattach Pro section (status, upgrade, restore purchase) to App Settings, opens App Settings from the main screen instead of the server list, and uses a desktop icon for server settings, which can now be closed without saving.
- Sheet buttons are xmark / checkmark icons so they join the toolbar side bar on iPhone Duo. The widget shows the update time on the unread row instead of a relative time.
- Release notes from `fastlane/metadata`; screenshots inherited from 2.1.0. Review notes carried over from 2.1.0 with the 2.1.1 changes added, and the setup URL QR attached again. The review server responds through Cloudflare.
- Release mode `MANUAL`. Submitted: state `WAITING_FOR_REVIEW`; submission `5193fb0f-07b4-4eb6-9971-e01938e6d8da`.
- Approved and released manually on 2026-11-30.

## Submission record — 2026-11-30 (iOS 2.2.0)

### iOS 2.2.0 (67)

- Selected Xcode Cloud build 67, source `d74d5ea` (the push to `main` triggered the run).
- 2.2.0 lets New Window choose its directory (the current pane's, another pane's, home, or a typed path) with favorite directories per server (three without Reattach Pro), and adds a saved commands key to the direct input helper row (⌘⇧B on a hardware keyboard).
- Published daemon `v2.2.0`, which takes the directory for `POST /windows`. Older daemons ignore it and open the window in the current pane's directory. The review server now runs the 2.2.0 Linux musl artifact (previous binary kept as `/usr/local/bin/reattachd.2.1.1`); Cloudflare still answers 403 without credentials and the daemon 401 without a device token.
- Release notes from `fastlane/metadata`; screenshots inherited from 2.1.1. Review notes carried over from 2.1.1 with the 2.2.0 changes added, and the setup URL QR attached again.
- Release mode `MANUAL`. Submitted: state `WAITING_FOR_REVIEW`; submission `c3a8f199-b50d-4291-b246-e9cd4fbad2b3`.
- Approved and released manually on 2026-11-30.

## Daemon 2.2.1 — 2026-11-30

- Direct input arrow keys reached the pane as letters (Up as `n`, Down `o`, Left `p`, Right `q`). Released tmux versions (through 3.8, including the 3.6a on the developer Mac and the review server) keep `KEYC_SENT` on keys from `send-keys -K` that no binding consumes, so `input_key` writes `key & 0x7f`. Fixed upstream only on master (2026-11-21).
- 2.2.1 sends such keys to the pane with plain `send-keys -t`. Prefix keys, keys bound in the client's current key table, and keys while the pane is in a mode still use `-K`. Covered by an ignored integration test that starts an isolated tmux server.
- Published `v2.2.1` (Release workflow and Homebrew tap). The review server now runs the 2.2.1 Linux musl artifact (previous binary kept as `/usr/local/bin/reattachd.2.2.0`). The iOS 2.2.0 submission needs no change.

## Submission record — 2026-12-01 (iOS 3.0.0)

### iOS 3.0.0 (68, then 69)

- Published daemon `v3.0.0` first (Release workflow and Homebrew tap). The review server now runs the 3.0.0 Linux musl artifact (previous binary kept as `/usr/local/bin/reattachd.2.2.1`) and is paired with Reattach Anywhere as well as Cloudflare. reattachd keeps one setup token per data directory, so one reusable token serves both review QR codes; App Review allows one attachment, so the two codes are combined in one image labelled A (Anywhere) and B (Cloudflare).
- New screenshots, header image and text for 3.0 (`fastlane/screenshot_sources`, `fastlane/metadata`), uploaded with deliver and `fastlane/upload_creative_assets.rb 3.0.0 --replace`. deliver overwrites the review notes with `fastlane/metadata/review_information/notes.txt`, so the 3.0.0 notes were patched again afterwards.
- The first subscription cannot be submitted through the API (`FIRST_SUBSCRIPTION_MUST_BE_SUBMITTED_ON_VERSION`). In App Store Connect, add the subscription and its group for review, then the version, and submit them together.
- Build 68 was rejected under 2.1(b): the reviewer could not find the subscription. Build 69 (uploaded manually with `xcodebuild -exportArchive`) offers Subscribe or Restore on the Anywhere setup step and always shows the Reattach Anywhere section in App Settings. After switching the build, Update Review has to be pressed before Resubmit is enabled.
- Approved on 2026-12-02 with the subscription (¥300 / $1.99 a month, first month free, 175 territories). Released manually on 2026-12-02, and `main` pushed for the website.

## Submission record — 2026-12-03 (iOS 3.0.1)

### iOS 3.0.1 (71, then 74)

- Published daemon `v3.0.1` on 2026-12-03 (Release workflow and Homebrew tap). The review server keeps reattachd 3.0.0: the app reads the 3.0.1 permission notification keys and still shows 3.0.0's text.
- New header images for iPhone Duo and iPad and the 3.0.1 text (`fastlane/metadata`), uploaded to the 3.0.1 version. Review notes carried over from 3.0.0 with the 3.0.1 changes added, and the combined review QR attached again.
- Build 71 was submitted on 2026-12-03 (submission `2699a63d-929c-4b21-92b4-1691ebd9bd0b`) and withdrawn within the hour to add the Japanese text for the permission notification keys and the notification-tap fix. Builds 72 and 73 went to TestFlight only.
- Build 74 adds the notification-tap fix and the + button in the command list. Release notes set from `fastlane/metadata` through the API, build attached, and submitted with release mode `MANUAL` (submission `e910cd28-058e-46f6-8fdb-2014f30230b5`).
- Approved on 2026-12-04 and released manually the same day with `appStoreVersionReleaseRequests`, and `main` pushed for the website.
