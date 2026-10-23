import { openaiTransport } from "./openai-transport.mjs";
import { anthropicTransport } from "./anthropic-transport.mjs";
import { textbookFormat } from "./textbook-format.mjs";

// Prepared, never auto-installed: all approval, secret, usage and budget gates
// from the existing transports/service still apply. Tests inject send mocks.
export function openaiTextbookTransport(options) {
  return openaiTransport({ ...options, format: textbookFormat });
}
export function anthropicTextbookTransport(options) {
  return anthropicTransport({ ...options, format: textbookFormat });
}
