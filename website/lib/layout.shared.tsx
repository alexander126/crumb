import type { BaseLayoutProps } from "fumadocs-ui/layouts/shared";
import { Brand } from "@/components/brand";
import { marketingUrl } from "@/lib/shared";

export function baseOptions(): BaseLayoutProps {
  return {
    nav: { title: <Brand /> },
    githubUrl: "https://github.com/crumbsdk/crumb",
    links: [
      { text: "Quickstarts", url: "/docs" },
      { text: "Release status", url: "/docs/releases" },
      { text: "Crumb website", url: marketingUrl, external: true },
    ],
  };
}
