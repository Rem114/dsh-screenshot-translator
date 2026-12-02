import { applyScreenshotTranslator } from "./screenshot-translator.js";

export const name = "dsh-screenshot-translator";

export const inject = [
  "webServer",
  "llm",
  "attachments",
  "agentDefaultModel",
];

export function apply(ctx, config = {}) {
  return applyScreenshotTranslator(ctx, config);
}
