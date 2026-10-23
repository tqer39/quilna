import { test, expect } from "@playwright/test";
import { nativeLoginPage } from "../../workers/native-login-page.mjs";

for (const fails of [false, true]) {
  test(`native login landing page ${fails ? "refuses an unexpected authorization host" : "starts the bound flow under its CSP"}`, async ({
    page,
  }, info) => {
    const binding = { challenge: "c".repeat(43), state: "s".repeat(43) };
    const rendered = nativeLoginPage(binding),
      html = await rendered.text();
    const responseHeaders: Record<string, string> = {};
    rendered.headers.forEach((value, key) => {
      responseHeaders[key] = value;
    });
    const posts: unknown[] = [];
    let unexpected = 0;
    await page.route("**/*", async (route) => {
      const request = route.request(),
        url = new URL(request.url());
      if (
        url.origin === "https://app.test" &&
        url.pathname === "/api/native/authorize"
      )
        return route.fulfill({
          status: 200,
          headers: responseHeaders,
          body: html,
        });
      if (
        url.origin === "https://app.test" &&
        url.pathname === "/api/auth/status"
      )
        return route.fulfill({
          json: { available: true, csrfToken: "dummy-only-browser-csrf" },
        });
      if (
        url.origin === "https://app.test" &&
        url.pathname === "/api/auth/start"
      ) {
        expect(request.method()).toBe("POST");
        expect(request.headers()["x-csrf-token"]).toBe(
          "dummy-only-browser-csrf",
        );
        posts.push(request.postDataJSON());
        return route.fulfill({
          json: {
            authorizationUrl: fails
              ? "https://unexpected.test/login"
              : "https://accounts.google.com/o/oauth2/v2/auth?state=offline-only",
          },
        });
      }
      if (!fails && url.origin === "https://accounts.google.com")
        return route.fulfill({
          contentType: "text/html",
          body: "<h1>Offline Google mock</h1>",
        });
      unexpected++;
      return route.abort();
    });
    await page.goto(
      "https://app.test/api/native/authorize?" + new URLSearchParams(binding),
    );
    await expect(page.getByRole("heading", { level: 1 })).toHaveText(
      "積み木テキスト",
    );
    const buttonBounds = await page.getByRole("button").boundingBox();
    expect(buttonBounds?.height).toBeGreaterThanOrEqual(44);
    await page.screenshot({
      path: info.outputPath("native-login.png"),
      fullPage: true,
    });
    await page
      .getByRole("button", { name: "Googleでアプリにログイン" })
      .click();
    if (fails) {
      await expect(page.getByRole("status")).toContainText(
        "ログインを開始できません",
      );
      await expect(page.getByRole("button")).toBeEnabled();
    } else
      await expect(page).toHaveURL(
        "https://accounts.google.com/o/oauth2/v2/auth?state=offline-only",
      );
    expect(posts).toEqual([{ native: binding }]);
    expect(unexpected).toBe(0);
  });
}
