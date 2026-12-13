# Command guide

## Agent plugins

After installing the CLI, add the plugin to your agent. Claude Code and Codex share one skill, `apple-apps`, which uses the same shell commands and macOS permissions.

**Claude Code**

```sh
claude plugin marketplace add rishirsv/apple-cli
claude plugin install apple-cli@apple-cli-tools
```

**Codex**

```sh
codex plugin marketplace add rishirsv/apple-cli
codex plugin add apple-cli@apple-cli-tools
```

In a new session, try “Find the notes that mention renewal date.”

## Reads

```sh
apple-cli contacts find "Alex Chen" --fields name,emails
apple-cli notes find "renewal date"
apple-cli notes count "renewal date" --folder-id "$folder_id"
apple-cli notes get "$note_id" --fields text
apple-cli reminders lists
apple-cli reminders find "invoice" --list-id "$list_id"
apple-cli reminders get "$reminder_id" --fields title,tags,section
apple-cli reminders subtasks "$reminder_id"
apple-cli photos count --type video --favorite
apple-cli photos find --from 2026-01-01 --before 2026-02-01 --limit 5
apple-cli photos thumbnail "$asset_id" --out preview.jpg
```

Use `apple-cli PROVIDER --help` to discover commands. Dates without times use the local time zone. A thumbnail request can use `--download` to allow PhotoKit to obtain the selected rendition from iCloud. Notes searches all accessible accounts and folders by default. Its results report how many notes were scanned and how many bodies were unreadable. Search matches note titles and plaintext. Note attachments are outside the search scope.

List responses contain `items` and optionally `nextCursor`. Repeat the original query and add `--cursor TOKEN` to continue. Default pages contain up to 20 rows and 4 KiB of JSON. A truncated row retains its ID for detail. For an oversized detail record, concatenate successive `fragment` strings and parse the resulting JSON. For a note requested with `--fields text`, concatenate successive `text` strings. A stale detail cursor requires a fresh lookup. IDs refer to this Mac’s provider. Results reflect the account data currently available on the Mac. Errors go to stderr with a nonzero exit status.

## Verification and Notes benchmark

```sh
swift test
scripts/bench-notes --self-test
scripts/bench-cli-tokens
scripts/bench-notes --cli ~/.local/bin/apple-cli --out /tmp/apple-cli-notes-benchmark.json
```

The live benchmark scans the readable library. It measures common, rare, missing, and folder-filtered phrases, with first-page, complete traversal, and count times. It records aggregate coverage and timings. Query strings, note IDs, and note contents stay out of the report. The default targets are 2 seconds to a first page and 10 seconds for a full scan. Pass `--first-page-target` and `--full-scan-target` to change them before measuring. A library too small to exercise the cases cannot settle the indexing decision.

The optional fixture token check uses uv to run tiktoken. The CLI itself has no Python or tokenizer dependency.

Notes currently uses direct reads. Use the benchmark on the target library to decide whether an index is warranted.

## Updating the installation

Run `./scripts/install` again after updating the source. Add `~/.local/bin` to PATH to use the shorter `apple-cli` command. Keep the local signing identity in `~/Library/Application Support/AppleCLI Signing` for future updates. To use an existing signing certificate from the first installation, pass `--identity NAME`.

## Single-record writes

Use an existing destination or an exact record ID. Every write requires an explicit `--confirm`. Successful writes return the affected ID. Commands can change data that syncs to other devices.

```sh
apple-cli reminders writable-lists
apple-cli reminders create --list-id "$list_id" --title "Return library book" --due 2027-02-18T16:30 --confirm
apple-cli reminders show "$reminder_id"
apple-cli reminders update "$reminder_id" --due 2027-02-19 --confirm
apple-cli reminders complete "$reminder_id" --confirm
apple-cli notes create --folder-id "$folder_id" --title "Reading list" --confirm
apple-cli contacts update "$contact_id" --organization "Example Press" --confirm
apple-cli photos update "$asset_id" --state favorite --confirm
```

For Reminders, use the EventKit list ID from `writable-lists` and save the reminder ID returned by `create`. Use `list-items --list-id ID` to look up existing reminders in that list. These commands require existing full Reminders permission. The numeric IDs from the local-store queries are separate. Date-only values set an all-day due date. Times use the Mac’s local time zone. Updating a reminder preserves omitted fields. Recurring reminders and read-only lists are excluded from edits.

Notes creates a titled note in an existing folder from `notes folders`. Contacts changes only the organization of one accessible card. Photos accepts `favorite` and `unfavorite` on editable assets. Each provider uses its existing macOS permission grant or native authorization dialog.
