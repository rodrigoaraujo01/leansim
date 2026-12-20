# Security

## Reporting a vulnerability

Please report vulnerabilities privately through GitHub: open the repository's **Security** tab and choose **Report a vulnerability**. Don't open a public issue for a security problem.

Include what an attacker (or a misled agent) could do, the steps or MCP calls that show it, and the leansim commit you tested. You should get a reply within a week. leansim is maintained in spare time, so a fix may take longer.

Only the latest commit on `main` is supported.

## What leansim trusts

leansim runs on your Mac with your user's permissions. It calls `xcrun simctl`, `xcodebuild`, `footprint` and [AXe](https://github.com/cameroncooke/AXe). Its MCP server speaks only over stdio and opens no network ports.

The MCP server is meant to be safe to hand to an agent that may be wrong or misled. The boundaries it enforces, all of them worth reporting if you can break one:

- Tools act only on simulators leansim created or the user adopted, unless the server was started with `--allow-any-device`.
- Destructive tools on an acquired pool slot, and releasing it, need the slot's lease.
- `app_data` reads and writes only inside the selected app's container on the selected simulator. Its `sql` action runs one read-only SELECT and can't reach other files.
- `reset_app` deletes only inside containers of the selected simulator.
- Screenshots are written only as `.png` files and never over a file that isn't already a PNG.
- Bundle identifiers, checkpoint names and container names can't be used as paths.

Not boundaries, by design:

- `run_app` runs `xcodebuild` on the project it is given, including the project's own build scripts.
- `install_app` installs any `.app` path into a simulator.
- The CLI acts on any simulator: it is run by you, not by an agent.
- Profiles switch off iOS services. A simulator with a profile applied is meant for testing, not for anything you rely on.
