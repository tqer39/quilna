import { expect, test, type Page } from "@playwright/test";
// @ts-expect-error 型宣言のないサーバーの取得処理を、そのまま転送の確認に使う。
import { fetchPublicFeed } from "../../server/feed-fetch.mjs";

const base = "https://publisher.example.org";
const png =
  "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAwAAAAICAIAAABChommAAAAEElEQVR42mNgYGggAo14RQCSvTABZlb4tQAAAABJRU5ErkJggg==";
const stored = /^data:image\/webp;base64,/;
type ThumbnailRequest = { url: string; image?: boolean; icon?: boolean };

/** 一覧に使うRSSを配信し、画像の要求だけをテストごとの応答に渡す。 */
async function open(
  page: Page,
  images: string[],
  image: (url: string) => Promise<{ status?: number; json: unknown }>,
) {
  // 直接の接続が残っていても外部へは出さず、記録だけする。
  const direct: string[] = [];
  await page.route(/^https:\/\//, (route) => {
    direct.push(route.request().url());
    return route.abort();
  });
  const xml = `<rss><channel><title>配信元</title>${images
    .map(
      (url, i) =>
        `<item><guid>${i}</guid><title>記事${i}</title><description>概要</description>${url ? `<enclosure type="image/png" url="${url}"/>` : ""}</item>`,
    )
    .join("")}</channel></rss>`;
  await page.route("**/api/feeds/fetch", async (route) => {
    const body = route.request().postDataJSON() as ThumbnailRequest;
    if (body.icon) return route.fulfill({ status: 502, json: {} });
    return route.fulfill(
      body.image
        ? await image(body.url)
        : { json: { url: base + "/rss", xml } },
    );
  });
  await page.goto("/?view=feeds");
  await page.getByLabel("サイト・RSSのURL").fill(base + "/rss");
  await page
    .getByRole("button", { name: "フィードを探す", exact: true })
    .click();
  await page.getByRole("button", { name: "登録して読む", exact: true }).click();
  const rows = page.locator(".rss-article-list > li");
  await expect(rows).toHaveCount(Math.min(50, images.length));
  return { rows, direct };
}
const thumbnails = ".rss-story-thumbnail img";

test("画像がある記事と画像がない記事は同じ左端に見出しが並ぶ", async ({
  page,
}) => {
  let missing = true;
  const { rows, direct } = await open(
    page,
    [base + "/cover.png", "", base + "/missing.png"],
    async (url) =>
      url.endsWith("/missing.png") && missing
        ? { status: 404, json: { error: "source-unavailable" } }
        : { json: { url, image: png } },
  );
  const row = (name: string) => rows.filter({ hasText: name });
  await row("記事0").scrollIntoViewIfNeeded();
  await expect(row("記事0").locator(thumbnails)).toHaveAttribute("src", stored);
  await row("記事2").scrollIntoViewIfNeeded();
  // 取れない画像は、画像のない記事と同じ空欄にする。
  await expect(row("記事1").locator(".rss-story-thumbnail > *")).toHaveCount(0);
  await expect(row("記事2").locator(".rss-story-thumbnail > *")).toHaveCount(0);
  const positions = await rows.evaluateAll((nodes) =>
    nodes.map((node) => ({
      title: node.querySelector(".rss-article-title")!.getBoundingClientRect()
        .left,
      slot: node.querySelector(".rss-story-thumbnail")!.getBoundingClientRect()
        .right,
    })),
  );
  for (const item of positions) {
    expect(item.title).toBe(positions[0].title);
    expect(item.slot).toBeLessThan(item.title);
  }
  missing = false;
  await page.reload();
  await row("記事2").scrollIntoViewIfNeeded();
  await expect(row("記事2").locator(thumbnails)).toHaveAttribute("src", stored);
  expect(direct).toEqual([]);
});

test("X以外からXへ転送される画像でも、一覧からXへ接続しない", async ({
  page,
}) => {
  const connected: string[] = [];
  const { rows, direct } = await open(
    page,
    [base + "/redirect.png", "https://x.com/example.png", base + "/cover.png"],
    async (url) => {
      // 実際の取得処理に転送をたどらせ、通信の部分だけを差し替える。
      try {
        return {
          json: await fetchPublicFeed(url, {
            allowImage: true,
            resolve: async () => [{ address: "1.1.1.1", family: 4 }],
            send: async (target: URL) => {
              connected.push(target.href);
              return target.pathname === "/redirect.png"
                ? { redirect: "https://x.com/example.png" }
                : { image: png };
            },
          }),
        };
      } catch (error) {
        return { status: 422, json: { error: (error as Error).message } };
      }
    },
  );
  await rows.nth(2).scrollIntoViewIfNeeded();
  await expect(
    rows.filter({ hasText: "記事2" }).locator(thumbnails),
  ).toHaveAttribute("src", stored);
  await rows.nth(0).scrollIntoViewIfNeeded();
  await expect.poll(() => connected.length).toBe(2);
  await expect(page.locator(thumbnails)).toHaveCount(1);
  expect([...connected].sort()).toEqual([
    base + "/cover.png",
    base + "/redirect.png",
  ]);
  expect(direct).toEqual([]);
});

test("サムネイルは見えている行だけを同時2件まで取得し、一度取得した画像を使い回す", async ({
  page,
}) => {
  const requested: string[] = [];
  let active = 0,
    peak = 0;
  const { rows } = await open(
    page,
    Array.from({ length: 50 }, (_, i) => `${base}/${i}.png`),
    async (url) => {
      requested.push(url);
      peak = Math.max(peak, ++active);
      await new Promise((resolve) => setTimeout(resolve, 60));
      active--;
      return { json: { url, image: png } };
    },
  );
  const visible = () =>
    rows.evaluateAll(
      (nodes) =>
        nodes.filter((node) => {
          const box = node
            .querySelector(".rss-story-thumbnail")!
            .getBoundingClientRect();
          return box.bottom > 0 && box.top < innerHeight;
        }).length,
    );
  await page.evaluate(() => scrollTo(0, 0));
  await expect
    .poll(async () => (await page.locator(thumbnails).count()) >= (await visible()))
    .toBe(true);
  expect(requested.length).toBeLessThan(25);
  expect(peak).toBe(2);
  await rows.last().scrollIntoViewIfNeeded();
  await expect(rows.last().locator(thumbnails)).toHaveAttribute("src", stored);
  const count = requested.length;
  expect(count).toBeLessThan(50);
  // 記事を開いて一覧へ戻っても、取得済みの画像は再要求しない。
  await rows.last().locator(".rss-article-title").click();
  await page.goBack();
  await expect(rows.last().locator(thumbnails)).toHaveAttribute("src", stored);
  expect(new Set(requested).size).toBe(requested.length);
});

test("取得回数の上限に達したら間を置き、見えている画像の取得を再開する", async ({
  page,
}) => {
  await page.clock.install();
  let requests = 0;
  const { rows } = await open(page, [base + "/cover.png"], async (url) =>
    ++requests === 1
      ? { status: 429, json: { status: "rate-limit" } }
      : { json: { url, image: png } },
  );
  await expect.poll(() => requests).toBe(1);
  await expect(page.locator(thumbnails)).toHaveCount(0);
  await page.clock.runFor(11_000);
  await expect(rows.locator(thumbnails)).toHaveAttribute("src", stored);
  expect(requests).toBe(2);
});

test("続けて上限に達したら、最後の応答から数えて休む", async ({ page }) => {
  // 2件とも最初から見える高さにする。
  await page.setViewportSize({ width: 1000, height: 1600 });
  await page.clock.install();
  let requests = 0,
    limited = 0;
  page.on("response", (response) => {
    if (response.status() === 429) limited++;
  });
  await open(page, [base + "/a.png", base + "/b.png"], async (url) => {
    requests++;
    if (requests > 2) return { json: { url, image: png } };
    if (requests === 2) await new Promise((done) => setTimeout(done, 1_500));
    return { status: 429, json: { status: "rate-limit" } };
  });
  await expect.poll(() => limited).toBe(2);
  await page.clock.runFor(9_000);
  expect(requests).toBe(2);
  await page.clock.runFor(2_000);
  await expect(page.locator(thumbnails)).toHaveCount(2);
});

test("ページを送ったら、前のページのサムネイルを監視し続けない", async ({
  page,
}) => {
  await page.addInitScript(() => {
    const observed = new Set<Element>();
    (window as unknown as { observed: Set<Element> }).observed = observed;
    const { observe, unobserve } = IntersectionObserver.prototype;
    IntersectionObserver.prototype.observe = function (node) {
      if (node.classList.contains("rss-story-thumbnail")) observed.add(node);
      observe.call(this, node);
    };
    IntersectionObserver.prototype.unobserve = function (node) {
      observed.delete(node);
      unobserve.call(this, node);
    };
  });
  const { rows } = await open(
    page,
    Array.from({ length: 60 }, (_, i) => `${base}/${i}.png`),
    async (url) => ({ json: { url, image: png } }),
  );
  await page.getByRole("button", { name: "次の50件", exact: true }).click();
  await expect(rows).toHaveCount(10);
  expect(
    await page.evaluate(
      () =>
        [
          ...(window as unknown as { observed: Set<Element> }).observed,
        ].filter((node) => !node.isConnected).length,
    ),
  ).toBe(0);
});

for (const move of ["スクロール", "ページの切り替え"])
  test(`遅い画像を待つ間に${move}をしたら、取り消して新しい行をすぐ取得する`, async ({
    page,
  }) => {
    const requested: string[] = [];
    let slow = true;
    const { rows } = await open(
      page,
      Array.from({ length: 60 }, (_, i) => `${base}/${i}.png`),
      async (url) => {
        requested.push(url);
        // 応答しないまま、画面側の取り消しだけで枠が空くことを確かめる。
        if (slow) await new Promise(() => {});
        return { json: { url, image: png } };
      },
    );
    await page.evaluate(() => scrollTo(0, 0));
    await expect.poll(() => requested.length).toBeGreaterThanOrEqual(2);
    await page.waitForTimeout(300);
    const held = requested.slice(-2);
    slow = false;
    if (move === "スクロール") await rows.last().scrollIntoViewIfNeeded();
    else
      await page
        .getByRole("button", { name: "次の50件", exact: true })
        .click();
    if (move !== "スクロール") {
      await expect(rows).toHaveCount(10);
      await rows.last().scrollIntoViewIfNeeded();
    }
    await expect(rows.last().locator(thumbnails)).toHaveAttribute(
      "src",
      stored,
      { timeout: 3_000 },
    );
    if (move !== "スクロール")
      await page
        .getByRole("button", { name: "前の50件", exact: true })
        .click();
    // 取り消しは失敗として覚えず、再び見えたら取り直す。
    for (const url of held) {
      const name = `記事${/(\d+)\.png$/.exec(url)![1]}`;
      const row = rows.filter({
        has: page.getByRole("button", { name, exact: true }),
      });
      await row.scrollIntoViewIfNeeded();
      await expect(row.locator(thumbnails)).toHaveAttribute("src", stored, {
        timeout: 3_000,
      });
      expect(requested.filter((item) => item === url)).toHaveLength(2);
    }
  });

test("一覧を一気に送っても、通り過ぎた行の画像は要求しない", async ({
  page,
}) => {
  const requested: string[] = [];
  let release = () => {};
  const gate = new Promise<void>((resolve) => (release = resolve));
  const { rows } = await open(
    page,
    Array.from({ length: 50 }, (_, i) => `${base}/${i}.png`),
    async (url) => {
      requested.push(url);
      await gate;
      return { json: { url, image: png } };
    },
  );
  await expect.poll(() => requested.length).toBeGreaterThanOrEqual(2);
  await page.waitForTimeout(300);
  const before = requested.length;
  await page.evaluate(async () => {
    const end = document.documentElement.scrollHeight;
    for (let top = 0; top < end; top += 200) {
      scrollTo(0, top);
      await new Promise((done) => requestAnimationFrame(done));
    }
  });
  release();
  await rows.last().scrollIntoViewIfNeeded();
  await expect(rows.last().locator(thumbnails)).toHaveAttribute("src", stored);
  expect(requested.length - before).toBeLessThan(20);
});

/** 取得処理だけを読み込み、応答の時点と見える行をページ内で直接決める。 */
async function loader(page: Page, count: number) {
  await page.route("**/__thumbnail_loader", (route) =>
    route.fulfill({ contentType: "text/html", body: "<!doctype html>" }),
  );
  await page.goto("/__thumbnail_loader");
  await page.evaluate(
    async ({ count, png }) => {
      const requests: string[] = [],
        release: (() => void)[] = [];
      window.fetch = (_input, init) =>
        new Promise((resolve, reject) => {
          requests.push(JSON.parse(String(init!.body)).url);
          init!.signal!.addEventListener("abort", () =>
            reject(init!.signal!.reason),
          );
          release.push(() =>
            resolve(new Response(JSON.stringify({ image: png }))),
          );
        });
      const path = "/src/article-thumbnail-loader.ts";
      const { loadThumbnail } = await import(path);
      const hosts = Array.from({ length: count }, (_, i) => {
        const host = document.createElement("span");
        host.style.cssText = "display:none;width:20px;height:20px";
        document.body.append(host);
        loadThumbnail(host, `https://publisher.example.org/${i}.png`);
        return host;
      });
      const show = (...indexes: number[]) =>
        hosts.forEach((host, i) => {
          host.style.display = indexes.includes(i) ? "inline-block" : "none";
        });
      Object.assign(window, { loader: { requests, release, hosts, show } });
    },
    { count, png },
  );
}
type Loader = {
  requests: string[];
  release: (() => void)[];
  hosts: HTMLElement[];
  show: (...indexes: number[]) => void;
};

test("表示が変わり続ける間は、別の取得が終わっても次の取得を始めない", async ({
  page,
}) => {
  await loader(page, 24);
  const moving = await page.evaluate(async () => {
    const { requests, release, show } = (
      window as unknown as { loader: Loader }
    ).loader;
    const wait = (ms: number) => new Promise((done) => setTimeout(done, ms));
    show(0, 1);
    while (requests.length < 2) await wait(10);
    for (let i = 0; i < 20; i++) {
      show(i + 2, i + 3);
      await wait(20);
      release.shift()?.();
    }
    return requests.length;
  });
  expect(moving).toBe(2);
  const requests = await page.evaluate(async () => {
    const { requests, release, hosts } = (
      window as unknown as { loader: Loader }
    ).loader;
    const wait = (ms: number) => new Promise((done) => setTimeout(done, ms));
    while (requests.length < 4) await wait(10);
    for (const done of release.splice(0)) done();
    while (!hosts[21].firstChild || !hosts[22].firstChild) await wait(10);
    return requests;
  });
  // 止まった時点で見えている2件だけを取得する。
  expect(requests.slice(2)).toEqual([base + "/21.png", base + "/22.png"]);
});

test("表示が落ち着いていれば、取得が終わるとすぐ次の取得を始める", async ({
  page,
}) => {
  await loader(page, 12);
  const typical = await page.evaluate(async () => {
    const { requests, release, show } = (
      window as unknown as { loader: Loader }
    ).loader;
    const wait = (ms: number) => new Promise((done) => setTimeout(done, ms));
    show(...Array.from({ length: 12 }, (_, i) => i));
    while (requests.length < 2) await wait(5);
    await wait(150);
    const gaps: number[] = [];
    while (requests.length < 12) {
      const before = requests.length,
        start = performance.now();
      release.shift()!();
      while (requests.length === before) await wait(1);
      gaps.push(performance.now() - start);
    }
    // 端末の一時的な遅れを除くため、中央の値で比べる。
    return gaps.sort((a, b) => a - b)[Math.floor(gaps.length / 2)];
  });
  expect(typical).toBeLessThan(80);
});
