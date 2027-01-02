export const browserLearningFolder: string;
export function prepareLearningFolder(): void;
/** 記録ごとの、版の一覧。 */
export function readStarted(
  slug: string,
): { publishedAt: string | null; text: string }[][];
export function removeStarted(slug: string): void;
