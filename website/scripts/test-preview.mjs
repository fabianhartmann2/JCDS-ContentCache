import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdir, readFile } from 'node:fs/promises';
import { createServer } from 'node:net';
import { resolve } from 'node:path';
import { setTimeout } from 'node:timers/promises';
import { fileURLToPath } from 'node:url';
import AxeBuilder from '@axe-core/playwright';
import { chromium } from 'playwright';
import { base } from '../site.config.mjs';

const listener = createServer();
listener.listen(0, '127.0.0.1');
await once(listener, 'listening');
const { port } = listener.address();
await new Promise((done, reject) => listener.close((error) => error ? reject(error) : done()));

const astro = fileURLToPath(new URL('../node_modules/astro/bin/astro.mjs', import.meta.url));
const server = spawn(process.execPath, [astro, 'preview', '--ignore-lock', '--host', '127.0.0.1', '--port', String(port)], {
  cwd: new URL('../', import.meta.url),
  stdio: ['ignore', 'ignore', 'inherit'],
});
const stopped = once(server, 'exit');
const origin = `http://127.0.0.1:${port}`;
const url = (path = '/') => origin + base + path;
const screenshotDirectory = process.env.DOCS_SCREENSHOTS;
let browser;

async function goto(page, path) {
  const response = await page.goto(url(path));
  assert.equal(response.status(), 200, path);
}

async function screenshot(page, basename) {
  if (!screenshotDirectory) return;
  await mkdir(screenshotDirectory, { recursive: true });
  await page.screenshot({ path: resolve(screenshotDirectory, basename + '.png'), fullPage: true });
}

async function accessibility(page, label) {
  // Expressive Code marks overflowing blocks focusable after its resize observer settles.
  await page.waitForFunction(() => [...document.querySelectorAll('.expressive-code pre')].every((block) =>
    block.scrollWidth <= block.clientWidth || block.tabIndex === 0));
  const { violations } = await new AxeBuilder({ page })
    .withTags(['wcag2a', 'wcag2aa', 'wcag21a', 'wcag21aa'])
    .analyze();
  assert.deepEqual(violations.map(({ id, nodes }) => ({ id, elements: nodes.map(({ target }) => target) })), [], label);
}

try {
  let ready = false;
  for (let attempt = 0; attempt < 100 && !ready && server.exitCode === null; attempt++) {
    ready = await fetch(url(), { signal: AbortSignal.timeout(1000) }).then((response) => response.ok, () => false);
    if (!ready) await setTimeout(100);
  }
  assert(ready, 'Astro production preview did not start.');

  browser = await chromium.launch();
  const desktop = await browser.newContext({
    viewport: { width: 1440, height: 1000 },
    colorScheme: 'light',
    permissions: ['clipboard-read', 'clipboard-write'],
  });
  const page = await desktop.newPage();
  page.setDefaultTimeout(12_000);
  const errors = [];
  page.on('pageerror', ({ message }) => errors.push(message));
  page.on('response', (response) => {
    if (response.url().startsWith(origin) && response.status() >= 400) errors.push(response.url());
  });
  await goto(page, '/');
  assert.equal(await page.getByRole('heading', { level: 1 }).innerText(), 'Cloud content.\nLocal speed.');
  await page.keyboard.press('Tab');
  assert.match(await page.locator(':focus').innerText(), /skip to content/i);
  await page.locator(':focus').evaluate((element) => element.blur());
  await page.locator('.overview-light').waitFor({ state: 'visible' });
  assert(await page.locator('.overview-light').evaluate((image) => image.decode().then(() => image.naturalWidth > 0)));
  assert.equal(await page.getByRole('link', { name: 'View Releases' }).getAttribute('href'),
    'https://github.com/fabianhartmann2/JCDS-ContentCache/releases');
  await accessibility(page, 'light homepage');
  await screenshot(page, 'home-light');

  const theme = page.locator('starlight-theme-select select:visible').first();
  await theme.selectOption('dark');
  await page.locator('html[data-theme="dark"] .overview-dark').waitFor({ state: 'visible' });
  assert(await page.locator('.overview-dark').evaluate((image) => image.decode().then(() => image.naturalWidth > 0)));
  await accessibility(page, 'dark homepage');
  await screenshot(page, 'home-dark');

  await page.getByRole('link', { name: /^get started$/i }).click();
  await page.getByRole('heading', { level: 1, name: 'Verify your first cache hit' }).waitFor();
  assert(page.url().startsWith(url('/start/getting-started/')));
  await page.getByRole('link', { name: /next.*deploy with jamf pro/i }).waitFor();
  assert.match(await page.getByRole('link', { name: /edit (this )?page/i }).getAttribute('href'),
    /\/edit\/main\/website\/src\/content\/docs\/start\/getting-started\.md$/);

  const openSearch = page.getByRole('button', { name: /^search$/i }).first();
  await openSearch.click();
  const search = page.getByRole('dialog').locator('input').first();
  await search.fill('gatewayHostname');
  await page.getByRole('dialog').locator('a[href*="/reference/configuration/"]').first().waitFor();
  await search.fill('CSR');
  await page.getByRole('dialog').locator('a[href*="/deploy/tls/"]').first().click();
  await page.getByRole('heading', { level: 1, name: 'Issue or renew a certificate' }).waitFor();

  await openSearch.click();
  await search.fill('cloud failover');
  await page.getByRole('dialog').locator('a[href*="/deploy/jamf/"]').first().click();
  await page.getByRole('heading', { name: 'Assign the cache to a network segment' }).waitFor();
  await page.getByRole('heading', { name: 'Test policy delivery and fallback' }).waitFor();
  await accessibility(page, 'Jamf deployment and routing');

  await goto(page, '/reference/configuration/');
  const section = page.getByRole('tabpanel').filter({ visible: true });
  const profiles = [
    {
      tab: 'Background services',
      filename: 'jcds-asset-cache-background-services.mobileconfig',
      payloadType: 'com.apple.servicemanagement',
      excludedType: 'com.apple.ManagedClient.preferences',
    },
    {
      tab: 'App settings',
      filename: 'jcds-asset-cache-settings.mobileconfig',
      payloadType: 'com.apple.ManagedClient.preferences',
      excludedType: 'com.apple.servicemanagement',
    },
  ];
  for (const { tab, filename, payloadType, excludedType } of profiles) {
    await page.getByRole('tab', { name: tab, exact: true }).click();
    const displayedProfile = await section.innerText();
    assert(displayedProfile.includes(payloadType), filename);
    assert(!displayedProfile.includes(excludedType), filename);

    await section.getByRole('button', { name: /copy/i }).click();
    const source = await readFile(new URL('../src/examples/' + filename, import.meta.url), 'utf8');
    const expectedCopy = source.replace(/^\t+/gm, (tabs) => '  '.repeat(tabs.length)).trimEnd();
    assert.equal((await page.evaluate(() => navigator.clipboard.readText())).trimEnd(), expectedCopy);

    const [download] = await Promise.all([
      page.waitForEvent('download'),
      page.getByRole('link', { name: tab + ' profile', exact: true }).first().click(),
    ]);
    assert.equal(download.suggestedFilename(), filename);
  }

  for (const filename of ['cache-settings.plist', ...profiles.map(({ filename }) => filename)]) {
    const response = await page.request.get(url('/downloads/' + filename));
    const source = await readFile(new URL('../src/examples/' + filename, import.meta.url), 'utf8');
    assert.equal(response.status(), 200);
    assert.equal(await response.text(), source);
  }

  await accessibility(page, 'dark reference');
  await screenshot(page, 'reference-dark');

  await goto(page, '/understand/architecture/');
  assert.equal(await page.locator('img[id^="mermaid-"]').count(), 3);
  assert.equal(await page.locator('.diagram-dark:visible').count(), 3);
  assert(await page.locator('.diagram-dark:visible').evaluateAll((images) =>
    Promise.all(images.map((image) => image.decode())).then(() => images.every((image) => image.naturalWidth > 0))));
  await screenshot(page, 'architecture-dark');

  const mobile = await browser.newContext({ viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true });
  const phone = await mobile.newPage();
  await goto(phone, '/');
  await accessibility(phone, 'mobile homepage');
  await screenshot(phone, 'home-mobile');
  await goto(phone, '/reference/configuration/');
  assert(await phone.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth), 'The reference overflows at mobile width.');
  await phone.getByRole('button', { name: /menu/i }).click();
  await phone.getByRole('link', { name: 'Issue or renew a certificate' }).first().click();
  await phone.getByRole('heading', { level: 1, name: 'Issue or renew a certificate' }).waitFor();
  await accessibility(phone, 'mobile TLS guide');
  await screenshot(phone, 'tls-mobile');

  await goto(phone, '/understand/architecture/');
  const diagram = phone.locator('.diagram-scroll').first();
  assert(await diagram.evaluate((region) => region.scrollWidth > region.clientWidth && region.tabIndex === 0),
    'A wide diagram must scroll inside a keyboard-focusable region on mobile.');
  assert(await phone.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth),
    'A diagram causes page-wide overflow.');
  await accessibility(phone, 'mobile architecture');
  assert.deepEqual(errors, [], 'Production preview browser errors');

  console.log('Production browser checks passed for search, navigation, themes, keyboard focus, screenshots, profiles, code copying, and accessibility.');
} finally {
  await browser?.close();
  if (server.exitCode === null) server.kill();
  await stopped;
}
