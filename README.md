# Within, by Made Ordinary

<p align="center">
  <img src="https://raw.githubusercontent.com/madeordinary/within/main/docs/brand/within-logo.png" alt="Within app icon" width="144" height="144">
</p>

<p align="center">
  Private English dictation for the Mac. Hold your shortcut, speak, and the words appear in the text field you were using.<br>
  Transcription runs on your Mac. No account, no cloud transcription; after the one-time model download you can dictate offline.
</p>

<p align="center">
  <a href="https://github.com/madeordinary/within/releases/latest/download/Within.dmg"><strong>Download Within.dmg</strong></a>
  · Apple silicon · macOS 14 or later · Free and open source
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/within-dictation-dark.png">
    <img src="docs/images/within-dictation-light.png" alt="Within's Home page in paper and cobalt: a sidebar with Home, History, Notes, Settings and Help; a one-line summary of the shortcut, microphone and cleanup; the latest dictation with where it went and a Copy button; its original transcription; and today's most recent dictations with copy and delete buttons." width="720">
  </picture>
  <br><sub>Home after a cleaned-up dictation, with optional seven-day history turned on.</sub>
</p>

**Engineering preview.** Release downloads from build 18 on are signed with Developer ID and notarized by Apple. Build 20 adds in-app update installation. Testing across apps, accessibility, and older Macs and macOS versions is still in progress; see [validation](docs/VALIDATION.md).

## What it does

- **Dictation.** Click into a supported editable field in another app and use your shortcut. Within transcribes your speech with a local Parakeet model and replaces the field's selection with the words. If focus moves away or insertion is uncertain, Within keeps the words for review: return and insert them when focus moved, or copy or discard them.
- **Personal Dictionary.** Teach Within preferred spellings for names, acronyms, and technical terms in **Settings → Dictionary** (or via **Fix a word…** on Home). Replacements run locally after transcription with original-transcription recovery intact.
- **Clean up my words, if you want it.** Off until you turn it on in Settings → General. It removes "um" and "uh", stuttered words ("I I think") and words you clearly take back ("a table for 2, actually 3 people", a sentence followed by "Scratch that,"), on your Mac by fixed rules, with no AI model. It only deletes; it never rewrites or adds words, and leaves a sentence alone when a correction isn't clear. The original transcription stays available: **Copy original transcription** on Home for 5 minutes after inserting, or **Use original transcription** on the review page and in Practice.
- **Notes.** Type or talk into a page. Spoken words appear in batches, often several seconds behind your speech. Within saves notes as files on this Mac, where Time Machine can back them up. It never writes audio files.
- **History, if you want it.** Off until you choose it in setup, on Home or the History page, or in Settings. Then you pick how long dictations are kept: 24 hours, 7 days, 30 days or until you delete them. History stays on this Mac and out of Time Machine backups.
- **Quiet media, if you want it.** Mutes your Mac's sound while you dictate, for example over music or a video. Within skips muting when it detects a call using the microphone as dictation starts.

## Privacy

“Nothing crosses a boundary without your choice.”

- Recording starts only when you use your shortcut or choose an action such as **Start practice** or **Record** in a note. Granting Microphone permission does not start recording.
- The speech model (about 630 MB) downloads from Hugging Face only when you choose **Download local model**. Transcription then runs locally.
- No account, telemetry or cloud transcription.
- Within types directly into standard Mac apps and Claude's message box. **Paste when Within can't type directly** is on by default for Chrome/Electron apps and fields that don't accept direct typing (and restores your previous clipboard); you can turn it off in Settings → Privacy. **Copy** uses the clipboard only when you choose it.
- Automatic update checks are off until you turn them on. A check asks GitHub for this repository's release list and sends no dictation, notes or usage data. **Install Update…** downloads the signed update feed and disk image from GitHub.

Read [privacy and boundaries](docs/PRIVACY.md) before trying the preview.

## Install

1. Download **[Within.dmg](https://github.com/madeordinary/within/releases/latest/download/Within.dmg)**. This link always gets the newest build; every build is listed under [Releases](https://github.com/madeordinary/within/releases).
2. Open the DMG and drag **Within** onto the **Applications** folder.
3. Open Within from Applications and choose **Open** if macOS asks you to confirm. Setup walks through your microphone, the local speech model, your shortcut and your history and update choices.

Within asks for Microphone access to record and Accessibility access to insert words into other apps. Practice and **Copy** work without Accessibility.

<details>
<summary>Opening build 17 or earlier</summary>

Builds 17 and earlier are not notarized, so macOS may block their first open. To open one you intentionally downloaded:

1. Double-click **Within** in Applications. macOS says **“Within” Not Opened** and offers **Move to Trash** or **Done**. Click **Done**.
2. Open **System Settings** and choose **Privacy & Security** in the sidebar.
3. Scroll down to **Security**. Next to the message that Within was blocked, click **Open Anyway**.
4. Confirm with **Open Anyway** and your Mac's password or Touch ID. Within opens.
5. Allow **Microphone** and **Accessibility** when Within asks.

Don't see **Open Anyway**? Double-click Within again, then go straight back to Privacy & Security; the button only shows for a while after a blocked open. On macOS 14 you can instead Control-click Within in Applications and choose **Open**.

</details>

## Using Within

Within's window has a sidebar with **Home**, **History**, **Notes**, **Settings** and **Help**. **Home** shows what needs you: words waiting for review, your latest dictation (kept in memory for 5 minutes, with **Copy** and **Fix a word…**) and today's last few dictations. **History** has its own page with search and filters for inserted, pasted, copied and kept-for-review dictations, by app; it explains how to turn History on when it's off. **Settings** is a page in the same window, also opened with **Command-comma**; its sections (General, Audio, Dictionary, History, Privacy, Model, About) are tabs along the top. Within also appears in the Dock, the Command-Tab switcher and the menu bar.

- **Dictate into another app.** Click into a text field, then hold Control–Shift–Space (the default), speak and release. A small draggable recording pill (top of screen by default, or bottom/custom in Settings → General) shows while you speak, then briefly says what happened: inserted, pasted, waiting for review, or no speech heard. It doesn't take focus from the app you're typing in. **Escape** cancels the dictation and discards it. A dictation can last up to five minutes.
- **Choose how the shortcut works.** Choose **Change…** in setup or in Settings → General to record another combination (including Option–Space and F13–F19) or a single key: Left or Right Control, Right Option or Right Command. Left and right are separate keys. If a key does nothing, hold it for a moment: when another app, such as another dictation app, takes the key first, the recorder says so. **Hold to talk** records while you hold the shortcut. **Press to start / stop** starts with one press and finishes with the next. **Tap or hold** lets you tap to dictate hands-free or hold while speaking. Single keys need Accessibility access to work in other apps.
- **Practice first.** At the bottom of Home, expand **Try dictation here** for a temporary practice field. Practice text stays until you clear it or quit.
- **If words don't arrive.** When insertion fails, Within keeps the words without opening its window: the pill says **Not inserted · click to review** for a few seconds, or **Check the field · click to review** when the words may have arrived, and Home shows them at the top until you deal with them. If focus moved before the words were inserted, choose **Insert into …** on Home or **Return to … and Insert** on the review page. If the app may already have received them, check the field first to avoid duplicate text, then choose **Copy** or **Discard…**. To put your newest dictation into another field, click into it and choose **Insert Last Dictation** in the menu bar, or turn on its ⌃⌘V shortcut in Settings → General. It types the words, and uses the clipboard only where a dictation would paste. If words are waiting for review, it uses those; otherwise Within keeps your newest dictation for 5 minutes for this.
- **Close or quit.** Closing the window keeps your shortcut and the menu bar item working. **Quit Within** exits and asks before discarding an active or pending dictation.

**Paste when Within can't type directly**, in Settings → Privacy, is on unless you turn it off. Within types straight into standard Mac apps and Claude's message box. Elsewhere it pastes your words instead, and puts back what you had copied, in apps built on Chrome's engine (such as ChatGPT, Slack, VS Code and Chrome), in fields that don't accept typing, and where it can't find a text field, rather than keeping them for review. The pill says **Pasted** when Within couldn't see the words arrive.

## Updates

Choose **Check for Updates…** in the Within menu or **Check for Updates** in **Settings → About**, or turn on the weekly check. The link above always points to the release GitHub marks as latest. From build 20, choose **Install Update…** in Settings → About when a new release is available. Within downloads the signed update, verifies it and relaunches when you approve.

Using build 19 or earlier? Install build 20 or later once by hand. Quit Within, open the new DMG and drag Within over your current copy. Your settings, history and notes are stored separately and should stay. When upgrading from build 17 or earlier, macOS may ask for Microphone or Accessibility access again.

## Build from source

Use an Apple silicon Mac and Xcode with Swift 6.2. The deployment target is macOS 14. That is a build target, not a claim that every supported OS and hardware combination has been tested.

```sh
git clone https://github.com/madeordinary/within.git
cd within
./scripts/test.sh
./scripts/build.sh
open build/Within.app
```

The scripts fetch a pinned FluidAudio source revision and apply the checked-in patch; Swift Package Manager also downloads the pinned Sparkle framework. Preparing dependencies needs network access. Local builds are signed ad hoc, or with the maintainer's self-signed "Within Signing" certificate when it is in the keychain. Neither is an Apple-trusted distribution identity, so macOS may ask you to approve permissions again after a rebuild. Download the model in the app with **Download local model**.

Maintainers build a signed release candidate with `./scripts/release.sh`. A separate notarization step submits its DMG to Apple, staples the ticket, checks Gatekeeper and writes the final checksum. See the [publication workflow](docs/PUBLICATION.md).

## Contribute

Read [contributing](CONTRIBUTING.md), [architecture](docs/ARCHITECTURE.md) and the [publication policy](docs/PUBLICATION.md). Reports should use synthetic text and include only the details needed to reproduce the issue.

The application source is MIT licensed. Model weights and dependencies keep their own licenses; see [third-party notices](THIRD_PARTY_NOTICES.md).
