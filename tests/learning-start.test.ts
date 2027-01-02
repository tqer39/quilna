import { afterEach, expect, test, vi } from "vitest";
import type { FeedArticle } from "../src/feed-parser";
import { startLearning } from "../src/learning-start";
import { documentSources } from "../src/source-document-store";

vi.mock("../src/source-document-store", () => ({ documentSources: vi.fn() }));
afterEach(() => vi.unstubAllGlobals());

const article = {
  url: "https://publisher.example.org/article",
  title: "架空の記事",
  published: null,
  content: {
    url: "https://moved.example.org/article",
    title: "架空の記事",
    text: "架空の本文",
    fetchedAt: "2026-01-01T00:00:00Z",
    document: { versionId: "架空の版" },
  },
} as unknown as FeedArticle;

async function sent() {
  const request = vi.fn<typeof fetch>(
    async () =>
      new Response(JSON.stringify({ id: "sample", outcome: "created" })),
  );
  vi.stubGlobal("fetch", request);
  await startLearning(article);
  return JSON.parse(request.mock.calls[0][1]?.body as string);
}

test("転送先が変わっても同じ記事と分かるよう、元の URL と転送先を別に送る", async () => {
  vi.mocked(documentSources).mockResolvedValue([]);
  expect(await sent()).toMatchObject({
    url: "https://publisher.example.org/article",
    contentUrl: "https://moved.example.org/article",
  });
});

test("更新日時を読めなくても、日時なしで始める", async () => {
  vi.mocked(documentSources).mockRejectedValue(Error("保存領域が壊れている"));
  expect(await sent()).toMatchObject({
    text: "架空の本文",
    lastModified: null,
  });
});
