import type { GetStaticPaths } from 'astro';
import settings from '../../examples/cache-settings.plist?raw';
import profile from '../../examples/jcds-cacher-pilot.mobileconfig?raw';

const examples = [
  { filename: 'cache-settings.plist', xml: settings },
  { filename: 'jcds-cacher-pilot.mobileconfig', xml: profile },
];

export const getStaticPaths = (() =>
  examples.map(({ filename, xml }) => ({
    params: { filename },
    props: { xml },
  }))) satisfies GetStaticPaths;

export function GET({ props }: { props: { xml: string } }) {
  return new Response(props.xml, { headers: { 'Content-Type': 'application/xml; charset=utf-8' } });
}
