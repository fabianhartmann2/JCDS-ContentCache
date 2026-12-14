import mdx from '@astrojs/mdx';
import { unified } from '@astrojs/markdown-remark';
import starlight from '@astrojs/starlight';
import { defineConfig } from 'astro/config';
import rehypeMermaid from 'rehype-mermaid';
import { basename, dirname, relative, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import { base, repository, site } from './site.config.mjs';

const content = fileURLToPath(new URL('./src/content/docs/', import.meta.url));
const examples = fileURLToPath(new URL('./src/examples/', import.meta.url));

// Keep relative file links readable in GitHub and map them to site routes at build time.
function linkSiteContent() {
  return function transform(tree, file) {
    function visit(node) {
      if (node.type === 'link' && !/^(?:[a-z][a-z0-9+.-]*:|[\/#])/i.test(node.url)) {
        const [path, fragment = ''] = node.url.split(/(?=#)/, 2);
        const destination = resolve(dirname(file.path), path);
        if (destination.startsWith(content) && /\.mdx?$/.test(destination)) {
          const slug = relative(content, destination).split(sep).join('/')
            .replace(/(?:^|\/)index\.mdx?$/, '').replace(/\.mdx?$/, '');
          node.url = base + '/' + (slug ? slug + '/' : '') + fragment;
        } else if (destination.startsWith(examples)) {
          const filename = basename(destination);
          node.data = { ...node.data, hProperties: { download: filename } };
          node.url = base + '/downloads/' + filename;
        }
      }
      for (const child of node.children ?? []) visit(child);
    }
    visit(tree);
  };
}

function scrollableTables() {
  return function transform(tree) {
    function wrap(parent) {
      if (!parent.children) return;
      parent.children = parent.children.map((node) => {
        if (node.type === 'element' && node.tagName === 'table') {
          return {
            type: 'element',
            tagName: 'div',
            properties: { className: ['table-scroll'], tabIndex: 0, role: 'region', ariaLabel: 'Scrollable table' },
            children: [node],
          };
        }
        wrap(node);
        return node;
      });
    }
    wrap(tree);
  };
}

// Use Starlight's selected theme for diagrams, including manual theme changes.
function themeMermaidImages() {
  return function transform(tree) {
    function visit(node) {
      if (node.type === 'element' && node.tagName === 'picture') {
        const [source, light] = node.children;
        if (source?.properties?.id?.startsWith('mermaid-dark-') && light?.tagName === 'img') {
          const { height, srcset, width } = source.properties;
          light.properties.className = ['diagram-light'];
          node.tagName = 'div';
          node.properties = { className: ['diagram-scroll'], tabIndex: 0, role: 'region', ariaLabel: light.properties.title };
          node.children = [
            light,
            {
              type: 'element',
              tagName: 'img',
              properties: {
                alt: light.properties.alt,
                className: ['diagram-dark'],
                height,
                src: srcset,
                width,
              },
              children: [],
            },
          ];
          return;
        }
      }
      for (const child of node.children ?? []) visit(child);
    }
    visit(tree);
  };
}

export default defineConfig({
  site,
  base: base || '/',
  output: 'static',
  trailingSlash: 'always',
  devToolbar: { enabled: false },
  markdown: {
    processor: unified({
      remarkPlugins: [linkSiteContent],
      rehypePlugins: [scrollableTables, [rehypeMermaid, { strategy: 'img-svg', dark: true }], themeMermaidImages],
    }),
  },
  integrations: [
    starlight({
      title: 'JCDS Asset Cache',
      description: 'Set up and operate a local HTTPS cache for Jamf Cloud Distribution Service packages.',
      logo: { src: './src/assets/app-icon.png' },
      favicon: '/favicon.png',
      social: [{ icon: 'github', label: 'GitHub repository', href: repository }],
      editLink: { baseUrl: repository + '/edit/main/website/' },
      customCss: ['./src/styles/site.css'],
      components: { Hero: './src/components/HomeHero.astro' },
      sidebar: [
        { label: 'Start here', items: ['start/getting-started'] },
        { label: 'Deploy', items: ['deploy/jamf', 'deploy/tls'] },
        { label: 'Operate', items: ['operate/cache', 'operate/monitoring', 'operate/troubleshooting', 'operate/uninstall'] },
        { label: 'Reference', items: ['reference/configuration', 'reference/http-cli'] },
        { label: 'Understand and contribute', items: [
          'understand/architecture',
          'understand/security',
          'releases/0-5-33-rc-2',
          'contribute',
        ] },
      ],
    }),
    mdx(),
  ],
});
