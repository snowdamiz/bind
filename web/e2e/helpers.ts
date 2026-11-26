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
