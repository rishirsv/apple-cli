<img src="plugins/apple-cli/assets/icon.svg" alt="" width="88" height="88">

# Apple CLI

Read Photos, Notes, Reminders, and Contacts from a shell on macOS. Commands print one compact JSON response. Agents can search a whole Notes library for a phrase, inspect reminder subtasks, or shortlist photos before fetching thumbnails. Reads use the accounts already synced to your Mac.

```sh
apple-cli notes find "renewal date" --limit 3
```

## Install

Build with the macOS 27 SDK and Swift toolchain. The package declares macOS 14 as its minimum runtime. This build was exercised on macOS 27.2.1.

```sh
git clone https://github.com/rishirsv/apple-cli.git
cd apple-cli
./scripts/install
~/.local/bin/apple-cli --help
```

The installer builds the release executable, signs a per-user app bundle at `~/Applications/AppleCLI.app`, and links it into `~/.local/bin`. Add that directory to your shell or agent PATH if needed. Run the installer again after updating the source. Keep the local signing identity in `~/Library/Application Support/AppleCLI Signing` for future updates. To use an existing signing certificate from the first installation, pass `--identity NAME`.

Apple CLI owns the permission requests for all four providers. Use Privacy & Security to grant Apple CLI the data you want to read. Notes needs Automation access to Notes. Reminders needs Reminders access and Full Disk Access for the local store containing tags, sections, and subtask ordering. Each Reminders query opens one read-only SQLite transaction inside Apple CLI. There is no separate Reminders service to install. The integration is a port of the read capabilities from revision `074c9e63682f9225682c5ba3f4fed5870a8836bf`. [Upstream source](https://github.com/viticci/remctl/tree/074c9e63682f9225682c5ba3f4fed5870a8836bf) · [MIT notice](ThirdPartyNotices/Reminders.txt)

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
