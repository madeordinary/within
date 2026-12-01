# Within, by Made Ordinary

<p align="center">
  <img src="https://raw.githubusercontent.com/madeordinary/within/main/docs/brand/within-logo.png" alt="Within app icon" width="144" height="144">
</p>

Native macOS dictation with on-device transcription and explicit control over recording, insertion, and copying.

**Engineering preview.** Build 17 uses Made Ordinary’s self-signed certificate. Build 18 introduces Developer ID signing for distribution outside the Mac App Store. Cross-app compatibility, accessibility, and supported-system validation are still pending; see [validation](docs/VALIDATION.md).

“Nothing crosses a boundary without your choice.”

- Recording starts only through an explicit shortcut or app action, including Record in a note.
- A separately downloaded Parakeet model transcribes locally.
- Direct insertion uses Accessibility and rechecks the original destination.
- Uncertain insertion keeps words available for review, explicit Copy, or Discard.
- No account, telemetry, or cloud transcription. Dictation history is off until you choose it, and then stays on this Mac for as long as you pick.
- Notes: type or talk into a page; words appear as you speak and are saved only on this Mac. Audio is never saved.
- Optional: mute your Mac's sound while you dictate (for example over YouTube or music); calls are never muted.

See [privacy and boundaries](docs/PRIVACY.md) before trying the preview.

## Download

Within needs a Mac with Apple silicon (M1 or later) and macOS 14 or later.

1. Download **[Within.dmg](https://github.com/madeordinary/within/releases/latest/download/Within.dmg)**. This link always gets the newest build. Every build is also listed under [Releases](https://github.com/madeordinary/within/releases).
2. Open the downloaded DMG and drag **Within** onto the **Applications** folder.

### Opening Within the first time

For build 18 or later, open Within from Applications. Choose **Open** if macOS asks you to confirm the downloaded app. Within requests Microphone when needed for recording and Accessibility for insertion into another app.

**Build 17 and earlier.** macOS can block the first open of these older builds. To open one you intentionally downloaded:

1. Double-click **Within** in Applications. macOS says **“Within” Not Opened** and offers **Move to Trash** or **Done**. Click **Done**.
2. Open **System Settings** and choose **Privacy & Security** in the sidebar.
3. Scroll down to **Security**. Next to the message that Within was blocked, click **Open Anyway**.
4. Confirm with **Open Anyway** and your Mac's password or Touch ID. Within opens.
5. Allow **Microphone** and **Accessibility** when Within asks.

Don't see **Open Anyway**? Double-click Within again, then go straight back to Privacy & Security; the button only shows for a while after a blocked open. On macOS 14 you can instead Control-click Within in Applications and choose **Open**.

To update later, see [Updates](#updates).

## Build and test

Use an Apple Silicon Mac and Xcode with Swift 6.2. The deployment target is macOS 14; this is not a claim that every supported OS/hardware combination has been validated.

```sh
git clone https://github.com/madeordinary/within.git
cd within
./scripts/test.sh
./scripts/build.sh
open build/Within.app
```

The scripts fetch a pinned FluidAudio source revision, apply the checked-in patch, and build locally. Dependency preparation requires network access. Builds are signed ad hoc unless the maintainer's self-signed "Within Signing" certificate is in the keychain; neither is an Apple-trusted distribution identity. Model weights are downloaded separately after choosing **Download local model** in the app.

Granting Microphone permission does not start recording. Practice and explicit Copy work without Accessibility permission; direct insertion requires it. Home and setup include a microphone selector. The default shortcut is Control–Shift–Space; choose **Change…** on Home, in setup or Settings to record another combination or a single left/right modifier, including Right Control. Modifier-only shortcuts require Accessibility for use in other apps. Shortcut editing never starts dictation. Compatibility paste is experimental and off by default.

## Using the app

Within uses one main window and appears in the Dock, Command-Tab switcher, and menu bar. First launch walks through setup in that window. On Home, expand **Try dictation** for a temporary practice field and sample phrase. Recording starts only when you choose **Start practice** or use the shortcut while the area is open and Within is active. For another app, focus its text field before using the shortcut.

Open Settings with **Command-comma** or the gear button, and Help from the toolbar or Help menu. Both use the same window; **Back** returns to the previous page. Closing the window leaves shortcuts and the menu bar available; click Within in the Dock to reopen it. Leaving an active practice session asks before canceling. Practice text survives navigation until you clear it or quit. Recovery words also survive Back or closing; choose **Review words** to return. **Quit Within** exits completely and asks before discarding active or pending dictation.

After building, you can copy `build/Within.app` into Applications for a stable launch location. Local ad-hoc rebuilds may require macOS to approve permissions again. Native Liquid Glass controls are used on macOS 26 and later, with standard controls on earlier systems; content supports light and dark appearance.

## Updates

Test builds are published as GitHub releases tagged `v<version>-build<number>`; they are engineering previews (builds 12–15 were marked pre-release). Choose **Check for Updates…** in the Within menu, or turn on the weekly check in setup or Settings → About. It is off unless you choose it. A check asks GitHub for this repository's release list and sends no dictation, notes or usage data. From build 20, choose **Install Update…** in Settings → About when a new release is available. Within opens the installer, verifies the signed download, and relaunches when you approve. If you currently use build 19 or earlier, install the first updater-enabled build manually. Quit Within, open its DMG, drag Within over your current copy, and reopen it. Your settings, history and notes stay. When upgrading from build 17 or earlier to a Developer ID build, macOS may ask for Microphone or Accessibility again.

Maintainers build a signed candidate with `./scripts/release.sh`. The separate notarization step submits its DMG to Apple, staples the ticket, verifies Gatekeeper acceptance and writes the final checksum. See the [publication workflow](docs/PUBLICATION.md).

## Contribute

Read [contributing](CONTRIBUTING.md), [architecture](docs/ARCHITECTURE.md), and the [publication policy](docs/PUBLICATION.md). Reports should use synthetic text and include only the details needed to reproduce the issue.

The application source is MIT licensed. Model weights and dependencies retain their own licenses; see [third-party notices](THIRD_PARTY_NOTICES.md).
