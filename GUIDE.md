# Highwater user guide

Highwater monitors your Mac from the menu bar. It works without a project or an agent. The H in the menu bar shows a dot for a warning and an exclamation mark for a critical incident. Open the menu to see the latest readings. Select **Open Highwater** to inspect a project, process, session or alert. Closing the inspector leaves monitoring active. Use **Quit Highwater** to stop it.

## Build and launch

Use a Mac with macOS 14 or later and the full Xcode app with Swift 6. Open Xcode once to complete setup. The first build downloads [TOMLDecoder 0.4.5](https://github.com/dduan/TOMLDecoder/tree/0.4.5). All other packages are local. You need XcodeGen only if you edit the project configuration or change the Xcode file list.

Follow [Getting started](README.md#getting-started) to get the source. From the folder that contains `Highwater.xcodeproj`, run `./Scripts/install`. This builds the app, installs it in `~/Applications` and opens it.

**Build without installing.** Run these commands from the same folder.

```sh
./Scripts/release
open .build-local/Build/Products/Release/Highwater.app
```

**Update an installation.** Quit Highwater. Move the old app out of `~/Applications` for safekeeping. Download and extract the [latest source](https://github.com/RyanFitzgerald/highwater/releases/latest), or run `git pull --ff-only` in your clone. Run `./Scripts/install` from the updated folder. The script leaves existing apps in place if the destination is occupied. Keep your Application Support data.

**Troubleshooting**

- If Terminal cannot find the script, run `ls`. You should see both `Scripts` and `Highwater.xcodeproj`. Check that you extracted the ZIP and changed to the project folder.
- If Xcode is outside Applications, set its path before you build. For example, run `export DEVELOPER_DIR="/Applications/Xcode-beta.app/Contents/Developer"` for Xcode beta.
- If no window opens, click **H** in the menu bar and select **Open Highwater**. To stop the app completely, select **Quit Highwater**.
- If you change the installation location, check login approval in System Settings and reinstall the optional command from the new copy.

## Start with the Mac

Open **Overview** to check CPU, memory, available space and optional traffic readings. Open **Activity** to inspect apps, processes, local listeners, network traffic, power and thermal state. Press Command-K in the inspector to search for a port, process, project or incident. You can change the global shortcut and the menu reading in Settings.

**Timeline** shows events and readings for the selected interval. Select an incident to review the peak, the work that overlapped it, the available evidence and any recovery. Missing intervals appear as gaps. Observed starts and exits can differ from the actual times. **While you were away** separates sleep from monitored time. Set its absence interval in Settings.

### Review a possible duplicate service

Choose **Compare services** on Overview or open the incident in **Timeline**. Highwater groups processes that run the same executable in the same project and listen on different ports. A single development server can start several workers. Check the parent, ports and start times before you stop anything.

- **Inspect** shows a process. **Inspect parent** opens the shared parent when Highwater can identify it. **Check again** refreshes the readings.
- **Mark as expected** leaves every process running and clears this warning. Highwater checks the process identities, parents and ports again with each complete sample. A changed group can trigger a new warning. You can undo this choice in the incident. It expires when Highwater quits or you clear history.
- **Stop…** opens a review for one live process. Check the parent, working folder and all its ports. You can also use **Copy PID** and **Activity Monitor** to check the owner.
- Past incidents show the recorded count and up to 24 port numbers when available. Process names and PIDs stay out of saved incident evidence and agent replies. A stale or historical match cannot authorize a stop.

### Storage and power

**Storage** includes up to seven local calendar days of available space. A project has a separate history of allocated space. **Power** shows activity during the last hour of monitoring, charging time, battery changes and thermal conditions where available. The optional GPU check reports Metal device capabilities. It cannot measure total GPU load or assign energy use to a single app.

## Start a watch

1. Choose **Add project** for a checkout. Use **Choose workspace** to review several folders, or add shared caches separately. Folder names and paths can be private. Choose only local folders you want Highwater to inspect.
2. Wait for the baseline. An unavailable reading is shown as a dash. You can use other projects while a scan runs. If access fails, check Files and Folders in System Settings, or choose a readable folder. Highwater requires no administrator account or system extension.
3. Select **Mark now** before a build. Use **Since mark** to compare the project, then inspect folder changes, workers and pressure. The mark expires after seven days. The graph can cover a shorter period if samples are missing.
4. Select **View incident** to check the measured trend. Review **Copy for Codex** before copying. The preview uses aliases by default. Nothing is sent to a service.
5. Use **Settings** for notifications, startup, the Dock and diagnostics. Use **Try demo** or run `Scripts/replay` to open an isolated app with eight sample scenarios. Select **Demo scenarios → Recovered pressure** to replay an incident and check the return summary. Use **End demo** to quit the demo.

### Find what uses disk space

Open **Storage** and select **Scan Mac**. This checks the startup disk once, even with no watched projects. The menu next to the button lets you scan your Home folder or choose another local folder. macOS can ask for access. You can change tabs during the scan. **Cancel** stops it and keeps any previous report.

- **Sources** ranks estimated allocations by category. Select a category to see up to 50 contributing locations. For example, open Project dependencies to compare dependency folders across projects. The same file contributes to only one category.
- **Folders** shows the 30 largest children at each available level. Open a folder with a chevron for its breakdown. Folder totals include all categories. The Finder button reveals the actual item.
- **Largest files** lists up to 100 files by allocated size. A sparse disk image can have a much larger apparent size.
- **Scan details** shows coverage and examples of skipped paths. The report excludes snapshots, other mounted volumes, links to other locations and cloud placeholders. Shared space, protected folders and changes during a scan can make the total differ from the volume reading. Category names are estimates based on folder names.

The scan uses metadata. It does not read file contents, add watches, send paths to MCP or remove files. Results stay in memory. Use **Clear results** in the scan menu to discard them. Quitting Highwater or clearing history also discards them.

### How to read the results

- **Projects** shows allocated disk space and the change for the selected interval in separate columns. During a scan, ≥ shows the amount found so far. A scan must finish before it can set a baseline. Select a project to see its largest top-level folders. Select a folder to reveal it in Finder.
- Select a column heading to sort the rows in the menu bar panel, Overview, Projects, Processes, Apps, Storage, Network and the session and investigation details. Select it again to reverse the order. The arrow shows the direction. Missing readings stay at the bottom.
- In **Storage**, expand a project to see the largest changes by top-level folder. Expand **Git metadata (.git)** to see individual changes. This view uses the current index.
- The home volume is monitored even with no projects. The default reserve is 10 GiB. The forecast uses observed capacity loss. A directory growing by 6 GiB does not prove the volume lost that amount. APFS clones, compression, snapshots and other folders can affect the figures.
- Default growth alerts start at 2 GiB in five minutes or 10 GiB in an hour. Adjust limits and exclusions on the project page. Direct size counts files in that directory. The file burst indicator uses a net increase of at least 100 files in one minute across directories with a previous count. It can miss new directories, short-lived files and moves.
- Worker memory is sampled physical footprint. CPU uses 100% for one core. Inspect assignment evidence before acting. A port, common executable or working directory alone cannot prove which process wrote a file. Swap and pressure describe the Mac. CPU alerts start disabled.
- **Storage** shows used space, available space, the reserve and free space changes before you watch a folder. **Check caches** runs a one-time metadata scan of five listed cache locations. It never adds a watch. Each location has a limit of 100,000 entries. A dash indicates a missing or incomplete reading. Storage inventory for watched folders looks for worktrees, repeated dependency folders and model directories. Local Docker allocation is optional. Results are estimates. No cleanup runs automatically.
- **Network → Monitor traffic** starts off. When enabled, allow 30 to 45 seconds for the first reading. One local nettop helper shows Mac rates and app totals for the latest 15-second sample. Mac totals can include other users. App attribution requires a verified process. Projects and sessions retain their separate estimates. A continuous five-minute window with at least 500 MiB sent can warn. LAN bytes can count. Brief workers, proxies and VMs can escape attribution. This is not a data loss prevention tool.
- A session budget issues a warning. It never applies an OS quota. Overlapping sessions share project disk growth. Wait two minutes after a root exits for a survivor warning. Session stops require review of individual workers. A verified agent can request a graceful stop of its own eligible worker if you grant that specific permission for the current run.

## Find the agent behind a spike

1. Open **Workspaces** and select the agent sessions view. Highwater detects local launches of Claude Code, Codex, Gemini CLI, OpenCode, Aider and Cursor Agent. You can start them as usual. You do not need a project watch or the Highwater command.
2. Sort by **CPU**, **Memory**, **Change** or **Writes**. Change measures memory growth or loss over the last five minutes of available samples. Writes measures bytes written per second. Overwrites can increase this rate without using more space.
3. Use the host, PID and project to identify the launch. **Working folders** shows the current folder name of each available agent process in this view only. Open a row to see its start time and recent peaks. Select a process to inspect it. The **Agent session** link in the process inspector returns to the launch.
4. In **Timeline**, check the agent observation when available. A memory trend can identify a specific worker. Other observations show the largest relevant agent reading near the alert. Check other processes before you act.

Each row includes the agent and its visible child processes. A nested agent has its own row. A shared server can serve multiple chats. Highwater cannot separate those chats or prove which process wrote a file. Short runs between samples can be missed. Project pages show full session totals even when workers span projects. App totals already include their agents.

Live agent groups stay in memory. Anonymous readings can appear in incident history and MCP replies. Highwater does not read chat text. Use the optional command below for a tracked run with a saved summary and reviewed stop controls.

## Optional command

Open **Workspaces → Tracked runs** to copy the bundled command or install a link in ~/.local/bin. Highwater does not overwrite an existing file or edit your shell configuration. With the app running, change into a watched checkout. For the local build, set the absolute path before changing directories.

```sh
hw="$PWD/.build-local/Build/Products/Release/Highwater.app/Contents/Helpers/highwater"
"$hw" status --json
"$hw" run --memory 6GiB --disk-growth 4GiB -- codex
"$hw" runs --json
```

The wrapper registers with the local app and executes the command once. If registration fails it warns and continues without monitoring the run. If another copy owns registration, quit the extra copy and restart Highwater. The app does not store the command arguments. After moving the app, remove only the link that points to the old bundled helper, then reinstall it from Sessions.

## Compare tracked runs

Give similar runs the same task label and workload settings. Record the outcome and use a run checkpoint to measure progress without replacing the Mac mark. Compare a run with a selected baseline or the median of five comparable runs. The comparison shows missing data, exclusions and overlap. A change in project allocation can include writes by other runs. A zero baseline has no percentage change.

## Compare apps and agents

Open **Activity → Apps** to see running Mac apps and their child processes. No project setup is required. The menu shows active agents. Overview shows the three largest observed apps. Select a row in Apps to see the app, its helpers, coding agents and other terminal processes. Select a group to see the process names and PIDs. Click a process to inspect its current CPU, memory, owner, parent, start time and listening ports. **Processes** shows all visible processes on your account by default. **Projects** limits the list to assigned workers. **Listening ports** checks for local TCP listeners. Sort by CPU or memory, search by app or agent name, or use Command-R for a new sample.

**Agents** groups recognized tools such as Claude Code and Codex across hosts. An agent that runs in Orca contributes to both the Orca row in Apps and its own row in Agents. Use one view at a time when adding totals. A browser tab or remote task has no separate local app reading. A generic interpreter that hides the tool name can stay under its host. Highwater does not read command arguments or terminal text to infer the tool.

App memory uses decimal MB and GB. Other views can use binary MiB and GiB. The readings are sums of observed physical footprints. Missing readings, sampling times, shared memory and different grouping rules can cause differences from another app's numbers.

A PTY is a local terminal device. Highwater matches visible terminal hosts to these devices when a login process separates an app from its shells. If the owner is unclear, Highwater leaves the terminal separate. Project names appear when a worker matches a watched folder. **Show working folder names** can also show the final folder component for observed agents and terminals. These labels stay in the expanded view. They do not change project ownership.

## Find and stop a process

- Press **Command-K** in Highwater. Search for `:3000`, `localhost:3000`, a name such as `node`, or `pid 12345`. A number alone can match a TCP port and a PID. Return opens the details. Select **Stop…** beside the exact process to review it. In **Activity → Processes**, open a row and select **Stop process…**.
- You can stop an eligible process on your account even if you started it outside Highwater. Check the PID, parent, start time, working folder and ports. The stop affects all ports on that process. A parent app can restart it. Highwater checks the process identity and any selected ports again when you confirm.
- In **Workspaces → Tracked runs**, select a registered run. **Stop session** shows eligible workers. Clear the checkbox for each worker you want to keep. After the main process exits, use **Review cleanup** to inspect any remaining workers. A server might be intentional.
- **Stop process** sends one graceful termination request to a verified worker. After five seconds, Highwater checks the result. If the same worker is still running, you can review **Force Quit** separately. Either action can cause loss of unsaved work. There is no automatic escalation.
- Highwater skips protected processes, shared launchers and processes it cannot verify. Check those in Activity Monitor. Session actions and MCP stops still require a tracked run. Agents cannot use the local search controls.

## Review cleanup

Open **Reclaim** to inspect workers and run a one-time storage review. Keep intentional services running. A graceful stop requires current run membership and identity checks. A historical record cannot authorize a stop. Highwater skips a worker when it cannot verify eligibility.

Storage estimates can overlap. Most locations can only be revealed in Finder. Only eligible SwiftPM build module folders can be selected for **Move to Trash**. Highwater checks each selection again. Busy, changed or unverified folders stay in place. Check the reported result before you empty the Trash. Rebuild the affected project if necessary.

## Connect an agent with MCP

Highwater includes a local MCP server. It starts when the client runs the bundled helper with the single argument `mcp`. It uses standard input and output. There is no network listener. The server reads the running app's measurements. It does not start another collector.

1. Move Highwater to the location you intend to keep. Open that copy. Only one running copy can own the service.
2. In **Settings → Agent access**, select **Read only**. The default is **Off**.
3. Under **Connect a client**, choose the client. Check the destination. Close the client, select **Review setup** and confirm **Add Highwater**. The app adds the server for all projects on this user account. Repeat for each client. For custom profiles use **Copy config** and merge the one server entry manually.
4. Reopen the client. Check its MCP server list and approve the connection if prompted. Highwater must remain running. Ask the agent “What changed since my last mark? Compare memory, disk growth and overlapping sessions. Tell me where the evidence is incomplete.”

| Client | Default user configuration |
| --- | --- |
| [Claude Code](https://code.claude.com/docs/en/mcp) | `~/.claude.json` |
| [Codex](https://developers.openai.com/codex/mcp/) | `~/.codex/config.toml` |
| [Claude Desktop](https://modelcontextprotocol.io/docs/develop/connect-local-servers) | `~/Library/Application Support/Claude/claude_desktop_config.json` |
| [Cursor](https://cursor.com/docs/context/mcp) | `~/.cursor/mcp.json` |
| [Gemini CLI](https://geminicli.com/docs/reference/configuration/) | `~/.gemini/settings.json` |

The [Codex skills directory](https://developers.openai.com/codex/skills/) `~/.agents/skills` is separate from MCP configuration. Highwater changes no project files. For a client that takes separate fields, use the absolute path to `Contents/Helpers/highwater` inside the app and the single argument `mcp`.

Review reads only the selected configuration. The preview shows Highwater's settings. Highwater saves a private backup beside each existing file before replacement. A backup can contain private client settings. Keep it private. If the file changes, review again. Highwater refuses unsupported formats, custom entries with the same name, links and unsafe permissions. Select **Review setup** again to remove a matching entry or update the path after moving the app. Turning access off leaves client files in place.

Access applies to local clients on your Mac account. MCP results omit paths, file names, worker names, commands and file contents. App and agent names require a separate switch in Settings. Network totals require independent permission. Both switches reset when Highwater quits or you turn access off. Use **Preview shared data** to check the fields. Results include project and session IDs, times, coverage, alert categories, thresholds and readings. The agent may send those results to its provider. Select **Off** to stop future requests. This cannot retract results already sent.

| Tool | Use |
| --- | --- |
| `highwater_overview` | Check space, memory pressure, swap, active alerts, session count and coverage. The current project ID is available if the helper starts inside a watched checkout. |
| `highwater_projects` | Compare project readings and budgets. Match IDs in Settings if the client starts elsewhere. |
| `highwater_inspect` | Check a project against its mark and review anonymous worker readings, memory trends and recent folder changes. |
| `highwater_incidents` | Compare readings, thresholds, severity and recovery times. Duplicate service records can include observed ports and a mark that the services are expected. |
| `highwater_sessions` | Review peak memory, overlap, shared disk change and surviving workers. |
| `highwater_apps` | Compare named apps and agents when you enable sharing. |
| `highwater_workers` | Inspect registered workers and survivors. Eligible workers have temporary IDs in review mode. |
| `highwater_propose` | Request a folder picker, mark, run checkpoint, project or run budget, or verified worker review. |
| `highwater_health`, `highwater_timeline`, `highwater_events` | Check the current state, replay recent events or read changes with a cursor. |
| `highwater_processes`, `highwater_ports`, `highwater_agents` | Inspect anonymous process observations, local listeners and agent groups. |
| `highwater_anomalies`, `highwater_compare_runs` | Review active rules or compare a session with a baseline in the same project. A current duplicate group can report whether the processes share a parent. |
| `highwater_reclaim`, `highwater_cleanup_review` | Read estimates and scan status, or request local review. The agent cannot move files. |
| `highwater_capacity`, `highwater_preflight`, `highwater_reservations` | Check available capacity, requested work and current reservations. |
| `highwater_reserve`, `highwater_release`, `highwater_request_status` | Request, renew or release a reservation and check the result from the same helper. |
| `highwater_storage`, `highwater_network`, `highwater_power` | Read storage trends, permitted transfer estimates and power conditions. |

List tools return up to 12 rows. Pass `nextOffset` as `offset` to read the next page. Missing values mean unknown. Five-minute changes can cover a shorter interval after startup or a collection gap. Disk growth alone cannot identify the writer.

### Read the same data from the command line

With agent access enabled, use the installed command or the bundled helper. Read tools return schema version 1. The helper exits with 69 if the app rejects a query. Request status belongs to the originating MCP connection.

```sh
highwater query health --json
highwater query timeline --json --limit 5
highwater query ports --json
highwater query preflight --json --task build --workers 4 --memory-bytes 6000000000
```

Sizes use bytes, rates use bytes per second and durations use seconds unless the field names specify another unit. Mac CPU uses the whole machine. Worker CPU uses 100% for one core. Check measurement age and coverage. Clients can subscribe to `highwater://events` or pass `nextCursor` to `highwater_events` as `cursor`. Follow `pollAfterSeconds`. If `gap` is true, refresh health and the relevant lists.

### Request work and check the outcome

1. Select **Review requests**. Highwater accepts one pending request per client and up to eight in total. Each request expires five minutes after submission. A folder request opens the local picker. You select the folder. A disk growth budget starts at the current live allocation.
2. For concurrent work, call `highwater_preflight` first. Check the recommendation and reasons. Missing or old measurements can prevent a recommendation. If pressure is unknown, Highwater recommends at most one worker. Reservations guide cooperating clients. They do not impose a system quota.
3. Send a new UUID in `requestID` for each operation. Reuse the same ID and arguments for a retry. Check `highwater_request_status` from the same helper. Pending approval does not reserve capacity. Use the returned `reservationID` and a new request ID to renew or release a claim. The default duration is 120 seconds. The maximum is 300 seconds. Claims end on expiry, disconnect, revocation, sleep or restart.
4. For `stop_worker`, use the project and temporary worker IDs from `highwater_workers`. Review the worker and confirm the stop in Highwater. Check the final result. A review can end in cancellation or refusal. MCP has no access to Force Quit, arbitrary commands, file removal or its own permission settings.

**Trusted actions** are optional. A dedicated client launched with `highwater run --bind-mcp -- <client>` must pass the inherited pipe descriptor identified by `HIGHWATER_MCP_FD` to its direct `highwater mcp --bind-run` child. Standard client setup uses human review. Do not bind a shared service. Only a verified request offers **Trust this run**. Enable checkpoints, budget changes, reservations or graceful stops separately. A trusted stop is limited to eligible workers of that run and excludes the root. Revoke access in Settings. The local activity log groups repeated reads and holds up to 256 entries for up to 14 days.

## Data and removal

Highwater stores local paths, directory totals, numeric history, checkpoints, incident evidence and session summaries in ~/Library/Application Support/Highwater. It reads metadata. It does not inspect prompts, file contents, shell history or packet contents. No AI usage or cost tracking is included. Minute readings are retained for up to a day, summaries and marks for up to seven days, and incidents and session records for up to 14 days. The Timeline shows process changes immediately. Highwater normally saves them with the next minute reading. It also saves them when an incident occurs, you make a mark, the Mac sleeps, or you quit. An unexpected exit can lose recent process changes. Older records can have incomplete coverage.

**Remove** stops the selected watch and purges its history. **Clear history** keeps watches, the index and active alerts. **Reset Highwater** clears local data and settings and attempts to remove launch at login. Check any error before continuing. For uninstall, use Reset, quit the app and remove the app bundle. Check the target with `readlink ~/.local/bin/highwater` before removing the optional link. Never delete a project to remove its watch.

## Verification

- `Scripts/check` runs the core package, seven feature packages, hosted Mac tests and the terminal check. The app and CLI tests use private test endpoints.
- `Scripts/smoke` runs the shorter hosted suite and terminal check. It renders native views into .build-local/screens. Test writes use disposable projects.
- `TEST_RUNNER_HW_MCP_COST=1 Scripts/smoke` adds a six-client measurement to the hosted tests. See [the benchmark protocol](BENCHMARKS.md) for the command that prints per-process results.
- `Scripts/Benchmarks/idle` runs a 50-second isolated Release instance with a 10-second warm-up and 30-second external measurement. It exits automatically. The network helper and registration service stay off.
- `TRANSFERKIT_LIVE=1 swift test -c release --package-path Modules/Transfers --filter HelperTests` validates the local helper with no generated traffic.
- `Scripts/Benchmarks/idle --full` and `Scripts/Benchmarks/idle --full --network` take ten-minute samples. The second includes the network helper.
- `Scripts/Benchmarks/appends` runs two concurrent log writers for five minutes. [Disk stress results](DISK-RESULTS.md) include the 100,000-file and churn commands.
- `HW_LOOPBACK_TEST=1 swift test -c release --package-path Modules/Transfers --filter controlledTraffic` checks generated local traffic. No payload leaves the Mac.
- `TEST_RUNNER_HW_WINDOW_LIVE=1 Scripts/smoke` also opens a temporary window, enters full screen and returns.
- See the [benchmark protocol](BENCHMARKS.md) for measured results, limitations and longer tests.

## Contribute

See [Contributing](CONTRIBUTING.md) for test and release checks.
Use the [security policy](SECURITY.md) to report security problems privately.

## License

Highwater is available under the [MIT License](LICENSE).
The app includes [TOMLDecoder and its license](App/TOMLDecoder-License.txt).
