import type { MetadataRoute } from "next";
import { siteUrl } from "@/lib/shared";
import { source } from "@/lib/source";

export const dynamic = "force-static";

export default function sitemap(): MetadataRoute.Sitemap {
  return [
    { url: `${siteUrl}/` },
    // Pages are served with a trailing slash; see next.config.mjs.
    ...source.getPages().map((page) => ({ url: `${siteUrl}${page.url}/` })),
  ];
}
