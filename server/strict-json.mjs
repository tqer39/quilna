// JSON.parse alone silently keeps duplicate keys. Reject them, including escaped
// spellings, before a second runtime can interpret the exact same bytes differently.
export function parseTextbookJSON(raw) {
  const value = JSON.parse(raw); // First enforce JSON syntax, including all escapes.
  const stack = [];
  const tokens =
    raw.match(
      /"(?:\\.|[^"\\])*"|[{}:,]|\[|\]|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?|true|false|null/g,
    ) ?? [];
  for (const token of tokens) {
    if (token === "{" || token === "[") {
      if (stack.length >= 32) throw Error("textbook-json-depth");
      stack.push(token === "{" ? { keys: new Set(), key: true } : null);
    } else if (token === "}" || token === "]") stack.pop();
    else if (token === ",") {
      if (stack.at(-1)) stack.at(-1).key = true;
    } else if (token.startsWith('"') && stack.at(-1)?.key) {
      const key = JSON.parse(token),
        object = stack.at(-1);
      if (object.keys.has(key)) throw Error("duplicate-json-key");
      object.keys.add(key);
      object.key = false;
    }
  }
  return value;
}
