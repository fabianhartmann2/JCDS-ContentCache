# Contribute to JCDS Asset Cache

For installation, configuration, or operation questions, start with the [administrator documentation](docs/README.md). Use [GitHub Issues](https://github.com/fabianhartmann2/JCDS-ContentCache/issues) for reproducible defects and concrete feature requests.

For a defect, include the installed version, macOS version, reproduction steps, and expected and actual results. For package delivery issues, note whether the request was cold or warm and include the HTTP status and source header if available. For installation issues, include the installer receipt version and relevant redacted log lines.

Keep credentials, signed URLs, customer data, internal network details, and sensitive diagnostics out of public issues. For a suspected vulnerability, contact the maintainer through an existing private channel.

## Validate a change

Build and run the Swift tests and relevant fixture checks in the [developer guide](native/README.md). Use synthetic data for tests and screenshots. If behavior changes, update the relevant administrator guide or reference and record the user-visible change in the [changelog](CHANGELOG.md).

## Develop the documentation site

Run these commands from the repository root with the Node version in [website/.nvmrc](website/.nvmrc). Install the dependencies and the build-time Chromium browser first.

```bash
cd website
npm ci
npx playwright install chromium
npm run dev
```

Use the URL printed by Astro. For a production preview, run:

```bash
npm run validate
npm run preview
```

Open the production preview at `/JCDS-ContentCache/`. Run `npm run test:preview` in a separate validation run. That command starts and stops its own preview, checks search and the Jamf profile downloads, and runs accessibility checks at desktop and mobile widths. On Linux, install Chromium system dependencies with `npx playwright install --with-deps chromium`.

Edit the English guides in [website/src/content/docs](website/src/content/docs). Use Markdown by default and MDX for native Starlight components. Link to the relative source file, such as `../deploy/tls.md`, so links work on GitHub and the build can apply the configured base. Keep screenshots and downloadable profiles in their existing source directories. Update the relevant guide, profile example, and changelog when app changes affect administrators.

The [deploy-docs workflow](.github/workflows/deploy-docs.yml) builds the site for relevant pull requests, pushes to `main`, and manual runs. Publishing uses GitHub Pages with **GitHub Actions** as the source and the `DOCS_PUBLISH_ENABLED` repository variable set to `true`. Enable those settings only after publishing is approved. For a future approved custom domain, update GitHub Pages and set `DOCS_SITE` to the HTTPS origin and `DOCS_BASE_PATH` to `/` in the build configuration.
