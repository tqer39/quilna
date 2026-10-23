import { z } from "zod";
// Shared ledger framing must also work inside Workers without Node builtins.
const text = (max) =>
  z
    .string()
    .refine(
      (s) =>
        s.trim().length > 0 &&
        !s.includes("\0") &&
        new TextEncoder().encode(s).length <= max,
    );
const digest = z.string().regex(/^[a-f0-9]{64}$/);
const invocationSchema = z
  .object({ id: z.string().uuid(), provider: text(100), model: text(200) })
  .strict();
export const textbookEnvelopeSchema = z
  .object({
    kind: z.enum(["textbook-draft", "textbook-review"]),
    requestDigest: digest,
    draftDigest: digest,
    data: z
      .string()
      .min(1)
      .max(160000)
      .refine((s) => {
        try {
          return btoa(atob(s)) === s;
        } catch {
          return false;
        }
      }),
    invocation: invocationSchema,
    generatorInvocation: invocationSchema.optional(),
  })
  .strict();
