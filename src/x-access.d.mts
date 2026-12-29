export const xAccessBlocked: "x-access-blocked";
export const xAccessNotice: string;
export function refuseXAccess(url: URL): URL;
export function throwXRefusal(response: Response): Promise<void>;
