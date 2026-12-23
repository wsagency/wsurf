# Private CloudKit transfer for 0.2.9

This is a one-time operator tool for linked Macs with matching Development data. It is not part of the app bundle. The app binds a clean directory to its signed CloudKit environment. An existing unmarked sync directory, broken marker or different signature pauses Sync until its provenance is established. Do not remove checkpoints to bypass the pause.

The transfer supports the three shared categories, fetched website/provider channels and one previously enrolled legacy vault in a named profile. It refuses an account change, a different user record ID, a removal in progress, an unsupported vault layout, pending sends, conflicting server data or an unreadable record. Other Devices, presence, instance replacements and vault assets are outside this transfer. An asset, manifest parent or outstanding attachment check stops it. Preserve all vault files in the local encrypted backups. A zero asset receipt count alone does not establish that the account has no assets.

## Build and verification

Run the offline checks through `Tools/ci-local.sh` under the shared Pro lock. They compile the helper, check fresh record construction and exercise synthetic checkpoints in temporary storage. Signing is a separate step on validated merged main. Run it in the same locked build environment with a new private build output directory.

```sh
python3 -I -B Tools/CloudKitMigration/build.py sign \
    "$DEV_PROFILE" "$DEV_IDENTITY" "$DIST_PROFILE" "$DIST_IDENTITY" "$OUTPUT"
```

Use the WSurf host profiles and signing identity selectors. Only the two helper bundles and the operator script go into the output directory. Verify their hashes on each endpoint. Keep it private and remove the helpers after the transfer. Neither helper requests access to the credential keychain group. Each process rechecks the signed environment and current user, reads the private database and handles payloads in local pipes. It refuses regular files for these pipes. Do not redirect data, copy a profile between Macs or add server diagnostics to logs.

## Two-Mac procedure

1. Confirm the selected account and sharing choices on both Macs. Save the original signed app. Quit WSurf normally, keep it closed and verify the session lock is available. Preserve and test a separate encrypted recovery image on each Mac, covering the whole local WSurf support directory, SQLite sidecars, vault files, preferences and sync state. Verify the mounted copy against the original. Keep the key and unlock methods on that Mac. Do not clear the original account, Keychain, cookies or Development database.
2. Use one fresh random UUID as `NONCE`. In each verified tool directory run `python3 -I -B migration.py plan --nonce "$NONCE"`. A running-app plan is provisional. Compare the final plans with both apps closed. Their snapshot values must match. This compares the account, selected zones, payloads and record IDs. Keep this value as `APPROVED`. Review the counts and local exceptions separately. The plan excludes closed shared rows and ephemeral device reports. If a local window still maps a live tab to a closed row, the transfer adds its last version to the local review queue. It does not publish or reopen that tab. The Development helper checks retirement notices for the associated profiles on every source read, including the final read before binding. An encrypted vault Item remains opaque, including any encrypted deletion history. Preserve divergent tab versions and review queues locally.
3. Only after verifying both backups and plans, run `python3 -I -B migration.py copy --nonce "$NONCE" --approved "$APPROVED" --backup-verified` on **one** Mac. The target refuses any different record, conditionally creates missing records and reads the zones back. After an interruption recheck both plans. Resume the same approved snapshot only. Never erase the destination to retry.
4. Run the same command with `verify` on **each** Mac. Check the snapshot and total counts. Install the verified Production app on both without launching. Run the same command with `bind` on each. It takes the existing session lock, rechecks both servers and the local state, discards the old engine cursor, replaces CKRecord metadata, keeps local links and conflicts and writes the Production marker last. The local commit spans several files. A failure before that marker must leave WSurf closed for inspection.
5. Check every local session, vault and attachment against the recovery inventory. Verify both Macs after relaunch and restart, including bidirectional propagation of a disposable tab, before joining additional devices. Retain the recovery images and Development data. Never choose a conflict winner, publish a new profile or reset a vault to resolve a transfer error.

Before binding, a partial cloud copy can be left alone while the old installation remains available. If binding is interrupted, keep both apps closed, restore the matching pre-transfer local files and Development app together, and verify before relaunch. After new Production edits, preserve and reconcile those edits before considering a rollback.
