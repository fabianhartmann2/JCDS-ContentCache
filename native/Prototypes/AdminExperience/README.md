# JCDS Cacher design preview

This developer preview is a separate Swift package with synthetic data. Its demo profiles, package inventory and events are simulated. See the [repository overview](../../../README.md) for the installed app and its operating instructions.

Run the preview script from this folder with a full Xcode installation.

```bash
./script/build_and_run.sh
```

Use `./script/build_and_run.sh --verify --dark --compact` for a compact dark-mode check or `swift test` to run the preview’s tests. The build script creates a locally signed preview app.
