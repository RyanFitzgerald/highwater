<a href="https://ryanfitzgerald.github.io/highwater/">
  <img src="docs/assets/highwater.png" alt="Highwater for Mac. The overview shows CPU, memory, disk space and recent agent activity." width="100%">
</a>

<p align="center">
  <strong>A native macOS menu bar monitor for developers.</strong><br>
  Trace a memory spike to a coding session, find a busy port or see which project filled your disk.
</p>
<p align="center">
  <a href="#getting-started">Getting started</a> ·
  <a href="https://ryanfitzgerald.github.io/highwater/#replay">Interactive demo</a> ·
  <a href="GUIDE.md">User guide</a> ·
  <a href="CHANGELOG.md">Changelog</a>
</p>

## Getting started

Highwater ships as **source code**. You build it on your Mac. It works on Apple silicon and Intel Macs running macOS 14 or later.

### 1. Install Xcode

Install the full [Xcode app](https://developer.apple.com/xcode/) with Swift 6, even if you already have the command line tools. Open Xcode once and let it finish setup.

### 2. Build and open Highwater

Open **Terminal** and paste these commands to get the latest code.

```sh
git clone https://github.com/RyanFitzgerald/highwater.git
cd highwater
./Scripts/install
```

**Using a ZIP instead of Git?** Download [the latest release](https://github.com/RyanFitzgerald/highwater/releases/latest) and unzip **Source code (zip)**. In Terminal, type `cd` followed by a space. Drag the extracted folder into Terminal and press Return. Run only `./Scripts/install`.

The script builds the app, copies it to `~/Applications/Highwater.app` and opens it. The first build needs an internet connection to download TOMLDecoder. You can open Highwater from Spotlight next time.

### 3. Check your Mac

1. In **Monitor your Mac**, select **Start monitoring**. You can leave the folder empty and keep network monitoring and agent access off.
2. Click the **H** in the menu bar. Check CPU, memory and free space. Select **Open Highwater** to see the apps using the most resources.
3. To measure a build, select **Add project** and choose a folder. Wait for the first scan, select **Mark now**, then run your build. Open **Storage** to see which folders grew.

Prefer sample data? Select **Try demo** during setup or in Settings. Choose **Demo scenarios → Recovered pressure** to see the example below.

[Build without installing, update or troubleshoot](GUIDE.md#build-and-launch) · [Explore the website](https://ryanfitzgerald.github.io/highwater/)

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
