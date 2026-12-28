// Only has to compile, see "test:types" in package.json. Each `@ts-expect-error` is an error if there is none.
import { chromium, expect, ExpectationError, LoupeError, TimeoutError } from "loupe-client";
import type { Browser, BrowserContext, Locator, Page, StorageState } from "loupe-client";

type Same<A, B> = (<T>() => T extends A ? 1 : 2) extends <T>() => T extends B ? 1 : 2 ? true : false;
const same = <A, B>(_: Same<A, B>): void => {};

export async function everything(): Promise<void> {
  const browser: Browser = await chromium.launch({ executablePath: "chrome", args: ["--lang=de"], timeout: 1, chromiumSandbox: false, headless: true, transport: "pipe" });
  await chromium.launch({ loupePath: ["node", "mock.js"], failureScreenshots: true });
  // @ts-expect-error
  await chromium.launch({ headless: false });
  await chromium.connectOverCDP("http://127.0.0.1:9222", { timeout: 5 });
  const context: BrowserContext = await browser.newContext({ storageState: "state.json", viewport: null, baseURL: "http://a/" });
  const state: StorageState = await context.storageState({ path: "state.json" });
  await browser.newPage({ storageState: state, viewport: { width: 1, height: 2 } });
  await context.addCookies([{ name: "a", value: "b", url: "http://a/" }, ...(await context.cookies()).map(({ name, value, domain, path }) => ({ name, value, domain, path }))]);
  await context.clearCookies();
  context.setDefaultTimeout(5);
  const contexts: BrowserContext[] = browser.contexts();
  const pages: Page[] = contexts[0]!.pages();

  const page = await context.newPage();
  const nothing: null = await page.goto("/", { waitUntil: "domcontentloaded", timeout: 0 });
  // @ts-expect-error
  await page.goto("/", { waitUntil: "networkidle" });
  const url: string = page.url();
  const texts: string[] = [await page.title(), await page.content()];
  const sum = await page.evaluate(({ a, b }) => a + b, { a: 1, b: 2 });
  same<typeof sum, number>(true);
  const late = await page.evaluate(async () => "x");
  same<typeof late, string>(true);
  const typed = await page.evaluate<number[]>("[1]");
  same<typeof typed, number[]>(true);
  await page.waitForFunction((limit) => limit > 1, 2, { timeout: 1 });
  await page.waitForFunction("window.ready", undefined, { timeout: 1 });
  const image = await page.screenshot({ path: "a.png", timeout: 1 });
  same<typeof image, Uint8Array>(true);
  // @ts-expect-error
  await page.screenshot({ fullPage: true });
  const found: Locator = await page.waitForSelector("#a", { state: "attached" });
  const gone: null = await page.waitForSelector("#a", { state: "hidden" });
  await page.waitForURL(/a$/, { timeout: 1 });
  await page.waitForURL("**/a");
  await page.setViewportSize({ width: 1, height: 1 });
  page.setDefaultTimeout(1);

  await page.click("a", { timeout: 1 });
  await page.fill("a", "b");
  await page.press("a", "Enter");
  await page.check("a");
  await page.uncheck("a");
  await page.selectOption("a", ["b", { label: "c" }]);
  const shortcuts: [string, string, boolean] = [await page.textContent("a"), await page.inputValue("a"), await page.isVisible("a")];

  const save: Locator = page.getByRole("button", { name: "Save", exact: true }).first().last().nth(0);
  // @ts-expect-error
  page.getByRole("button", { name: /Save/ });
  await page.getByText("a").waitFor({ state: "detached", timeout: 1 });
  await page.getByLabel("a", { exact: true }).fill("b");
  await page.getByTestId("a").selectOption(null);
  const count: number = await page.locator("li").count();

  await page.route("**/api", async (route, request) => {
    same<ReturnType<typeof request.postData>, string | null>(true);
    if (request.method() === "GET") await route.fulfill({ status: 200, json: { a: 1 }, headers: { "x-a": request.headers()["b"] ?? "" } });
    else if (request.resourceType() === "image") await route.abort("blockedbyclient");
    else await route.continue({ url: request.url(), postData: new Uint8Array(1) });
    // @ts-expect-error
    await route.abort("nonsense");
  });
  await page.unroute("**/api");

  await expect(save).toBeVisible();
  await expect(save).not.toBeHidden({ timeout: 1 });
  await expect(save).toHaveText(/a/);
  await expect(save).toContainText("a");
  await expect(save).toHaveValue("a");
  await expect(page).not.toHaveURL("**/a");
  // @ts-expect-error
  await expect(page).toBeVisible();
  await page.close();
  await browser.close();
  try {
    throw new TimeoutError();
  } catch (error) {
    if (error instanceof ExpectationError || error instanceof LoupeError) texts.push(error.kind, error.detail, error.name);
  }
  void [pages, nothing, url, found, gone, shortcuts, count];
}
