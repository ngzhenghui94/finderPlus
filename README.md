# FinderPlus

A native SwiftUI/AppKit file manager for macOS 15 or later. Inspired by the public [FileOctopus](https://www.fileoctopus.com/) feature descriptions and supplied layout reference; this is an independent implementation, not its source code or a branded copy.

## Build and run

Requires the Xcode command-line tools and Swift 6. No third-party packages or API keys are needed.

```sh
./build.sh
```

`./build.sh` builds, signs, verifies the signature, and runs `--self-check`; any failed check fails the build. The self-check runs from a temporary readable copy because macOS's Bonjour service must be able to read the app bundle, which a private home directory prevents; the copy and its Launch Services record are removed afterward. It produces an ad-hoc-signed local build, so macOS asks again for folder access after each ad-hoc rebuild. `dist/FinderPlus.zip` is a Developer ID–signed, notarized and stapled release build. A rebuilt app must be signed and notarized again before you distribute it.

## Browsing

- Icons, List, Columns and Gallery views in a native unified toolbar, local thumbnails, Quick Look, and Get Info with recursive folder size and sharing permissions.
- Group By Kind, Date Modified, Size or Tags (View menu or the toolbar's group button); Finder tag colours and a Tags column.
- Independent pane tabs, native window tabs, recursive horizontal/vertical splits (up to 16 panes), pane zoom, layout presets and saved multi-window workspaces.
- Back/forward history (mouse side buttons and trackpad swipes act on the pane under the pointer), breadcrumbs, Go to Folder, fuzzy Quick Open, command palette, type-to-select, hidden files, sorting and current-folder filtering.
- An open folder that is renamed or moved (or has a parent renamed) is followed to its new path, along with favorites and tabs under it; a folder that no longer exists falls back to its nearest existing parent. FinderPlus's own `.FinderPlus-…` undo storage is never listed.
- Folders dropped on the Dock icon or sent with **Open With → FinderPlus** open in the front pane.
- Favorites and sidebar groups, saved searches, mounted volumes, network locations, Finder/AirDrop handoffs, and a Shelf for gathering file references across folders.
- Finder, Explorer and Total Commander keyboard profiles; editable shortcuts with validated import/export.
- Create folders with the visible **New Folder** toolbar control, **Create New Folder…** in an empty folder, **File → New Folder…**, or the folder context menu. The dialog identifies the destination and uses an explicit **Create** action.
- Batch numbering follows the displayed sort/group order, with path order only for selected items outside that listing. Gallery thumbnails are loaded lazily; column sorting and disk information are cached rather than recomputed on each selection.

Common default shortcuts:

| Action | Shortcut |
| --- | --- |
| Icons / List / Columns / Gallery | Command-1 / 2 / 3 / 4 |
| Find | Command-F |
| Go to Folder | Command-Shift-G |
| Quick Open | Control-Command-P |
| Command palette | Control-Command-Shift-P |
| New native window tab | Command-T |
| New pane tab | Control-Option-Command-T |
| New folder | Command-Shift-N |
| Split pane | Control-Option-Command-arrow |
| Zoom pane | Shift-Command-Return |
| Copy / Paste | Command-C / Command-V |
| Move copied items here | Option-Command-V |
| Rename / Open (Finder profile) | Return / Command-Down |
| Quick Look | Space |
| Settings | Command-comma |

Context-menu copy/move targets the other pane relative to the clicked file, even when its pane was inactive. Search/filter edits clear the prior selection; Shift-arrow selection can expand and shrink repeatedly. Restoring a malformed saved session repairs missing or duplicate pane/tab identities and invalid layouts while retaining saved tabs.

Custom shortcuts support a literal plus key, such as `cmd++`, including JSON import.

## Local, inspectable search

Search the current folder and its descendants, or switch to explicitly approved roots. Add approved roots in **Settings → Search & Privacy**. The parser runs on-device; no prompts, file names or file contents are sent to an AI service. Query chips show the interpreted constraints; editing or removing a chip changes only its own occurrence in the query.

Examples:

- `screenshots last week`
- `videos larger than 1 GB`
- `downloaded from github`
- `pdfs created this month`
- `images in June 2026`
- `kind:pdf size:>10MB`
- `name:invoice NOT name:draft`
- `content:"project brief"`

Date filters use the local calendar. Size query units are binary (`1 GB` means 1,073,741,824 bytes); Finder-style displayed sizes can differ. A recorded download source must exist in the file's macOS `WhereFroms` metadata—FinderPlus cannot infer a missing origin. Natural-language search uses a defined local grammar, not unrestricted language-model reasoning. Unsupported input is retained as text or reported rather than secretly sent elsewhere.

Content search and Vision OCR are separate opt-ins and only run under approved roots. Plain words match names and, with content search on, text and PDF contents; OCR runs only for `content:` filters. Search skips symlink traversal, package contents, network-volume traversal and online-only cloud content. Metadata is cached in memory for ten seconds; application file operations invalidate the cache immediately. Cold searches scan the selected tree and are not guaranteed instant on very large folders.

Malformed Boolean groups fall back to literal-name matching with a warning rather than matching every file. Failed operators keep their following words as search terms. Pipes, devices and sockets are not opened for content search or previews. Changing approved roots or content/OCR permissions cancels active searches and clears their results; an unavailable remaining root cannot cause a removed approval to return after restart. Bookmark-save failures are shown in Settings.

Content limits bound resource use: text up to 8 MiB, PDFs up to 32 MiB and 200 text pages; OCR up to 32 MiB, images downsampled to 4096 pixels, and up to 20 PDF pages. Encrypted, unsupported, unreadable and skipped files are reported. Content/OCR results therefore are not a complete forensic inventory.

## File operations and recovery

Copy, move, duplicate, rename, previewed batch rename, create folder, new folder with selection, ZIP compression, Finder aliases, Trash/Put Back, and reviewed folder comparison/synchronization are supported. Internal multi-file drag/drop and standard file-URL drops use the same operation queue. The outgoing standard file-URL drag payload exposes the first selected item to other applications; use clipboard copy/paste for multi-item transfers to Finder.

**New Folder with Selection** is one transaction: folder creation and selected moves either complete together or roll back together, and one Undo/Redo covers the whole action. Failed or no-op operations preserve the existing Redo history.

The Operations window exposes whole-job progress with bytes copied, speed and time left, queued-job ordering, pause/resume, cancellation, undo/redo, failures with a plain-language next step and Retry, and interrupted-work recovery. Name conflicts show the existing and incoming versions side by side with the newer one marked; Keep Both is the default and Stop (Esc) cancels the operation. Moves within one disk are journaled renames: instant, and they need no extra space. Renames, same-disk moves and Trash record a metadata fingerprint (names, sizes, dates, file IDs, extended attributes) rather than reading file contents, so they also work on folders holding online-only cloud files. Copies, and moves between disks, are staged and verified before publishing; same-disk copies of files are APFS clones. Existing names are never silently overwritten. Undo checks that affected files still match the recorded state and refuses to overwrite later external edits.

Copy verification includes user extended attributes. macOS's system-owned `com.apple.provenance` and `com.apple.macl` are excluded from fingerprints because macOS assigns them to new files and to items moved into the Trash; FinderPlus does not remove or rewrite that security metadata.

Automatic Operations-window updates leave keyboard focus in the browser. An Undo or Redo refused before any file move leaves the files untouched and retires that action from history; partially completed Undo or Redo still requires recovery.

Undo can retain hidden `.FinderPlus-…` staging/backup folders beside affected files (replaced items, and originals of moves from disks without a Trash, such as network shares). Do not manually remove or move that storage. Moving a folder containing active retained storage is refused. Moves within one disk are renames. Moves between disks put the verified original in the Trash: empty the Trash to reclaim the space; Undo and Put Back restore it while it is there. **File Operations → Clear File Operation History…** explicitly reviews and trashes owned retained storage, then removes the corresponding undo history; it never empties system Trash. Keep an independent backup: the journal is not a backup service, and external changes can prevent recovery.

Empty staging folders are removed after an action, including owned empty folders left by earlier builds. Undo recreates staging when needed; nonempty backups remain protected. Completed records without retained data are eligible for the existing 500-record history limit. Copy verification compares the source after copying with the staged copy, avoiding an extra full read before copying.

Keep this build or a newer one when using its Undo history: older builds cannot recreate staging folders released by this version.

Folder comparison hashes file contents recursively. Synchronization copies only reviewed selections, replacing reviewed destination files (Undo restores them); it does not propagate deletions. Symlinks, type conflicts, equal-date content conflicts and changes since review require manual resolution. Case-only renames and cyclic batch renames are refused instead of risking data loss. Put Back applies to Trash actions tracked by FinderPlus, not arbitrary untracked Finder Trash entries.

Queued synchronization retains the original reviewed content hashes and checks them again when executing. Changes between review and enqueue, redirected parent paths outside the compared roots, newly occupied destinations (including dangling symlinks), and added children in a reviewed empty folder require another comparison.

Get Info checks fresh file identity and displayed metadata before saving. Replaced files, replacement symlinks, and externally changed metadata require Refresh; failed refreshes disable editing and Save. Metadata writes are not atomic, so an error during the setters can leave earlier attributes changed.

## Send to Nearby Mac

Nearby Share is off by default; turn it on in **Settings → General** on both Macs. On the receiving Mac, display its pairing key in Settings and share it privately with the sender. Select files and choose **File → Send to Nearby Mac…**, select the receiver, and enter its key. The receiver must still accept each request. Accepted files are saved to Downloads without overwriting existing names, with the macOS quarantine flag set. Folders must be compressed first. Bonjour names are discovery labels, not verified identities; possession of the receiver's pairing key authenticates the connection.

This build uses **Nearby Share protocol 3: update both Macs**. Older peers are not discovered, and there is no plaintext fallback. Transfers use the operating system's TLS 1.2 PSK implementation with AES-128-GCM-SHA256 and a random 256-bit key held only for the enabled session. Turning sharing off discards it; enabling sharing again or restarting creates a new key. Apple Network's PSK mode does not support TLS 1.3. This mode has **no forward secrecy**: disclosure of a session key could decrypt recorded traffic from that session. Do not publish the pairing key or send it over an untrusted channel.

Incoming batches stay in hidden staging until every file arrives and the sender confirms completion. Source identity, size and modification checks, filename-collision protection, quarantine, and interrupted-transfer cleanup remain in place. Turning Nearby Share off cancels pending transfers and discovery. A lost final acknowledgement does not turn already-saved files into a receiver-side failure.

Incoming sender names and filename previews are bounded and stripped of line breaks/control characters. **Decline and Turn Off** rejects the request and disables sharing. Incoming connections are capped at eight; unauthenticated or incomplete offers have a short deadline, but time spent answering the consent dialog does not. Further connections are refused while a prompt is open, and invalid offers do not open error dialogs before acceptance.

After upgrading from protocol 2, macOS can keep using the old Bonjour service list for an app already installed at the same path until mDNSResponder refreshes (a restart is the simplest way). Until then, enabling Nearby Share fails with a `NoAuth` Bonjour error and no listener opens.

## Cloud folders and privacy

FinderPlus discovers iCloud Drive and local `~/Library/CloudStorage` providers. Your provider's own macOS application handles authentication and synchronization; FinderPlus stores no account credentials. iCloud uses public macOS download/eviction APIs. Other providers support explicit coordinated file downloads; provider-specific status, folder hydration, eviction and web actions may require **Show in Finder**. Search and previews do not intentionally hydrate online-only files. Moving or trashing cloud files warns that the change can synchronize to other devices.

The app follows macOS filesystem permissions. It does not grant itself Full Disk Access or bypass protected folders. Search scope approval is an application privacy boundary, not an App Sandbox entitlement. Local preferences store paths/bookmarks, layouts and saved searches; the operation journal (`operations.json` plus an append-only `operations.log` folded into it after each operation) stores paths and recovery metadata in the user's Application Support directory. There is no telemetry or analytics SDK.

## Checks and implementation boundaries

`--self-check` uses disposable temporary fixtures for search parsing and real extraction, scope/cancellation/cache behavior, recursive pane/session invariants, SHA-256 comparison and stale-review rejection, batch rename validation, and file-operation conflict/undo/recovery paths. It does not operate on the user's real documents or empty Trash. Direct command-line startup is explicit, progress is unbuffered, and an asynchronous stall fails the run after three minutes rather than silently hanging the build.

The current regression checks cover empty-storage cleanup and legacy migration, fresh-storage Undo/Redo, refused versus partial Undo and Redo, atomic no-overwrite renames with swapped or symlinked parents, history pruning, exact search-chip edits, selection ordering, column-cache invalidation, bounded share names, and TLS-authenticated sharing (negotiated version and cipher, wrong/missing/plaintext keys, incomplete headers, consent longer than the header deadline, eight-connection cap, and key rotation). The installed build was smoke-checked for chip removal/editing, name/date numbering previews, Gallery/Columns, copy and New Folder followed by parent rename, browser focus after automatic Operations updates, refused Undo and refused Redo each followed by successful creation, and Redo leaving a blocking file untouched. An independent OpenSSL client verified wrong-key rejection, header expiry, TLS 1.2 PSK-AES128-GCM negotiation, and **Decline and Turn Off** against a fresh copy of the build; no payload was sent.

Verified on this Apple Silicon Mac running macOS 27: release build, code-signature verification and the full self-check passed. Native UI checks covered the three example natural-language queries, all four views, pane tabs, repeated Gallery split/collapse, native text editing, auxiliary-window closing, comparison of missing versus identical files, settings, and an actual file copy followed by Undo. Copied bytes and the final on-disk state were checked separately. All smoke fixtures were disposable.

Folder-creation checks also exercised the toolbar, empty-folder action, File menu, keyboard shortcut, all four views, targeting an inactive split pane, and Undo. Eight temporary directories were checked on disk. Automated right-click-menu verification was inconclusive; foreground approval was not received. Regression checks reject occupied names and path traversal without replacing existing files.

The audit regression suite additionally covers failed Back/Forward navigation, deterministic sorting of equal-name search results, tab-history preservation when moving panes, malformed queries, special-file read rejection, privacy revocation and bookmark failures, atomic folder grouping, Redo preservation, stale queued synchronization, and interrupted loopback transfers. The release build and full self-check passed, including a real cross-disk move using a disposable RAM disk and loopback transfer quarantine/no-overwrite checks.

The audited build was installed in `/Applications` and checked through its native UI: malformed search returned no unrelated file, New Folder with Selection completed as one job and one Undo restored the original bytes while removing its folder, and moving an inactive tab selected the correct tab and preserved Back/Forward history. Back/Forward failures leave history intact, and size/kind/date sorting uses paths to break equal-name ties.

A second audit reproduced wrong-pane context-menu copies, stuck Shift-arrow selection, hidden selections after search/filter edits, malformed saved-session invariants, stale Get Info writes, literal-plus shortcut rejection, changed-source transfer success, and maximum-length filename collision failures against the previous build. The updated release build and full self-check passed, including metadata/tag/lock checks, protocol-version rejection, source changes and incomplete-transfer cleanup. Installed-app UI checks verified the corrected copy destination and bytes, expanding/shrinking selection, cleared search selection, replacement-symlink rejection with unchanged target timestamps, disabled Save after failed Refresh, and successful literal-plus shortcut import for review.

Non-Trash journaled moves hold verified parent-directory file descriptors and use an atomic no-overwrite rename. A competing destination cannot be overwritten, and replacing the parent path cannot redirect that rename. Native macOS Trash remains path-based to preserve Trash/Put Back behavior. A different process can still replace the source filename or modify file contents between validation and the filesystem call; the OS does not provide an atomic compare-and-rename by expected file identity. Multi-Mac sharing, live cloud providers, forced process termination during transfer, and every supported macOS release require separate testing.

The interface uses the system appearance and native controls. It is not pixel-identical to the reference. Split arrangements and tabs persist; custom divider ratios and native window-tab group membership do not. Provider account behavior, removable-device failures, production-scale performance, live system Trash restoration and every supported macOS version require separate environment-specific testing before relying on the app for irreplaceable files.
