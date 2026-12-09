# Persistent sign-in

Build 25 keeps a trusted device signed in until the user signs out, revokes that
device, or completes password recovery. There is no routine monthly sign-in.

The device stores a random, revocable device credential alongside its access
token in the existing secure session vault (Keychain on iOS/macOS). The server
stores only SHA-256 hashes of those secrets. The device credential has no fixed
expiry; it must be protected like a password. A stolen copy remains useful until
the device is revoked or the account password is reset.

Access tokens expire after seven days. On an authentication rejection, the app
uses its device credential to obtain a new access token, saves it securely, and
retries the operation once. Renewal invalidates the old access token. The device
credential remains stable so a lost response, app interruption, or failed secure
storage write can retry without losing sign-in. Network/TLS failures do not
erase the saved credential or queued edits.

## Manage devices

Open **Settings → Signed-in devices** to see device labels, sign-in dates, and
last connection times. Revoke a lost or retired device from another signed-in
device. Revocation removes both its access tokens and its renewal credential.
It stops server access; it does not remotely erase cached notes. Use **Sign out**
on the current device. Online sign-out also revokes its server credential even
when its access token has expired. Offline sign-out clears the local credential;
use another connected device to revoke that device's server entry if needed.

Password recovery revokes all devices for that account, preserving its identity,
notes, and sync history. A revoked device keeps its cached notebook and queued
edits and offers a sign-in form in Settings. Signing into the same account and
server reconnects that notebook. There is still no automatic recovery email.

## Upgrade

Update the server before installing build 25. The server migrates its database
from schema 1 to 2 without changing users, notes, sync operations, or valid older
sessions. Its installer takes a verified pre-update backup first. Older clients
retain their existing 30-day session lifetime until updated.

An updated client automatically upgrades a still-valid older sign-in during
its next successful sync, after saving the new device credential securely.
If the old sign-in has already expired, sign in once with the recovered password.
New sign-ins receive persistent credentials immediately. Server address,
certificate, application identity, and notebook locations stay the same.

Database restores must clear `sessions`, `trusted_devices`, and
`password_resets` before restarting, so restored backups cannot revive old access.
Schema 2 requires the updated server code; rollback requires the pre-update
database backup as well as the old code, with restored credentials cleared.

## Verification and installation — 9 December 2026

Static analysis passed, along with 132 Flutter tests and 28 server tests. Tests
cover a year of inactivity, renewal retries, failed secure storage writes,
concurrent sign-out and renewal, per-account device isolation, revocation races,
schema 1 upgrades, password recovery, and queued edits on revoked devices. The
real HTTP integration test also expires an access token, renews it, and revokes
a second device while preserving that device's queued edit.

The local Mac mini server was updated on port 8767 after a verified pre-update
backup. Schema 2 passed integrity checking; note record counts and revision
totals matched the backup. The existing certificate and configuration were kept.
The signed iPhone Release build 25 was installed over the existing app. Automatic
launch was blocked by the iPhone lock screen; unlock it and open QJotter normally.
