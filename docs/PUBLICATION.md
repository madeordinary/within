# Publication policy

Publish what users and contributors need to understand, build, test, and safely use Within. Keep working context private by default.

## Public material

- Application source, focused tests, dependency patches, and reproducible build scripts.
- Required licenses, attribution, app metadata, approved brand assets, and reviewed screenshots rendered from synthetic app states.
- Concise usage, architecture, privacy, contribution, and validation documentation.
- User-visible changes and scoped verification results needed to review a change.

Working memory, agent setup, prompts, internal plans, research, raw reports, personal notes, machine details, recordings, credentials, and session history do not belong in the public repository or its attachments. Summarize an essential fact into the appropriate public document after reviewing it; do not copy a working document wholesale.

## Before every push

1. Stage specific intended paths. Read `git diff --cached`, including every new file, and review commit messages and author identity. Prefer a GitHub noreply email.
2. Run `python3 scripts/publication_policy.py --all-history`. It checks the Git index and every commit reachable from HEAD against an explicit path allowlist, regular-file modes, and a limited set of secret/personal-path patterns. Use a full checkout, not a shallow clone.
3. Run relevant tests. Describe what was actually observed and what remains unverified.
4. Review any issue, pull request, screenshot, or attachment separately. Automated repository checks cannot assess every kind of private context.

New public files require an intentional allowlist change in `scripts/publication_policy.py`. Do not broaden it to admit working directories. `.gitignore` reduces accidental staging; it does not protect already tracked files or erase history. The CI publication job repeats the checks after upload and is a backstop, not a pre-publication privacy boundary. Local checks and human review must happen first.

## Source archives and releases

After staging and reviewing the source tree, run:

```sh
python3 scripts/package-source.py --output build/Within-source.zip
```

The packager validates and archives Git-index objects, excluding untracked files and unstaged edits. It refuses disallowed tracked content. It does not read an entire checkout recursively. Run the history check separately before publishing. Build and inspect a fresh archive for each release; never reuse an unreviewed development bundle or add raw test output.

## Developer ID release candidates

From a clean checkout, run `./scripts/release.sh`. It runs the tests, signs a fresh app bundle with hardened runtime and a secure timestamp, and produces a signed `Within.dmg` under `build/release/v<version>-build<number>/`. If the keychain contains multiple Developer ID Application identities, set `WITHIN_SIGNING_IDENTITY` to the intended certificate fingerprint. The app and image must pass the Apple Developer ID and team requirement in `scripts/signing-requirement.txt`, with their respective identifiers. Build 17 used a self-signed certificate.

To submit that disk image to Apple with a team App Store Connect API key, pass its path and identifiers through local environment variables:

```sh
./scripts/release.sh --notarize --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER"
```

The command saves the submission ID, waits for acceptance, staples and validates the ticket, assesses both the DMG and its app with Gatekeeper, then writes `SHA256SUMS`. Rerun the same command to resume after an interruption. Keep signing keys and notarization receipts private. From build 20 the release assets are the final DMG, its checksum and its signed Sparkle feed (`appcast.xml`). The notarization step generates the feed after stapling. It verifies the release Mac’s Within update key against the public key embedded in Info.plist and signs both the final DMG and the feed. Keep the private key in the release owner’s Keychain under the Sparkle account `com.madeordinary.Within` and maintain an owner-controlled backup. Do not publish key material. Upload all three assets to the same draft release before making it public.

Before publishing, test the final browser-downloaded DMG on a clean Mac. Separately, replace build 17 in place with a synthetic note, optional history, and previously granted Microphone and Accessibility permissions. Record the prompts, confirm the saved items open, and dictate into an empty text field. Base upgrade instructions on those observations. Publish the verified release assets after approval.

Release notes are shown in the app's Settings → About. Write them for people using Within: what changed for them, in plain words, and how to update.

Publish essential release notes, checksums, required licenses, and honest validation limits. Keep internal work logs and raw measurements private. If restricted material is published, stop sharing it, rotate any exposed credentials, and assess history/cache cleanup; deleting a current file alone is insufficient.
