// Exact bytes across Node and Workers; no JSON canonicalization or Node polyfills.
export const utf8 = (value) => new TextEncoder().encode(value);
export function fromBase64(value) {
  const binary = atob(value);
  if (btoa(binary) !== value) throw Error("textbook-base64");
  return Uint8Array.from(binary, (c) => c.charCodeAt(0));
}
export function toBase64(value) {
  return btoa(Array.from(value, (n) => String.fromCharCode(n)).join(""));
}
export async function sha256(value) {
  return Array.from(
    new Uint8Array(await crypto.subtle.digest("SHA-256", value)),
    (n) => n.toString(16).padStart(2, "0"),
  ).join("");
}
