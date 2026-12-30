# Highwater releases

## 0.1.0

Highwater is a native Mac menu bar monitor. It helps you find the app, project or agent session behind a resource spike.

- Check CPU, memory pressure and available space from the menu bar.
- Use Timeline to review a spike after it ends. Compare readings with a mark you set before a build.
- See the workers behind a Codex, Claude Code or Gemini CLI session. Search for a process by name, PID or port.
- Track folder growth, review build artifacts and inspect workers left running after a task.
- Set a budget for a command with the optional CLI. Give an MCP client read-only access to local measurements if you choose.

### Getting started

This release contains source code for Apple silicon and Intel Macs. You need macOS 14 or later and the full Xcode app with Swift 6.

1. Open Xcode once to finish setup.
2. Download **Source code (zip)** below and unzip it.
3. In Terminal, type `cd` followed by a space. Drag the extracted folder into Terminal and press Return.
4. Run `./Scripts/install`. It builds Highwater, installs it in `~/Applications` and opens it.
5. Select **Start monitoring**, then click the **H** in the menu bar. Choose **Open Highwater** to see the overview.

[Read the guide](https://ryanfitzgerald.github.io/highwater/guide.html) · [Try the interactive demo](https://ryanfitzgerald.github.io/highwater/#replay)

Network monitoring and agent access start off. Highwater works without an account.
