<div align="center">
  <img src="native/Admin/Assets.xcassets/AppIcon.appiconset/AppIcon-128@2x.png" alt="" width="112" height="112">
  <h1>JCDS Cacher</h1>
  <p><strong>Cache Jamf cloud packages on your network.</strong></p>
  <p>Run an HTTPS package cache on an Apple Silicon Mac. Give managed clients a local download path and avoid fetching the same package from Jamf Cloud Distribution Service for every device.</p>
  <p><a href="docs/getting-started.md">Verify your first cache hit</a> · <a href="docs/production-deployment.md">Deploy with Jamf Pro</a> · <a href="docs/README.md">Documentation</a></p>
</div>

[![CI on main](https://github.com/fabianhartmann2/JCDS-ContentCache/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/fabianhartmann2/JCDS-ContentCache/actions/workflows/ci.yml)

Requires Apple Silicon and macOS 26 or later. Get a signed, notarized **JCDS Asset Cache** installer from your administrator or build it from source. GitHub currently has no published installer asset. [Build the installer](native/README.md#signed-installer)

## Why JCDS Cacher?

When several Macs need the same package, the cache can share an in-progress download and serve later requests from its local copy. This reduces repeated internet transfers. Previously cached packages can remain available during a Jamf or JCDS outage while the gateway and storage remain available.

- **Run on macOS.** Install a SwiftUI administration app with two background services.
- **Manage through Jamf Pro.** Apply computer-level configuration profiles for networking, certificates, storage, and monitoring. The installer supports managed deployment and in-place upgrades.
- **Control storage and delivery.** Configure a free-space reserve, an optional quota, and download concurrency. Inspect the cache inventory and remove individual packages in the app.
- **See what the cache is doing.** Monitor delivered bytes, download sources, active transfers, and events in the app. Use the HTTPS metrics endpoint or an optional webhook for external monitoring.

## Application showcase

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/overview-dark.png">
  <img src="docs/assets/overview.png" alt="JCDS Cacher Overview showing cache hits, active downloads, bytes served by source, and package request history">
</picture>

Overview shows what the cache is serving and where the bytes came from. The screenshots use the native app views with demonstration data. [Package inventory](docs/assets/packages.png) · [Event history](docs/assets/events.png) · [Service status](docs/assets/services.png)

## How it works

```mermaid
flowchart LR
    Client[Managed Macs] -->|HTTPS package requests| Gateway[Gateway]
    Gateway -->|Read cached package| Disk[(Local cache)]
    Gateway -->|Request a missing package| Helper[Helper]
    Helper -->|OAuth and package lookup| Jamf[Jamf Pro]
    Helper -->|Fetch from a signed HTTPS URL| JCDS[Jamf Cloud Distribution Service]
    Helper -->|Verify and publish| Disk
```

For a cache hit, the gateway serves the local file. For a miss, the helper starts or joins a download. It checks the package against the catalog size and SHA3-512 digest before publishing it for future cache hits. [Request lifecycle](docs/architecture.md)

## Get started

1. Configure a read-only Jamf Pro API client, a DNS name for the cache, and a server certificate trusted by clients.
2. Verify a cold HTTPS package request and a subsequent local hit from another Mac. [First-cache tutorial](docs/getting-started.md)
3. Pilot client routing separately. Installing the cache server leaves existing Jamf package policies pointing at their configured distribution source. [Managed deployment](docs/production-deployment.md#route-client-package-requests)

The gateway serves HTTPS without per-client authentication. Limit access to the intended client network. [Network and trust requirements](docs/security.md)

[Report an issue](https://github.com/fabianhartmann2/JCDS-ContentCache/issues) · [Contribute](CONTRIBUTING.md) · [Changelog](CHANGELOG.md)
