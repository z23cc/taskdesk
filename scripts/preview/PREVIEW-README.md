# TaskDesk · macOS Tier 1 Preview

1. Extract `TaskDesk-macOS-Preview.zip`.
2. In Terminal, change to the extracted `TaskDesk-macOS-Preview` folder and run
   `./start-taskdesk.sh`.
3. Create or edit a task. To connect a local agent, select **Copy STDIO MCP Cmd**
   in the app and use the displayed executable and arguments in its MCP settings.

The launcher starts the bundled server on a loopback port and prints its URL.
Quit TaskDesk or press Ctrl-C in Terminal to stop the server. Tasks persist at
`~/Library/Application Support/TaskDesk/taskdesk.db`.

The app has an ad-hoc signature. If macOS blocks the downloaded app, verify the
source of the archive and use **System Settings → Privacy & Security → Open
Anyway** if it is available, then rerun the launcher.

To verify the bundle signature and try the headless smoke run with a temporary
database, run these commands from the extracted folder.

```sh
codesign --verify --deep --strict TaskDesk.app
./start-taskdesk.sh --smoke
```

See the [TaskDesk README](https://github.com/z23cc/taskdesk#readme) for Claude Code,
Codex and Streamable HTTP MCP configuration.
