<div align="center">
  <img src="native/Admin/Assets.xcassets/AppIcon.appiconset/AppIcon-128@2x.png" alt="" width="112" height="112">
  <h1>JCDS Asset Cache</h1>
  <p><strong>Cache Jamf cloud packages on your network.</strong></p>
  <p>Speed up Jamf package downloads by serving cached copies from your local network. Managed Macs can reuse packages without downloading them from the cloud each time.</p>
  <p><a href="https://fabianhartmann2.github.io/JCDS-ContentCache/">Documentation website</a> · <a href="docs/README.md">Read the guides in this repository</a> · <a href="https://github.com/fabianhartmann2/JCDS-ContentCache/releases">View Releases</a></p>
</div>

[![CI on main](https://github.com/fabianhartmann2/JCDS-ContentCache/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/fabianhartmann2/JCDS-ContentCache/actions/workflows/ci.yml)

Get the signed, notarized **JCDS Asset Cache** test installer under **Assets** in [GitHub Releases](https://github.com/fabianhartmann2/JCDS-ContentCache/releases), or get an approved copy from your administrator. [System requirements](website/src/content/docs/start/getting-started.md#before-you-begin) · [Build the installer](native/README.md#signed-installer)

## Why JCDS Asset Cache?

When several Macs need the same package, the cache can share an in-progress download and serve later requests from its local copy. This reduces repeated internet transfers. Previously cached packages can remain available during a Jamf outage as long as the local cache is reachable.

- **Run on macOS.** Manage the cache from a native macOS app.
- **Manage through Jamf Pro.** Apply computer-level configuration profiles for networking, certificates, storage, and monitoring. The installer supports managed deployment and in-place upgrades.
- **Control storage and delivery.** Configure a free-space reserve, an optional quota, and download concurrency. Inspect the cache inventory and remove individual packages in the app.
- **See what the cache is doing.** Monitor delivered bytes, download sources, active transfers, and events in the app. Use the HTTPS metrics endpoint or an optional webhook for external monitoring.

## Application showcase

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="website/src/assets/overview-dark.png">
  <img src="website/src/assets/overview.png" alt="JCDS Asset Cache Overview showing cache hits, active downloads, bytes served by source, and package request history">
</picture>

Overview shows what the cache is serving and where the bytes came from. The screenshots use the native app views with demonstration data. [Package inventory](website/src/assets/packages.png) · [Event history](website/src/assets/events.png) · [Service status](website/src/assets/services.png)

## How it works

JCDS Asset Cache serves a local copy when available. On a cache miss, it downloads the package from Jamf Cloud Distribution Service and verifies it before storing it for later requests. [Request lifecycle](website/src/content/docs/understand/architecture.md)

## Get started

1. Configure a read-only Jamf Pro API client, a DNS name for the cache, and a server certificate trusted by clients.
2. Verify a cold HTTPS package request and a subsequent local hit from another Mac. [First-cache tutorial](website/src/content/docs/start/getting-started.md)
3. Assign the cache to a pilot network segment in Jamf Pro and verify that package policies can fall back to the cloud. [Managed deployment](website/src/content/docs/deploy/jamf.md#route-client-package-requests)

JCDS Asset Cache serves packages over HTTPS without per-client authentication. Limit access to the intended client network. [Network and trust requirements](website/src/content/docs/understand/security.md)

[Report an issue](https://github.com/fabianhartmann2/JCDS-ContentCache/issues) · [Contribute](CONTRIBUTING.md) · [Changelog](CHANGELOG.md)
