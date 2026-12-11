# JCDS Cacher documentation

JCDS Cacher runs a local HTTPS package cache for Jamf Cloud Distribution Service on an Apple Silicon Mac. This documentation is for Jamf Pro administrators, workplace engineers, and security teams.

If this is your first installation, verify one package from a separate client before changing a Jamf policy. If you already plan to deploy the cache Mac through Jamf, start with the managed pilot procedure. [First cache hit](getting-started.md) · [Managed pilot](production-deployment.md#deploy-the-cache-server)

| What you need | Where to start |
| --- | --- |
| Set up a test cache and verify a package download | [Get started](getting-started.md) |
| Deploy through Jamf, update, or roll back | [Deployment](production-deployment.md) |
| Look up managed preference keys, defaults, or profile examples | [Configuration reference](jamf-mdm-configuration.md) |
| Export a CSR, install a signed certificate, or renew it | [Issue or renew a certificate](administration.md#issue-or-renew-a-certificate) |
| Check services, manage cache storage, or rotate the Jamf secret | [Administration](administration.md) |
| Interpret health and metrics or configure a webhook | [Monitoring](webhook-monitoring.md) |
| Look up HTTP statuses, paths, and CLI commands | [HTTP and CLI reference](reference.md) |
| Diagnose a startup, network, certificate, or download problem | [Troubleshooting](troubleshooting.md) |
| Review firewall rules, credentials, and local trust boundaries | [Security and networking](security.md) |
| Understand package delivery, configuration activation, and storage | [Architecture](architecture.md) |

The app currently uses German labels. English instructions include the visible labels where useful.

## Developer documentation

- [Build, test, sign, and notarize](../native/README.md)
- [Contribute and report issues](../CONTRIBUTING.md)
- [Changelog](../CHANGELOG.md) and [0.5.33 release candidate notes](releases/0.5.33-rc.2.md)
