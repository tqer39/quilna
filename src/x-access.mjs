// X forbids automated access outside its API, and a violation can suspend the
// reader's account. Hosts must come from URL.hostname (lowercased by the parser).
export const xAccessBlocked = "x-access-blocked";
export const xAccessNotice =
  "Xは自動アクセスを禁じているため、Quilnaでは取得しません。Xで開いて読んでください。";
export function refuseXAccess(url) {
  if (/(^|\.)(x\.com|twitter\.com|t\.co)\.*$/.test(url.hostname))
    throw Error(xAccessBlocked);
  return url;
}
/** Show the reader why the acquisition API refused, instead of a generic failure. */
export async function throwXRefusal(response) {
  if (response.status !== 422) return;
  const failure = await response.json().catch(() => null);
  if (failure?.error === xAccessBlocked) throw Error(xAccessNotice);
}
