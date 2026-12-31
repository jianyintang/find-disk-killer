# FindDiskKiller Privacy Policy

Effective date: July 28, 2026

FindDiskKiller is designed to inspect activity on your Mac without sending that
activity anywhere. Monitoring and analysis happen locally on the device.

## Data Collection

FindDiskKiller does not collect, transmit, sell, or share personal data. It does
not contain advertising, analytics, telemetry, or third-party tracking SDKs.

The app may observe the following information locally to provide its features:

- process names, executable locations, process identifiers, and resource usage;
- disk, mounted-volume, CPU, and network counters exposed by macOS;
- file paths selected by you or observed during an active tracing session; and
- drive identity and health fields that macOS makes available.

This information is not uploaded. Live charts remain in bounded memory and are
cleared when you quit the app or choose **Clear Live Session Data**.

Disk highlights are computed locally from existing history. Operation counts by
direction and average operation sizes stay in memory. While Free space is
visible, the normal sampling cycle also checks available space and supported
APFS counters for local writable volumes. These live samples stay in a bounded
ten-minute buffer. Leaving the view stops the live checks.

Saving monitoring history is optional and disabled by default. When you enable
it, FindDiskKiller writes one local SQLite transaction per minute containing
aggregate system, device, and optional application activity. The history
database does not contain process identifiers, executable or file paths,
per-second samples, file-trace records, or disk serial numbers. Minute detail
is kept for no more than 24 hours and is rolled up into 15-minute and hourly
buckets for longer reports.

The same opt-in setting enables **Disks → Space Trends** while monitoring is
running, regardless of the visible page. Roughly every five minutes and after
mount or device changes, the app checks local writable volumes and the APFS
container inventory. It stores the display name, a locally keyed digest of the
container or volume identifier, scope, startup status, total and available
bytes, timestamps and a continuity marker in the same database. Raw UUIDs,
mount paths and the APFS inventory are excluded. This check reads no file
contents and performs no directory scans. Samples older than 30 calendar days
are summarized by hour and continuous segment, keeping first and last values,
minimum and maximum available space and sample count. Disabling application
detail leaves these capacity measurements enabled. Disabling monitoring
history stops new measurements. **Clear Saved History** removes them along
with the activity records and rotates the local identity key.

You can select a strict retention period of 7 days, 30 days, or one local
calendar year. Automatic database, WAL, and SHM budgets are 32 MB, 64 MB, and
128 MB respectively, with an absolute 160 MB limit. When space is constrained,
application detail may be compacted with a visible quality marker; the app does
not silently extend retention or upload data. You can pause saving or choose
**Clear Saved History** at any time. App preferences, such as language,
sampling interval, retention, and storage budget, remain in the app's local
preferences domain.

## Space Map

Space Map checks known storage locations and folders you choose. It uses file
metadata, local tool settings and, for supported agents, local session indexes.
The folder explorer runs on demand. It skips nested symbolic link targets and
other mounted filesystems. It does not add its results to source totals.

Selected folders are stored locally with their volume and directory identities.
Removing a folder from the selection leaves the files intact. Cached scan
results can include paths, file identities and sizes. The local comparison
history contains source totals, root paths, volume identifiers and timestamps.
Each source retains up to 2,400 samples. Recording a complete scan of that
source discards samples older than 32 days. These comparisons are independent
of the optional live monitoring history. The app does not upload this data.

### Deleted files still in use

When you select an application and start an inspection, FindDiskKiller asks macOS for open file metadata for that application's visible processes. It checks process start identifiers and file link counts, groups repeated handles by device and file identity, and displays available names, process IDs and sizes. This inspection reads no file contents and requests no elevated privileges. The results stay in memory for the inspection and are excluded from monitoring history and Space Map snapshots. Closing the inspector discards them.

### Local chat review

Antigravity labels may come from a local title, index preview or task summary.
The app does not request a generated title from an online service. Review
lists show which conversations are selected before any change is made.

For Antigravity, only the selected, independently stored local conversation
files move to Trash. Work products, shared indexes and cloud history stay in
place. For compatible Ollama desktop stores, confirming permanent deletion
removes the selected chats, messages and related database rows in one local
transaction. Separate images and model files remain. Neither operation counts
as immediate disk space recovery.

## Permissions and the Trace Component

Basic monitoring does not request administrator approval. When you explicitly
start a file, folder, volume, or physical-disk trace, FindDiskKiller may ask macOS to approve its signed
background trace component. That component runs with elevated privileges only
to supervise a bounded `/usr/bin/fs_usage` session. It accepts a fixed command
shape and duration, does not accept arbitrary shell commands, and does not
receive your selected path from the app.

You can stop an active trace at any time. You can also disable and unregister
the trace component in **FindDiskKiller > Settings > Data & Privacy**. macOS may
separately require approval in Login Items or Full Disk Access for protected
locations. FindDiskKiller cannot grant those permissions on your behalf.

## Disk Trace Reports

An explicit disk trace creates a private temporary SQLite database on this Mac.
It contains captured structured events, timestamps, process identities and
application associations, file paths, mount mappings, device-counter deltas,
and data-quality information. Raw command output is not retained in the report.
Each report is limited to 2 GiB, all session reports to 4 GiB; capture stops
when storage or transport pressure prevents reliable retention. Captures last
at most 60 minutes and are never automatically restarted.

Closing the report stops capture and retains the report for the current app
session. Unsaved reports are removed on normal exit; leftovers from abnormal
exits are removed on the next launch. Temporary directories use owner-only
permissions and are excluded from backups. These databases are separate from
optional aggregate monitoring history and may contain sensitive paths.

Only **Save Report** creates a persistent, reopenable .fdktrace package. A
save during capture is a consistent point-in-time snapshot and is not updated
by subsequent capture. Saved reports include full process names and paths.
PDF and CSV exports hide the username in home-directory paths by default;
users may explicitly choose full paths. CSV exports include every captured
event matching the filters, across all pages. Saved or exported files remain
where you choose until you remove them; they are not automatically uploaded.

## Network Access and Software Updates

When automatic update checks are enabled, the running app requests the signed
Sparkle appcast hosted by GitHub at most once every 24 hours. A manual check can
also be started from Settings or the app menu. The app does not silently
download or install an update; Sparkle shows the version and release notes and
waits for your choice.

Update requests do not contain process names, file paths, disk or device data,
monitoring history, an installation identifier, or a system profile. GitHub and
its content delivery providers will ordinarily receive the requesting IP
address, request time, and standard network headers needed to serve the file.
Their privacy terms apply to that request.

The official website and GitHub repository are opened only after you click a
link. FindDiskKiller does not prefetch these pages and does not add click
tracking or UTM parameters. Your default browser and the destination site's
privacy terms apply after the page opens.

The official Claude session cleanup feature runs Anthropic's Claude Agent SDK,
which requires a Node.js runtime. FindDiskKiller first reuses a compatible
Node.js installation already on your Mac. If none is found when you start a
cleanup, the app downloads the pinned official Node.js build for your
hardware architecture from nodejs.org once, verifies it against a checksum
embedded in the app, and stores it in the app's Application Support folder
for later cleanups. The download request carries no personal data, monitoring
data, or identifiers; nodejs.org and its content delivery providers will
ordinarily receive the requesting IP address, request time, and standard
network headers. Cleanup itself operates only on local files and sends
nothing to Anthropic or any other server.

## Data Security

The app uses macOS code signing, Hardened Runtime, XPC code-signing checks,
bounded in-memory buffers, and owner-only permissions for the optional history
database. No software can guarantee absolute security, but FindDiskKiller
intentionally minimizes persistence and does not operate a server that receives
monitoring data.

## Changes and Contact

Material changes to this policy will be published with the release that
introduces them. For privacy questions, open an issue in the
[FindDiskKiller repository](https://github.com/jianyintang/find-disk-killer/issues)
without including private file paths or other sensitive data.
