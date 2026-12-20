# Changelog

This file tracks changes administrators can see or act on.

## [Unreleased]

## [0.5.48] - 2026-12-20

### Added

- Require a cache-wide username and password for HTTPS package downloads. Generate the pair on the cache Mac, optionally enforce the requirement with MDM, and review authentication events.
- Follow credential rotation in Settings and Services. A completed package download with the new pair is required before you can revoke the old pair early.
- Show storage, Jamf Pro API, and JCDS download status in the Services diagram. Inspect the active cache quota and chart verified and failed JCDS downloads and their data volume.
- Explain the diagram’s connections with tooltips and a keyboard-accessible data-flow guide.
- Add the developer credit, AI development acknowledgment, and links to the repository and documentation in About.

### Changed

- The Jamf settings pane compares each matching distribution point’s HTTPS authentication mode with the cache’s setting.

### Fixed

- Return to the same setup step after following a link to Settings or Services from the assistant.
- Open the project documentation from the Help menu.
- Remove obsolete pilot import scripts from Application Support during upgrades.

## [0.5.43] - 2026-12-18

### Added

- Show package requests and ongoing downloads by second in the Overview. Keep one hour of detail and retain minute summaries for the configured history period.

### Changed

- Bundle the signed CSR command-line tool with the app and replace the previous standalone copy with a symlink on upgrade.

### Fixed

- Match widget chart intervals to the same time range in the app and request a chart refresh when the foreground app receives changed measurements.
- Exclude requests with no valid package filename from package totals and events.

## [0.5.39] - 2026-12-14

### Added

- Add configurable macOS desktop widgets for individual cache metrics and charts.
- Record when package delivery to a client starts in Events and Unified Log, including cached and shared downloads.

### Changed

- Show HTTPS status and package delivery in an interactive Services diagram, with pause controls under Gateway and a package-management shortcut under Local Cache.
- Show the last Jamf Pro package API result and token use recorded during a cache fill.

## [0.5.37-rc.1] - 2026-12-14

### Added

- Pause or resume HTTPS delivery from Services when MDM leaves the control available.
- Allow an explicitly trusted self-signed startup certificate for the setup assistant’s client test.
- Guide first-run setup with links to the administrator guides, MDM-aware checks, and client delivery verification.
- Pause live event updates, reset event filters, and filter the package table to files in the cache.
- Pin a chart sample with the mouse or keyboard to read its exact values.
- Check File Share Distribution Points, assigned network segments, and HTTPS port mismatches in the Jamf settings pane.

### Changed

- Show certificate warnings beside the relevant service status and link to TLS settings.
- Show service readiness and measurement freshness separately, link service issues to the relevant settings, and simplify VoiceOver announcements in Services.
- Link the app’s Cache Pressure help to the monitoring guide and explain how the score is calculated.
- Organize the English administrator guides as a searchable documentation website with downloadable Jamf profiles.

## [0.5.33-rc.2] - 2026-12-11

### Fixed

- The installer now closes an open admin app before upgrading and reopens it in the same login session after registering the background services.

[0.5.33 RC2 pilot notes](website/src/content/docs/releases/0-5-33-rc-2.md)
