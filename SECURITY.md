# Security Policy

## Supported Versions

Security fixes are provided for the latest published FindDiskKiller release.
Users should update to the latest signed and notarized version before reporting
an issue that may already be resolved.

## Reporting a Vulnerability

Do not disclose a vulnerability or sensitive machine data in a public issue.
Use GitHub's private vulnerability reporting for this repository:

https://github.com/jianyintang/find-disk-killer/security/advisories/new

Include the affected version, macOS version, reproduction steps, impact, and a
minimal proof of concept. Do not include unrelated file paths, credentials,
disk serial numbers, or monitoring output.

## Privileged Component Boundary

FindDiskKiller's optional trace component is registered only after an explicit
user action. The XPC connection verifies the signing identity of both peers.
The component accepts bounded, structured requests and can only launch
`/usr/bin/fs_usage` with a fixed argument shape. It does not execute a shell or
accept an arbitrary executable, path, environment, or command line.

Debug acceptance builds can use a separate, temporary validation Mach service
without changing the installed application's registration. This mode is absent
from Release builds. It requires an explicit validation instance, a disposable
Debug bundle path, and an exact helper CDHash; the helper also pins the client
CDHash. The validation runner obtains normal macOS administrator authorization,
copies the helper into a root-owned private runtime directory, and never repairs
or replaces the production service. The validation helper exits when its client
exits or after two hours. Its runner removes the temporary job and runtime files.

## Optional Monitoring History

Saved monitoring history is disabled by default and remains local. When the
user enables it, aggregate data is stored under
`~/Library/Application Support/com.jianyintang.FindDiskKiller/History` in a
`0700` directory with `0600` database, WAL, and SHM files. The database excludes
PIDs, complete executable and file paths, trace records, disk serial numbers,
and per-second samples. Path-derived identities use an installation-specific
Keychain HMAC key rather than a reversible or unsalted path hash.

Diagnostic summaries must not include paths, application lists, resource
measurements, or device serial numbers. Clearing all saved history removes the
SQLite sidecar files and rotates the history identity key.

Release artifacts must be signed with the documented Developer ID identity,
notarized by Apple, stapled, and published with a SHA-256 checksum.

## Software Update Integrity

FindDiskKiller uses Sparkle 2 with a fixed HTTPS appcast hosted in GitHub
Releases. Every enclosure and the final appcast are signed with Ed25519, and
the public key is embedded in the signed app bundle. Sparkle verifies the feed,
download, Apple code signature, and expected application identity before
installation.

The Sparkle private key must remain in the developer's login Keychain. Keep one
encrypted offline export and never add the key to this repository, GitHub
Actions, a release draft, logs, or shell history. A release is blocked unless
the configured public key matches the Keychain private key. If the private key
is lost, existing installations cannot trust a replacement key without a
separately shipped transition release.

An update cannot begin while the privileged trace helper reports an active or
not-yet-confirmed `fs_usage` session. A stop acknowledgement is sent only after
the child process exits and its output pipe reaches EOF. Finishing a report
retains buffered tail records for the owning client until drained, with a
60-second idle expiry. Cancellation remains a separate discard operation.

## Disk Trace Report Storage

Disk reports use separate per-session SQLite WAL databases in a user-private
0700 temporary root, with 0600 database files and backup exclusion. A report
stores normalized structured evidence, not long-lived raw fs_usage lines.
Transport pressure stops production before releasing retained tail records;
any observed transport loss remains an explicit quality diagnostic.

Manual .fdktrace saves use SQLite backup snapshots and a versioned manifest.
Imported databases are copied to temporary storage, checked for integrity and
expected tables, and opened read-only with trusted schema disabled. Manifest
and database symlinks are rejected. CSV values are escaped and formula-leading
cells are neutralized. PDF/CSV exports redact home usernames by default.
Saved reports still contain sensitive system and process data and should be
shared only after review.
