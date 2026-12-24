# Journal iOS release

Journal targets iPhone with `TARGETED_DEVICE_FAMILY=1` and `UIDeviceFamily=[1]`.
Users can install Journal on iPad in compatibility mode.

## Supported path and limits

The TestFlight path uses the maintained [Apple build entry](../.agents/skills/journal-build/SKILL.md).
It produces a hash-verified device build receipt through the explicit experimental
host-restamp route. The receipt preserves `JournalCrossABIValidated=false`, the
source SHA, and the native configuration. An Xcode archive or Apple upload does
not prove full iOS cross-compilation, ABI correctness, runtime acceptance, or
testability.

The release command never edits a receipt to make stale inputs pass. A new source
revision requires a new verified receipt. The command may reuse cached native
objects only through the build entry's hash checks.

## Publish to TestFlight

Select a full Xcode installation with `xcode-select` or `DEVELOPER_DIR`.
The signing wrapper reads the Apple WWDR G3 intermediate from that Xcode
installation and verifies its SHA-256 fingerprint and trust chain locally.
The release process preserves the CA file and directory settings that Ruby's
OpenSSL uses for App Store Connect.

Run the release command from the repository root.

```sh
fastlane/release_testflight.sh
```

The command publishes the clean checkout at the current `origin/main` tip. It
fails if the checkout differs from the remote tip or contains tracked or
untracked changes.

The command performs these fixed steps in scripts:

1. Check the checkout, lock the release work root, and read App Store Connect.
2. Generate the next TestFlight build number and write run metadata.
3. Produce macOS native producer evidence and an iOS device receipt when no valid
   receipt exists for the exact source revision.
4. Prepare the external Xcode project from the receipt and the locked LUI package.
5. Configure manual signing for the app and share extension.
6. Resolve Swift packages and require the SwiftDraw `0.24.0` pin.
7. Archive a signed iPhoneOS Release build and validate both signed bundles.
8. Export `Journal.ipa` and verify the real IPA offline.
9. Recheck the source revision, build sequence, and IPA hash before upload.
10. Upload once, wait for Apple processing, assign only the internal Logseq Team
    group, and verify that assignment.
11. Keep the completed attempt as the no-op recovery state for the same source.

The command writes logs, the device receipt, the archive, the IPA,
`export/verification.json`, and `release-summary.json` outside the repository.
Its default work root is `~/Library/Caches/com.logseq.journal/testflight-release`.
Its default upload state directory is
`~/Library/Caches/com.logseq.journal/testflight-state`.

## Required credentials

Provide these secrets in the process environment:

- `JOURNAL_ASC_KEY_ID`
- `JOURNAL_ASC_ISSUER_ID`
- `JOURNAL_ASC_PRIVATE_KEY` as PEM content, or `JOURNAL_ASC_PRIVATE_KEY_BASE64`
- `JOURNAL_IOS_DISTRIBUTION_P12_BASE64`
- `JOURNAL_IOS_DISTRIBUTION_P12_PASSWORD`

A full build fetches the active App Store provisioning profiles for
`com.logseq.journal` and `com.logseq.journal.share` from App Store Connect on
every run. It does not use saved profile secrets. It imports the existing Apple
Distribution identity into a temporary keychain, verifies both profiles and the
identity, signs a local probe, and removes the temporary keychain and installed
profiles when the command exits. Upload recovery uses the App Store Connect
credentials without requiring the distribution certificate.

Never put passwords, private keys, or API keys in lane arguments, shell commands,
files in Git, or logs.

## Optional environment

| Variable | Default | Purpose |
| --- | --- | --- |
| `MAIN_WORKTREE` | this repository checkout | Clean checkout of the intended `origin/main` revision |
| `RELEASE_WORK_ROOT` | `~/Library/Caches/com.logseq.journal/testflight-release` | Reusable release work root |
| `RELEASE_STATE` | `~/Library/Caches/com.logseq.journal/testflight-state` | Durable upload attempt records |
| `WAIT_TIMEOUT` | `3600` | Apple processing wait in seconds |

Keep every work and state path outside the repository. Do not share a work root
between concurrent release commands. The command also takes a lock, so a second
process fails instead of interleaving artifacts.

## Rerun and recovery behavior

Rerun the same command after a failure or interruption. Do not invent a new
sequence of manual steps.

The rerun reads the existing run metadata and validates each real artifact before
reusing it. Missing receipt, project, package resolution, archive, export, and
verification outputs are rebuilt. Before any upload attempt exists, an invalid
artifact is moved under `invalid/` in the attempt directory and rebuilt.

After an upload attempt exists, recovery no longer depends on the device receipt,
archive, IPA, signing material, or original source checkout state. The command
never uploads that build again. It uses the recorded delivery or build UUID and
resumes processing and Logseq Team assignment. If the process stopped before
saving the receipt, the command queries App Store Connect for exactly one visible
receipt for the same version and build. It resumes that receipt. If no receipt
is visible, it stops because the transport result is uncertain.

If the same source already finished publishing, rerunning the command returns
that result without uploading another build. If `origin/main` advances after a
completed release, the command moves the old attempt under `completed/` and starts
a fresh release. Readable receipt links in archived evidence are rewritten to the
moved location; unreadable partial evidence is left untouched.

If `origin/main` or the TestFlight build sequence advances before any upload
attempt, the command moves the stale pre-upload attempt under `abandoned/` and
starts a fresh attempt in the same run. If an unfinished upload attempt exists,
the command does not abandon it.

For read-only status or a manual resume of an older attempt, use the existing
lanes:

```sh
bundle exec fastlane ios testflight_status \
  version:"$VERSION" build:"$BUILD" apple_id:"$APPLE_BUILD_ID"

bundle exec fastlane ios resume_testflight \
  version:"$VERSION" build:"$BUILD" apple_id:"$APPLE_BUILD_ID" \
  state:"$RELEASE_STATE" wait_timeout:3600
```

| Status | Meaning and next step |
| --- | --- |
| `awaiting_apple_receipt`, `awaiting_upload`, `processing` | The build is not installable yet. Rerun the same command later. |
| `compliance_pending` | App Store Connect reports missing export compliance or review in progress. Resolve that state, then rerun the command. |
| `ready_to_assign` | Apple reports a valid build. The command can assign Logseq Team. |
| `published_to_logseq_team` | Apple reports a valid build assigned to Logseq Team. |
| `upload_failed`, `processing_failed`, `failed_or_uncertain` | Inspect Apple and the attempt record before any new upload. |

## Build numbers and signing

TestFlight build numbers use `yyyymmddXXXX`. The first eight digits are the UTC
date. The last four digits are a sequence that continues across dates. The command
adds one to the latest sequence visible in App Store Connect, including legacy
dotted build numbers such as `1.5877.91`. It fails if no prior sequence is visible
or the four-digit suffix is exhausted.

Signing uses one Apple Distribution identity for `com.logseq.journal` and
`com.logseq.journal.share`. Both App Store profiles must grant
`group.com.logseq.journal`. The signed app and share extension must carry the
profile-granted App Group and keychain access group entitlements. Archive-time
verification checks those entitlements before export, so an unsigned archive
cannot reach upload.

## Fastlane lanes

The one-command driver is the supported release path. The lanes remain useful for
debugging individual verified artifacts:

- `ios prepare` creates the external project from a device receipt.
- `ios archive` configures signing, resolves packages, creates a signed archive,
  and validates it.
- `ios export` exports and verifies `Journal.ipa`.
- `ios verify` verifies an existing signed IPA offline.
- `ios publish` performs the automated upload and distribution state machine.
- `ios testflight_status` reads Apple state for one exact build.
- `ios resume_testflight` resumes a recorded automated publish.

The archive lane reads the signing profile paths and certificate fingerprint from
the temporary environment created by `fastlane/with_testflight_signing.rb` when
they are not passed as lane arguments. Keep signing commands inside that wrapper
for as long as they use its temporary paths.

## Upload and distribution rules

Stable identity is bundle ID `com.logseq.journal`, Developer Team `K378MFWK59`,
App Store Connect app `6824952205`, and account `dev@logseq.com`. Do not replace
the original Logseq app.

The automated publisher verifies the exact IPA offline. It uses the App Store
Connect API to reject a visible or active duplicate build, checks that no
non-target beta group automatically receives all builds, uploads with Pilot,
waits for processing, assigns only the internal Logseq Team group, and re-queries
that assignment. It never selects all groups, invites testers, enables external
testing, or publishes to the App Store.

The publisher checkpoints transporter success and Apple receipt data in the
attempt record before waiting for Apple processing. A recorded successful
transport blocks another upload even if the delivery UUID was temporarily
unavailable. Do not delete locks or attempt records, increment the build number,
or change state directories to escape an uncertain result.

The manual `ios upload` lane remains an upload-only fallback for a separately
authorized operator workflow. It does not wait, assign groups, or replace the
one-command path.

## Encryption declaration basis

`apple/Info.plist` carries `ITSAppUsesNonExemptEncryption=false`, matching the
team's original Logseq iOS declaration at
[3d41a46](https://github.com/logseq/logseq/blob/3d41a46bcd40b07c60856f76f4ea1ad89aad1db7/ios/App/App/Info.plist#L53).
The owner confirmed the same encryption implementation applies to Journal. This
configuration carries forward the existing team declaration. It is not a general
legal guarantee.

Apple defines `false` as either no encryption or only exempt encryption. See
[Apple's key semantics](https://developer.apple.com/documentation/bundleresources/information-property-list/itsappusesnonexemptencryption).
Graph and asset code uses AES-GCM through CryptoKit and RSA-OAEP through Security.
Swift implements PBKDF2 using CryptoKit HMAC-SHA256. OCaml TLS and Mirage-crypto
are also shipped. Reassess the declaration when encryption functionality,
dependencies, or intended distribution changes.

## Offline verification

Run the release tooling checks:

```sh
bundle exec ruby test/test_testflight_info.rb
bundle exec ruby test/test_testflight_signing.rb
bundle exec ruby test/test_testflight_recovery.rb
bundle exec ruby test/test_testflight_runner_recovery.rb
```

Run the build-tool test suite when changing the Apple build entry:

```sh
PYTHONDONTWRITEBYTECODE=1 python3 .agents/skills/journal-build/scripts/test_journal_build.py
```

Keep credentials, profiles, private certificates and keys, graphs, raw upload
logs, IPAs, archives, dSYMs, and local attempt evidence outside Git.
