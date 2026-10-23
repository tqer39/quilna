// Local workerd fixtures only; no production import, live provider or credential.
import { AccountVault as CAAFixtureVault } from "./fixture-entry.mjs";
import wire from "../fixtures/native-textbook-v1.json";
import { fromBase64 } from "../../server/textbook-bytes.mjs";
import { reviewCriteria } from "../../server/textbook-schema.mjs";
export { default } from "./fixture-entry.mjs";

export class AccountVault extends CAAFixtureVault {
  constructor(ctx, env) {
    super(ctx, env);
    this.core.generation.textbooks = {
      kind: "test-only",
      makeAdapter: (_provider, secret) => ({
        kind: "test-only",
        contract: "textbook-v1",
        async generate(payload) {
          if (!secret.startsWith("DUMMY-")) throw Error("dummy-only-fixture");
          if (payload.learningGoal === "WAIT-MOCK") await new Promise(() => {});
          let json;
          if (payload.stage === "generate") {
            json = new TextDecoder().decode(fromBase64(wire.draftData));
            if (payload.learningGoal === "LARGE-MOCK") {
              const draft = JSON.parse(json);
              for (const lesson of draft.lessons)
                lesson.content.paragraphs = Array(6).fill(
                  "合成説明".repeat(220),
                );
              json = JSON.stringify(draft);
            }
          } else {
            json = JSON.stringify({
              requestDigest: payload.requestDigest,
              draftDigest: payload.draftDigest,
              sections: payload.draft.lessons.map((lesson) => ({
                sectionID: lesson.content.id,
                checks: reviewCriteria.map((criterion) => ({
                  criterion,
                  passed: !(
                    payload.learningGoal === "REJECT-MOCK" &&
                    criterion === "factualGrounding"
                  ),
                  reason: "合成応答。内容品質の評価ではありません。",
                })),
              })),
            });
          }
          return { json, usage: { inputTokens: 100, outputTokens: 50 } };
        },
      }),
    };
  }
}
