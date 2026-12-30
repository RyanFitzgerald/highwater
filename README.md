<a href="https://ryanfitzgerald.github.io/highwater/">
  <img src="docs/assets/highwater.png" alt="Highwater for Mac. The overview shows CPU, memory, disk space and recent agent activity." width="100%">
</a>

<p align="center">
  <strong>A native macOS menu bar monitor for developers.</strong><br>
  Trace a memory spike to a coding session, find a busy port or see which project filled your disk.
</p>
<p align="center">
  <a href="https://ryanfitzgerald.github.io/highwater/">Website</a> ·
  <a href="https://ryanfitzgerald.github.io/highwater/#replay">Interactive demo</a> ·
  <a href="#get-started">Get started</a> ·
  <a href="GUIDE.md">User guide</a> ·
  <a href="CHANGELOG.md">Changelog</a>
</p>

## Get started

Highwater runs on **macOS 14 or later** on Apple silicon and Intel Macs. It is free and open source. You do not need an account.

[Installation guide](https://ryanfitzgerald.github.io/highwater/guide.html#install) · [GitHub releases](https://github.com/RyanFitzgerald/highwater/releases)

To build locally, install Xcode with Swift 6 and run these commands in Terminal.

```sh
git clone https://github.com/RyanFitzgerald/highwater.git
cd highwater
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
Scripts/release
open .build-local/Build/Products/Release/Highwater.app
```

Click the **H** in the menu bar. Highwater starts showing CPU, memory and available disk space immediately. Select **Open Highwater** for details. To experiment with sample data in a separate instance, run `Scripts/replay` from the checkout.

## What happened while you were away?

At 9:42, memory use reached 40.7 GiB. Four minutes later, pressure returned to normal. A tracked run ended at 9:52. At 9:54, two of its workers were still running.

[Replay this example in your browser](https://ryanfitzgerald.github.io/highwater/#replay). In the app, open **Timeline** and select an event to check which runs overlapped it. The timeline records observations. Overlap alone cannot prove what caused a spike.

<img src="docs/assets/RecoveredTimeline.png" width="100%" alt="A recovered memory warning and two remaining workers in the demo timeline.">

## Find the process, project or agent

| Compare agent sessions | Track folder growth |
| --- | --- |
| [![Three agent sessions with memory, CPU and write rates](docs/assets/AgentsSmall.png)](GUIDE.md#find-the-agent-behind-a-spike) | [![Project sizes and changes since a mark](docs/assets/StorageGroups.png)](GUIDE.md#find-what-uses-disk-space) |
| Check a Codex or Claude Code session and its child processes. Compare recent writes with memory growth. | Set a mark before a build. See which watched folders grew and which released space. |

- **Find a busy port.** Press Command-K and search for `:3000`. Check the owner and working folder before you stop a process.
- **Review cleanup.** Inspect leftover workers and build artifacts in [Reclaim](docs/assets/ReclaimDark.png). Highwater checks eligible folders again before moving them to the Trash.
- **Check traffic.** Enable optional network estimates to compare upload and download rates. Highwater does not inspect packet contents.

## Track a command

Open **Workspaces → Tracked runs** to install the optional command. With Highwater running, change into a watched project. This example starts Codex and requests a warning if the run exceeds a budget.

```sh
highwater run --memory 6GiB --disk-growth 4GiB -- codex
highwater runs --json
```

Budgets warn you. They do not impose system limits. [Compare tracked runs](GUIDE.md#compare-tracked-runs) to check what changed after a fix.

## Connect an agent with MCP

Agent access starts off. To share local measurements, select **Settings → Agent access → Read only**. Choose a client, review the setup and confirm the change. Highwater supports Claude Code, Codex, Claude Desktop, Cursor and Gemini CLI.

Try asking **“Which project grew the most since my last mark?”** The client can send the measurements it receives to its model provider. Read the [MCP setup and permission guide](GUIDE.md#connect-an-agent-with-mcp) before enabling actions.

## Privacy and development

Highwater stores measurements on your Mac. It does not read your prompts, shell history or packet contents. You can [clear history or reset the app](GUIDE.md#data-and-removal).

- [User guide](GUIDE.md) · [Benchmarks](BENCHMARKS.md) · [Disk stress tests](DISK-RESULTS.md)
- [Contributing and release checks](CONTRIBUTING.md) · [Report a security problem](SECURITY.md)
- [MIT license](LICENSE) · [TOMLDecoder license](App/TOMLDecoder-License.txt) · [Site assets](docs/assets/credits.txt)
