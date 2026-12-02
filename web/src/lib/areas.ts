import dashboards from "lucide-static/icons/layout-dashboard.svg?raw";
import logs from "lucide-static/icons/scroll-text.svg?raw";
import events from "lucide-static/icons/shapes.svg?raw";
import registry from "lucide-static/icons/list-tree.svg?raw";
import drift from "lucide-static/icons/git-compare.svg?raw";
import suggestions from "lucide-static/icons/lightbulb.svg?raw";
import chat from "lucide-static/icons/message-square.svg?raw";
import alerts from "lucide-static/icons/bell.svg?raw";
import changelog from "lucide-static/icons/history.svg?raw";
import settings from "lucide-static/icons/settings.svg?raw";

export const AREAS = [
  { slug: "dashboards", label: "Dashboards", icon: dashboards, summary: "Pages of charts and tables that agents build from your events." },
  { slug: "logs", label: "Logs", icon: logs, summary: "Search, filter and tail every log line." },
  { slug: "events", label: "Events", icon: events, summary: "The typed event catalog: fields, volume and lineage." },
  { slug: "registry", label: "Registry", icon: registry, summary: "Templates and parser specs, and the review queue." },
  { slug: "drift", label: "Drift", icon: drift, summary: "Log changes found in pull requests and pushes." },
  { slug: "suggestions", label: "Suggestions", icon: suggestions, summary: "Rewrites for messy log statements and proposed dashboard changes." },
  { slug: "chat", label: "Chat", icon: chat, summary: "Ask questions and save the answers to a page." },
  { slug: "alerts", label: "Alerts", icon: alerts, summary: "Rules, open incidents, history and silences." },
  { slug: "changelog", label: "Changelog", icon: changelog, summary: "What agents and people changed, and why." },
  { slug: "settings", label: "Settings", icon: settings, summary: "Retention, redaction, keys, repos and access." },
] as const;

type Area = (typeof AREAS)[number];
export type AreaSlug = Area["slug"];

export const DEFAULT_AREA: AreaSlug = "dashboards";
export const AREA_SLUGS: AreaSlug[] = AREAS.map((area) => area.slug);

export function findArea(slug: string | undefined): Area | undefined {
  return AREAS.find((area) => area.slug === slug);
}
