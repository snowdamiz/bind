import { expect, type APIRequestContext, type Page } from "@playwright/test";

export function uniqueEmail(label: string): string {
  return `${label}-${Date.now()}-${Math.random().toString(36).slice(2, 8)}@example.com`;
}

export async function latestLink(request: APIRequestContext, email: string): Promise<string> {
  let url = "";
  await expect
    .poll(async () => {
      const mails = (await (await request.get(`/__fixture/outbox?to=${encodeURIComponent(email)}`)).json()) as { url: string }[];
      url = mails.at(-1)?.url ?? "";
      return url;
    }, { message: "the fixture outbox holds a sign-in link" })
    .not.toBe("");
  return url;
}

export async function signInWithGitHub(page: Page, path: string): Promise<void> {
  await page.goto(path);
  await page.getByRole("button", { name: "Continue with GitHub" }).click();
  await expect(page).not.toHaveURL(/\/login(\/|\?|$)/);
  await expect(page.getByRole("main")).toBeVisible();
}

export function switcher(page: Page) {
  return page.getByRole("button", { name: /switch project/ });
}

export function freshAccount(label: string): { email: string; org: string; orgSlug: string } {
  const slug = `${label}-${Math.random().toString(36).slice(2, 8)}`;
  const org = slug
    .split("-")
    .map((part) => part.charAt(0).toUpperCase() + part.slice(1))
    .join(" ");
  return { email: `founder+fresh@${slug}.dev`, org, orgSlug: slug };
}

export async function signInWithEmail(page: Page, request: APIRequestContext, email: string): Promise<void> {
  await page.goto("/login");
  await page.getByLabel("Work email").fill(email);
  await page.getByRole("button", { name: "Email me a sign-in link" }).click();
  await page.goto(await latestLink(request, email));
}

export function snippet(page: Page, label: string) {
  return page.getByRole("figure").filter({ has: page.getByRole("button", { name: `Copy ${label}` }) }).locator("pre");
}

// A new organization and project of its own, so tests that write log lines never share data.
export async function isolatedProject(page: Page, request: APIRequestContext, label: string): Promise<{ key: string; logsPath: string }> {
  const account = freshAccount(label);
  await signInWithEmail(page, request, account.email);
  await expect(page).toHaveURL("/new");
  await page.getByLabel("Project name").fill("Storefront");
  await page.getByRole("button", { name: "Create project" }).click();
  await page.getByRole("link", { name: "Connect later" }).click();
  await expect(page).toHaveURL(`/${account.orgSlug}/storefront/onboarding/install`);
  const key = /bsk_[0-9A-Za-z]{8}_[0-9A-Za-z]+/.exec((await snippet(page, "environment variable").textContent()) ?? "")?.[0];
  expect(key, "the install page shows a server key").toBeTruthy();
  return { key: key!, logsPath: `/${account.orgSlug}/storefront/logs` };
}
