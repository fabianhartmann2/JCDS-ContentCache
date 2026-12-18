# JCDS Asset Cache development

The SwiftUI admin app and Swift package target Apple Silicon and macOS 26 or newer. Use Xcode 27 to build the app, as in the release and CI builds. Run the following commands from `native/`.

## Build and test

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift test
python3 scripts/fixture-smoke.py "$(swift build --show-bin-path)"
python3 scripts/fixture-smoke.py --tls "$(swift build --show-bin-path)"
xcodebuild -project JCDSCachePlatform.xcodeproj -scheme PlatformAdmin \
  -configuration Release -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .build/local-app CODE_SIGNING_ALLOWED=NO build
```

The loopback fixtures exercise package delivery, shared cache misses, Jamf OAuth with synthetic responses and trusted HTTPS. The unsigned Xcode build verifies compilation. Use the [signed installer](#signed-installer) for privileged services on a managed Mac. A separate [design preview](Prototypes/AdminExperience/README.md) is available for UI development with synthetic data.

## Architecture

| Component | Responsibility |
| --- | --- |
| `Admin/` | Sandboxed SwiftUI app. Displays cache, diagnostics and status. Uses signed XPC with administrator authorisation for privileged changes. |
| `JCDSCacheGateway` | HTTPS listener, client requests, TLS identity, events, monitoring API and outbound metrics webhook. |
| `JCDSCacheHelper` | Jamf OAuth and package resolution, shared fills, integrity verification, storage policy and persistent cache index. |
| `PlatformIPC` | Shared status, cache settings, certificate types, and XPC contracts. |
| `JCDSServiceRegistration` | Registers the bundled system background services through `SMAppService`. |
| `JCDSAssetCache` | CLI for CSR export and regeneration, signed inside the app bundle and linked from `/usr/local/bin`. |

The services run from a signed bundle inside the installed app. Gateway-to-helper fill requests use a private Unix socket. JCDS object downloads use HTTPS and an exact hostname allowlist. The helper writes an in-progress file, verifies its size and SHA3-512, then publishes the package atomically. Concurrent clients can share the same fill. The storage key includes the package name, length and digest. Cached packages can still be served during a Jamf/JCDS outage.

Local preferences use individually typed keys in the system domain `ch.appfruit.JCDSAssetCache`. A managed value overrides a local value for that key. The services retain the last valid configuration if activation fails. Locally provided OAuth secrets and private TLS keys use the System Keychain. See the [MDM reference](../website/src/content/docs/reference/configuration.mdx) and [monitoring guide](../website/src/content/docs/operate/monitoring.md).

## Signed installer

Build on a signing Mac with Developer ID Application and Developer ID Installer certificates for the same team. Set `TEAM_ID`, `APP_IDENTITY` and `INSTALLER_IDENTITY` to the matching values. Set `OUTPUT_DIR` to the output directory and `VERSION` to a version in `major.minor.patch` form. Configure a `notarytool` Keychain profile for distribution.

```bash
export JCDS_NOTARY_PROFILE='your-notary-keychain-profile'
scripts/build-pilot-pkg.sh "$VERSION" "$TEAM_ID" "$APP_IDENTITY" \
  "$INSTALLER_IDENTITY" "$OUTPUT_DIR"
```

The script signs the app, embedded widget extension, nested services, settings authorisation broker, CLI and installer. With `JCDS_NOTARY_PROFILE` set, it submits the app and PKG to Apple separately, staples both tickets and assesses the PKG with Gatekeeper. Pass an already stapled app via `JCDS_NOTARIZED_APP` when it contains the signed CLI in `Contents/MacOS`. Without a notary profile the outer package is only signed.

The installer receipt ID is `ch.appfruit.JCDSAssetCache`. The app bundle ID is `ch.appfruit.JCDSCacher`. The background service IDs remain `ch.appfruit.jcds-cache.platform.gateway` and `ch.appfruit.jcds-cache.platform.helper`. The installer refreshes their registration for the new bundle. Before reverting to a legacy version with a different service layout, unregister the current jobs from an administrator’s graphical session.

```bash
sudo launchctl asuser "$(id -u)" \
  '/Applications/JCDS Asset Cache.app/Contents/Helpers/JCDS Asset Cache Services.app/Contents/MacOS/JCDSServiceRegistration' unregister
```

For configuration, HTTPS verification and deployment through Jamf, see the [deployment guide](../website/src/content/docs/deploy/jamf.md).

## Multi-client load test

Run [cache-stress.py](scripts/cache-stress.py) from client Macs. Create a package list containing one exact package filename per line. Use the same list and schedule on each client. Keep the connection hostname from the certificate in the URL. `--ca-file` supplies the CA if needed, and `--connect-ip` changes only the connection address.

```bash
python3 scripts/cache-stress.py 'https://cache.example.org:8443' \
  --packages-file packages.txt --ca-file root-ca.pem \
  --levels 1 4 8 16 --seconds 90 --report-dir results
```

To exercise misses, start with a test package set that is absent from the cache. For a controlled warm run, use `--prepare-only` on one client to prepare the package set and `--check-only` on additional clients. For synchronised stages, pass a common UTC `--start-at` and the same stage schedule on every client. Concurrency is per client.

```bash
python3 scripts/cache-stress.py summarize results/*.json
```

The JSON reports record completed requests, transferred bytes, timings and errors. Use `--help` for the full list of options.

### Release acceptance for 0.5.33

The operator confirmed the following results on 11 December 2026 for the notarized `JCDS-Asset-Cache-Pilot-0.5.33.pkg`, built from `v0.5.33-rc.2`.

| Check | Status | Result |
| --- | --- | --- |
| Jamf deployment and in-place update | Passed | With the configuration profile already deployed, Jamf installed 0.5.33 while 0.5.32 was open. The installer reopened the app automatically and the gateway reported «Bereit» (Ready). The operator also confirmed package requests, service recovery after reboot, managed settings, and preservation of settings and cached packages. |
| Rollback | Passed | The operator confirmed the rollback from 0.5.33 to the notarized 0.5.32 package, including a package request with TLS verification, preservation of settings and cached packages, and the subsequent upgrade back to 0.5.33. |
| Multi-client load test | Passed | The operator confirmed completion of the load test for 0.5.33. Client count, duration and throughput figures are unavailable for this record. See the [stress test procedure](#multi-client-load-test). |
| Staged production rollout | Pending | The operator plans to start with a limited Jamf scope and expand it after confirming stable package delivery. |
