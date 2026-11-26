const SLUG = /^[a-z0-9]+(-[a-z0-9]+)*$/;

const RESERVED = {
  org: new Set(["login", "new", "account"]),
  project: new Set(["settings"]),
} as const;

export type SlugKind = keyof typeof RESERVED;

export function slugify(name: string): string {
  return name
    .normalize("NFKD")
    .replace(/[̀-ͯ]/g, "")
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "");
}

export function slugProblem(kind: SlugKind, slug: string): string | null {
  if (slug === "") return "Enter a URL name.";
  if (!SLUG.test(slug)) return "Use lowercase letters, digits and single hyphens, with no hyphen at either end.";
  if (RESERVED[kind].has(slug)) return `“${slug}” is taken by a page of the app. Choose another.`;
  return null;
}

const PERSONAL_MAIL = new Set([
  "gmail.com",
  "googlemail.com",
  "outlook.com",
  "hotmail.com",
  "live.com",
  "yahoo.com",
  "icloud.com",
  "me.com",
  "proton.me",
  "protonmail.com",
  "fastmail.com",
  "hey.com",
  "aol.com",
  "gmx.com",
  "yandex.com",
]);

const SECOND_LEVEL = new Set(["co", "com", "org", "net", "ac", "gov", "edu"]);

function companyLabel(domain: string): string | undefined {
  const labels = domain.split(".");
  const tld = labels.at(-1) ?? "";
  const below = labels.at(-2) ?? "";
  return tld.length === 2 && SECOND_LEVEL.has(below) && labels.length > 2 ? labels.at(-3) : labels.at(-2);
}

function titleCase(word: string): string {
  return word.charAt(0).toUpperCase() + word.slice(1);
}

export function suggestNames(user: { email: string; displayName: string }): { org: string; project: string } {
  const [local = "", domain = ""] = user.email.toLowerCase().split("@");
  const company = companyLabel(domain);
  if (company && !PERSONAL_MAIL.has(domain)) {
    const org = company.split("-").map(titleCase).join(" ");
    return { org, project: `${org} app` };
  }
  const person = user.displayName === user.email ? local : user.displayName;
  return { org: person, project: "My app" };
}

const LABEL = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;

export function labelProblem(value: string): string | null {
  if (value === "") return "Enter a name.";
  if (!LABEL.test(value)) return "Use letters, digits, dots, hyphens and underscores, starting with a letter or digit.";
  return null;
}
