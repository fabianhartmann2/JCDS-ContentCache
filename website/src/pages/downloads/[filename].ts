import type { GetStaticPaths } from 'astro';
import settings from '../../examples/cache-settings.plist?raw';
import backgroundProfile from '../../examples/jcds-asset-cache-background-services.mobileconfig?raw';
import settingsProfile from '../../examples/jcds-asset-cache-settings.mobileconfig?raw';

const examples = [
  { filename: 'cache-settings.plist', xml: settings },
  { filename: 'jcds-asset-cache-background-services.mobileconfig', xml: backgroundProfile },
  { filename: 'jcds-asset-cache-settings.mobileconfig', xml: settingsProfile },
];

export const getStaticPaths = (() =>
  examples.map(({ filename, xml }) => ({
    params: { filename },
    props: { xml },
  }))) satisfies GetStaticPaths;

export function GET({ props }: { props: { xml: string } }) {
  return new Response(props.xml, { headers: { 'Content-Type': 'application/xml; charset=utf-8' } });
}
