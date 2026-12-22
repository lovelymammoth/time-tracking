# Time Tracker

A simple macOS menu bar app for tracking time per client and project — stopwatch or manual entry, with per-client Excel (.xlsx) and PDF export.

Built with SwiftUI (`MenuBarExtra`), no third-party dependencies. Runs entirely in the background with no Dock icon.

## Features

- Menu bar stopwatch: pick a client/project, start/stop a live timer
- Manual time entry (date, hours/minutes, notes)
- Edit or delete any logged entry after the fact
- Manage clients and their projects
- Time Log tab: filter by client and date range, see totals
- Export a client's time log as native `.xlsx` or PDF
- Choose local storage or a folder synced by iCloud Drive, Google Drive, Dropbox, or another file-sync service
- MCP server, so Claude and other AI assistants can log time, run the timer, and answer questions about your hours
- Local data is stored at `~/Library/Application Support/TimeTracker/data.json`

## Cloud-synced database

Open the main window and select the **Storage** tab. Choose a folder under iCloud Drive, Google Drive, or another desktop sync provider. Time Tracker copies the current database to `TimeTracker-data.json` in that folder and remembers the location across launches.

If the selected folder already contains a Time Tracker database, the app lets you either open the existing database or replace it with the data currently open in the app. Returning to local storage copies the current data back to this Mac and leaves the cloud copy intact.

Allow syncing to finish before opening the app on another Mac. Do not edit the same database from two Macs at once, since the cloud provider can create conflicted copies.

## MCP server

The app includes a [Model Context Protocol](https://modelcontextprotocol.io) server. MCP clients start it themselves by running the app's executable with `--mcp`; it talks over stdin/stdout, opens no network port, and works whether or not the menu bar app is running.

The **MCP** tab in the main window has these setup instructions ready to copy, with the right path for your copy of the app.

**Claude Code**

```bash
claude mcp add --scope user time-tracker -- "/Applications/Time Tracker.app/Contents/MacOS/Time Tracker" --mcp
```

**Claude Desktop** and other clients that use a JSON config (for Claude Desktop, `~/Library/Application Support/Claude/claude_desktop_config.json`):

```json
{
  "mcpServers": {
    "time-tracker": {
      "command": "/Applications/Time Tracker.app/Contents/MacOS/Time Tracker",
      "args": ["--mcp"]
    }
  }
}
```

| Tool | What it does |
| --- | --- |
| `timetracker_list_projects` | List clients and their projects |
| `timetracker_add_client`, `timetracker_add_project` | Create a client or project |
| `timetracker_list_entries` | List entries by client, project, dates, or notes text |
| `timetracker_summarize` | Total time by client, project, day, or month |
| `timetracker_add_entry`, `timetracker_update_entry`, `timetracker_delete_entry` | Log, change, or delete an entry |
| `timetracker_get_timer`, `timetracker_start_timer`, `timetracker_pause_timer`, `timetracker_resume_timer`, `timetracker_stop_timer` | Control the stopwatch |

Deleting a client or project also deletes its entries, so that is only possible in the app.

The server uses the storage location selected in the app, and the two pick up each other's changes. After updating from a version without MCP support, quit and reopen the app before connecting a client: an older running copy would overwrite the server's changes. If your database is in a cloud-synced folder, macOS may ask you to let the MCP client access that folder.

## Requirements

- macOS 13 (Ventura) or later
- Xcode Command Line Tools / Swift 5.9+ toolchain (only needed to build from source)

## Download

Grab the latest built app from the [Releases](../../releases) page, unzip, and drag `Time Tracker.app` into `/Applications`.

Since the app is signed ad-hoc (not notarized by Apple), the first time you open it macOS Gatekeeper will refuse to launch it normally. To open it:

1. Right-click (or Control-click) `Time Tracker.app` → **Open** → **Open** again in the dialog, **or**
2. Go to **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to the Time Tracker warning.

You only need to do this once.

## Building from source

```bash
git clone https://github.com/lovelymammoth/time-tracking.git
cd time-tracking
./build.sh
```

This runs `swift build -c release`, assembles `dist/Time Tracker.app` (with icon and `Info.plist`), and ad-hoc code-signs it.

Install it by copying to `/Applications`:

```bash
cp -R "dist/Time Tracker.app" /Applications/
open "/Applications/Time Tracker.app"
```

### Running without packaging

For quick iteration during development you can also just run:

```bash
swift build
.build/debug/TimeTracker
```

## Launch at login (optional)

System Settings → General → Login Items → add `Time Tracker.app`.

## Project layout

```
Sources/TimeTracker/
  Models/         Client, Project, TimeEntry
  Store/          DataStore (persistence + stopwatch state), AppNavigation
  Views/          Menu bar UI, Clients & Projects, Time Log, Storage, MCP, entry edit sheet
  MCP/            MCP server (JSON-RPC over stdio) and its tools
  Export/         Native XLSX (hand-written OOXML, zipped) and PDF (Core Graphics) exporters
  TimeTrackerApp.swift  App entry point (MenuBarExtra + main window, or the MCP server with --mcp)
Resources/AppIcon.icns
build.sh          Release build + .app packaging + codesign
```

## License

Personal project — no license specified.
