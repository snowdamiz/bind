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

// The app's sidebar, which the site may not import. src/lib/areas.test.ts keeps the two equal.
export const AREAS = [
  { slug: "dashboards", label: "Dashboards", icon: dashboards },
  { slug: "logs", label: "Logs", icon: logs },
  { slug: "events", label: "Events", icon: events },
  { slug: "registry", label: "Registry", icon: registry },
  { slug: "drift", label: "Drift", icon: drift },
  { slug: "suggestions", label: "Suggestions", icon: suggestions },
  { slug: "chat", label: "Chat", icon: chat },
  { slug: "alerts", label: "Alerts", icon: alerts },
  { slug: "changelog", label: "Changelog", icon: changelog },
  { slug: "settings", label: "Settings", icon: settings },
] as const;

export type Area = (typeof AREAS)[number];
