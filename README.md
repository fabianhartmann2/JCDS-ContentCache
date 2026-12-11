# JCDS Cacher

JCDS Cacher caches Jamf Cloud Distribution Service packages on an Apple Silicon Mac. Managed clients download packages over HTTPS from the cache. When a package is missing, the helper downloads it from JCDS and verifies its size and SHA3-512 digest before publishing it. Concurrent requests for the same package can share that download.

The SwiftUI app shows request sources, delivered bytes, active downloads, package inventory, network utilisation and events. The gateway and helper run as macOS background services. Settings can be managed locally or enforced with a Jamf Pro configuration profile.

## Install and operate

- [Install, configure and verify the service](docs/production-deployment.md)
- [Jamf Pro configuration profile keys, TLS certificates and CSR](docs/jamf-mdm-configuration.md)
- [Monitoring, events and webhook delivery](docs/webhook-monitoring.md)
- [Release acceptance for 0.5.33](native/README.md#release-acceptance-for-0533)

JCDS Cacher requires Apple Silicon and macOS 26 or newer. The installer name is **JCDS Asset Cache** and the app appears as **JCDS Cacher**. The 0.5.33 Jamf deployment, rollback and load test passed. The staged production rollout is pending.

## Develop

The Xcode project, Swift package and installer scripts are in [`native/`](native/). The [developer guide](native/README.md) covers builds, tests, architecture and notarised packaging. GitHub Actions builds and tests the app on macOS.
