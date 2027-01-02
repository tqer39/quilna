import { test, expect, type Page } from "@playwright/test";
import { readStarted, removeStarted } from "./learning-folder.mjs";

async function open(page: Page, url: string, imported = true, origin = "") {
  await page.addInitScript(() =>
    localStorage.setItem("quilna.feed.refresh.v1", "0"),
  );
  await page.route("**/api/collection", (r) =>
    r.fulfill({ status: 404, json: {} }),
  );
  // 本文の更新確認を外へ出さない。学習の API だけは本物の開発サーバーに届く。
  await page.route("**/api/feeds/fetch", (r) =>
    r.fulfill({ status: 502, json: { error: "fetch" } }),
  );
  await page.route("**/__learning", (r) =>
    r.fulfill({
      contentType: "text/html",
      body: "<!doctype html><title>Learning</title>",
    }),
  );
  await page.goto(`${origin}/__learning`);
  await page.evaluate(
    async ({ url, imported }) => {
      const path = "/src/feed-store.ts";
      const { openFeedLibrary } = await import(path);
      const db = await openFeedLibrary();
      await new Promise<void>((resolve, reject) => {
        const tx = db.transaction("articles", "readwrite");
        for (const [id, title, address] of [
          ["a", "架空の記事", url],
          ["b", "別の架空の記事", "https://publisher.example.org/second"],
        ])
          tx.objectStore("articles").put({
            id,
            title,
            url: address,
            feedUrl: "",
            published: "2026-10-29T00:00:00Z",
            fetchedAt: "2026-10-30T00:00:00Z",
            body: "架空の概要。",
            read: true,
            saved: true,
            ...(imported && {
              content: {
                text: "架空の本文。",
                title,
                url: address,
                language: "ja",
                fetchedAt: "2026-10-30T00:00:00Z",
                codeRanges: [],
              },
            }),
          });
        tx.oncomplete = () => resolve();
        tx.onerror = tx.onabort = () => reject(tx.error);
      });
      db.close();
    },
    { url, imported },
  );
  await page.goto(`${origin}/?view=feeds`);
  await page.getByRole("button", { name: "架空の記事", exact: true }).click();
}
const start = (page: Page) =>
  page.getByRole("button", { name: "この記事で学ぶ", exact: true });
const status = (page: Page) => page.locator("#rss-start-learning-status");

test("同じ版で 2 回押しても、学習記録は 1 件のまま", async ({
  page,
}, testInfo) => {
  const slug = `start-${testInfo.project.name}-${crypto.randomUUID().slice(0, 8)}`;
  try {
    await open(page, `https://publisher.example.org/${slug}`);
    await start(page).click();
    // ディスクが混んでいると、本文と記録の同期に数秒かかる。
    await expect(status(page)).toContainText("学習記録を作りました", {
      timeout: 15_000,
    });
    await start(page).focus();
    await page.keyboard.press("Enter");
    await expect(status(page)).toContainText("すでにあります");
    await expect(start(page)).toBeFocused();
    // 読み込み直しても、同じ版なら増えない。
    await page.reload();
    await start(page).click();
    await expect(status(page)).toContainText("すでにあります");
    expect(readStarted(slug)).toEqual([
      [{ publishedAt: "2026-10-29T00:00:00.000Z", text: "架空の本文。" }],
    ]);
    expect(
      await page.evaluate(
        () =>
          document.documentElement.scrollWidth <=
          document.documentElement.clientWidth,
      ),
    ).toBe(true);
    await page.screenshot({ path: testInfo.outputPath("learning-start.png") });
  } finally {
    removeStarted(slug);
  }
});

test("X の記事は理由を伝えて断る", async ({ page }) => {
  await open(page, "https://x.com/example/status/1");
  await start(page).click();
  await expect(status(page)).toContainText("Xは自動アクセスを禁じている");
  await expect(start(page)).toBeEnabled();
});

test("本文を取り込んでいない記事には、ボタンを出さない", async ({ page }) => {
  await open(page, "https://publisher.example.org/not-imported", false);
  await expect(page.locator("#rss-save-article")).toBeVisible();
  await expect(start(page)).toHaveCount(0);
});

test("localhost で開いていれば、127.0.0.1 で開くよう案内する", async ({
  page,
  baseURL,
}) => {
  await open(
    page,
    "https://publisher.example.org/localhost",
    true,
    baseURL!.replace("127.0.0.1", "localhost"),
  );
  await start(page).click();
  await expect(status(page)).toContainText(`${baseURL} で開き直して`);
});

test("別の記事を処理している間は、押せない理由を出す", async ({ page }) => {
  await open(page, "https://publisher.example.org/first");
  let finish = () => {};
  const finished = new Promise<void>((resolve) => (finish = resolve));
  let requests = 0;
  await page.route("**/api/learning/start", async (route) => {
    requests++;
    await finished;
    await route.fulfill({
      json: { id: "sample", outcome: "created", git: null },
    });
  });
  await start(page).click();
  await expect(status(page)).toContainText("学習記録を作っています");
  await page.getByRole("button", { name: "← 記事一覧へ" }).first().click();
  await page
    .getByRole("button", { name: "別の架空の記事", exact: true })
    .click();
  await expect(status(page)).toContainText(
    "ほかの記事の学習記録を作っています",
  );
  // aria-disabled の間、click は有効になるのを待つので、キーボードで押す。
  await start(page).press("Enter");
  expect(requests).toBe(1);
  finish();
  await expect(status(page)).toHaveCount(0);
  await start(page).click();
  await expect(status(page)).toContainText("学習記録を作りました");
  expect(requests).toBe(2);
});
