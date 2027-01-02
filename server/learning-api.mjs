import { xAccessBlocked } from "../src/x-access.mjs";
import { learningRoot, share } from "./learning-folder.mjs";
import { startRecord } from "./learning-records.mjs";
import { localRequestRefusal, sendJSON } from "./local-request.mjs";

// 本文 20 万文字の UTF-8 と JSON のエスケープが収まる大きさ。
const maximumBytes = 1024 * 1024;

/** 開発サーバーだけに付ける「この記事で学ぶ」の受け口。配備する版には入れない。 */
export function learningMiddleware({ root = learningRoot } = {}) {
  return async (req, res, next) => {
    if (req.url?.split("?")[0] !== "/api/learning/start") return next();
    const send = (code, body) => sendJSON(res, code, body);
    const refusal = localRequestRefusal(req);
    if (refusal) return send(...refusal);
    try {
      const chunks = [];
      let size = 0;
      for await (const chunk of req) {
        size += chunk.length;
        if (size > maximumBytes)
          return send(413, { error: "記事の本文が大きすぎます。" });
        chunks.push(chunk);
      }
      let article;
      try {
        article = JSON.parse(Buffer.concat(chunks).toString());
      } catch {
        return send(400, { error: "記事を JSON として読めません。" });
      }
      const folder = root();
      const { record, outcome } = await startRecord(folder, article);
      // 前に失敗した commit や push も、押し直せばやり直せる。
      const git = await share(folder, record.id);
      return send(200, { id: record.id, outcome, git });
    } catch (error) {
      if (res.destroyed) return;
      if (error.message === xAccessBlocked)
        return send(422, { error: xAccessBlocked });
      // ファイル操作のエラー文は個人のパスを含むので、種類だけを返す。
      if (error.code)
        return send(500, {
          error: `学習フォルダを読み書きできません（${error.code}）。`,
        });
      return send(409, { error: error.message });
    }
  };
}
