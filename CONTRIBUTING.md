# Contribute to JCDS Cacher

For installation, configuration, or operation questions, start with the [administrator documentation](docs/README.md). Use [GitHub Issues](https://github.com/fabianhartmann2/JCDS-ContentCache/issues) for reproducible defects and concrete feature requests.

For a defect, include the installed version, macOS version, reproduction steps, and expected and actual results. For package delivery issues, note whether the request was cold or warm and include the HTTP status and source header if available. For installation issues, include the installer receipt version and relevant redacted log lines.

Keep credentials, signed URLs, customer data, internal network details, and sensitive diagnostics out of public issues. For a suspected vulnerability, contact the maintainer through an existing private channel.

## Validate a change

Build and run the Swift tests and relevant fixture checks in the [developer guide](native/README.md). Use synthetic data for tests and screenshots. If behavior changes, update the relevant administrator guide or reference and record the user-visible change in the [changelog](CHANGELOG.md).
