# Contributing

leansim is a measurement project first. The most useful contributions are numbers from machines and runtimes we haven't measured, and reports of what breaks on a lean device. Code is welcome too.

## Submitting measurements

1. Build the debug CLI and make sure the runtime you want to measure is installed:

   ```sh
   swift build -j 2
   xcrun simctl list runtimes
   ```

2. Shut down other simulators if you can. If you can't, say so in your PR.

3. Run the model study. It creates, measures and deletes one device per model, stock then lean, which takes about 10 minutes per model:

   ```sh
   python3 scripts/model-study.py --model "iPhone 18 Pro" > measurements/models-<runtime>-<your-github-handle>.tsv
   ```

   Pass `--profile` for a runtime other than iOS 27.3. Repeat the run if you can: three runs per model are far more useful than one.

4. Open a pull request with the TSV and these details in the description:

   | | Example |
   |---|---|
   | Mac model and chip | Mac mini, M-series |
   | Memory | 16 GB |
   | macOS version | 27.2.1 |
   | Xcode version | 27.2 |
   | Simulator runtime and build | iOS 27.3 (24C64) |
   | leansim commit | `git rev-parse --short HEAD` |
   | Profile and tier | `profiles/ios-27.3.json`, aggressive |
   | Other simulators booted | none |
   | Swap in use at the start | `sysctl vm.swapusage` |
   | Runs | 3 |

   Keep failed or unusual runs. Add them as a separate file and explain what happened rather than leaving them out.

**Before you submit, check the TSV and your description for anything personal.** The study's output contains model names and numbers only, but other leansim commands can print your username in paths. Don't include serial numbers, hostnames or your Apple ID.

## Reporting a broken app

If an app misbehaves on a lean device, open an issue with the runtime, the profile and tier, what the app does, and which `--enable` category fixed it, if you found one.

## Code

- Run `swift test -j 2` before opening a pull request. Integration tests that boot real simulators run only with `LEANSIM_INTEGRATION=1`.
- Keep the MCP server's safety boundaries intact (see [SECURITY.md](SECURITY.md)). Any tool that touches a device must go through the device-scope check, and anything that writes or deletes on the host must check its path.
- By contributing, you agree that your contribution is licensed under the [MIT License](LICENSE).
