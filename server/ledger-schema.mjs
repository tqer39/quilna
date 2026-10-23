import { z } from "zod";
import { draftSchema, usageSchema } from "./contracts.mjs";
import { textbookEnvelopeSchema } from "./textbook-envelope.mjs";
const recordSchema = z
  .object({
    requestId: z
      .string()
      .regex(/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i),
    digest: z.string().regex(/^[a-f0-9]{64}$/),
    month: z.string().regex(/^\d{4}-\d{2}$/),
    policyDigest: z.string(),
    modelId: z.string(),
    provider: z.string(),
    reservedMilliYen: z.number().int().positive().max(500000),
    spentMilliYen: z.number().int().min(0).max(500000),
    state: z.enum(["reserved", "unknown", "complete", "rejected"]),
    draft: z.union([draftSchema, textbookEnvelopeSchema]).nullable(),
    usage: usageSchema.optional(),
  })
  .strict();
export const ledgerSchema = z
  .object({ schema: z.literal(1), records: z.array(recordSchema).max(20000) })
  .strict();
