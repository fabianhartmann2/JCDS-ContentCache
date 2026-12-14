import assert from 'node:assert/strict';
import { readFile, readdir, stat } from 'node:fs/promises';
import { resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { parse } from 'parse5';
import { base, site } from '../site.config.mjs';

const dist = process.argv[2] ? pathToFileURL(resolve(process.argv[2]) + '/') : new URL('../dist/', import.meta.url);
const directory = fileURLToPath(dist);
const pages = new Map();
const references = [];
let diagrams = 0;
let canonical = 0;

function walk(node, page) {
  const attrs = Object.fromEntries((node.attrs ?? []).map(({ name, value }) => [name, value]));
  if (attrs.id) {
    assert(!page.ids.has(attrs.id), `${page.file} has a duplicate HTML ID: ${attrs.id}`);
    page.ids.add(attrs.id);
  }
  if (node.tagName === 'img' && attrs.id?.startsWith('mermaid-')) {
    assert(attrs.alt, `${page.file} has a diagram without alternative text`);
    diagrams++;
  }
  if (node.tagName === 'link' && attrs.rel === 'canonical') {
    assert.equal(new URL(attrs.href).origin, new URL(site).origin);
    assert(new URL(attrs.href).pathname.startsWith(base + '/'), attrs.href);
    canonical++;
  }
  for (const url of [attrs.rel === 'canonical' ? undefined : attrs.href, attrs.src]) {
    if (url) references.push({ url, page });
  }
  if (attrs.srcset && !attrs.srcset.startsWith('data:')) {
    for (const part of attrs.srcset.split(',')) references.push({ url: part.trim().split(/\s+/)[0], page });
  }
  for (const child of node.childNodes ?? []) walk(child, page);
}

for (const file of await readdir(dist, { recursive: true })) {
  if (!file.endsWith('.html')) continue;
  const suffix = file.replace(/(^|\/)index\.html$/, '$1');
  const page = { file, url: new URL(base + '/' + suffix, site), ids: new Set() };
  pages.set('/' + file, page);
  walk(parse(await readFile(new URL(file, dist), 'utf8')), page);
}

let local = 0;
for (const { url, page } of references) {
  const target = new URL(url, page.url);
  if (target.origin !== page.url.origin) continue;
  const path = decodeURIComponent(target.pathname);
  assert(path.startsWith(base + '/'), `${page.file} escapes the Pages base: ${url}`);
  const suffix = path.slice(base.length);
  const resolved = suffix.endsWith('/') ? suffix + 'index.html' : suffix;
  const filename = resolve(directory, '.' + resolved);
  assert((await stat(filename).catch(() => null))?.isFile(), `${page.file} has a missing target: ${url}`);
  if (target.hash && pages.has(resolved)) {
    const id = decodeURIComponent(target.hash.slice(1));
    assert(pages.get(resolved).ids.has(id), `${page.file} has a missing anchor: ${url}`);
  }
  local++;
}

for (const filename of [
  'cache-settings.plist',
  'jcds-asset-cache-background-services.mobileconfig',
  'jcds-asset-cache-settings.mobileconfig',
]) {
  const expected = await readFile(new URL('../src/examples/' + filename, import.meta.url), 'utf8');
  const built = await readFile(new URL('downloads/' + filename, dist), 'utf8');
  assert.equal(built, expected, filename);
}
assert((await stat(new URL('pagefind/pagefind.js', dist))).isFile(), 'Pagefind index missing');
assert(diagrams >= 4, `Expected at least four rendered diagrams, found ${diagrams}`);
assert(canonical >= pages.size - 1, 'Expected canonical URLs on the published guides');
console.log(`Validated ${pages.size} HTML pages, ${local} local references, ${diagrams} SVG diagrams, and three configuration downloads.`);
