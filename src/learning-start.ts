import type { FeedArticle } from "./feed-parser";
import { documentSources } from "./source-document-store";
import { throwXRefusal } from "./x-access.mjs";

const iso = (value?: string | null) =>
  value && Number.isFinite(Date.parse(value))
    ? new Date(value).toISOString()
    : null;
const outcomes = {
  created:
    "学習記録を作りました。学習フォルダで開いたチャットで「続き」と言うと始められます。",
  updated: "記事の新しい版を、いまの学習記録に足しました。",
  exists: "この版の学習記録はすでにあります。",
};

/** Hand the imported original text to the development server's private folder. */
export async function startLearning(article: FeedArticle): Promise<string> {
  const content = article.content;
  if (!content) throw Error("本文を取り込んでから始めてください。");
  const versionId = content.document?.versionId;
  const source =
    versionId &&
    // 更新日時は参考情報なので、読めなくても本文から始められるようにする。
    (await documentSources(article.url).catch(() => [])).find(
      (s) => s.currentVersionId === versionId,
    );
  const response = await fetch("/api/learning/start", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      url: article.url,
      contentUrl: content.url,
      title: content.title.trim() || article.title,
      publishedAt: iso(content.info?.published || article.published),
      lastModified: (source && source.validators?.lastModified) || null,
      fetchedAt: iso(content.fetchedAt),
      text: content.text,
    }),
  }).catch(() => {
    throw Error("開発サーバーに接続できません。");
  });
  await throwXRefusal(response);
  // API は 127.0.0.1 で開いた画面だけを受ける。
  if (response.status === 403)
    throw Error(
      `http://127.0.0.1:${location.port} で開き直してください。ほかのアドレスからは書き込めません。`,
    );
  const result = await response.json().catch(() => null);
  if (!response.ok || !result)
    throw Error(result?.error ?? "開発サーバーの応答を確認できません。");
  return [
    outcomes[result.outcome as keyof typeof outcomes],
    `記録：${result.id}`,
    result.git,
  ]
    .filter(Boolean)
    .join(" ");
}
