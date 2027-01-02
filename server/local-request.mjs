// 手元だけの API が共有する入口。Host と Origin の一致で、別のサイトと DNS rebinding を断る。
export function localRequestRefusal(req) {
  if (
    !/^127\.0\.0\.1:\d+$/.test(req.headers.host ?? "") ||
    req.headers.origin !== `http://${req.headers.host}` ||
    !["127.0.0.1", "::ffff:127.0.0.1"].includes(req.socket.remoteAddress) ||
    req.headers["x-forwarded-for"] ||
    req.headers["x-forwarded-host"]
  )
    return [403, { error: "origin" }];
  if (req.method !== "POST") return [405, { error: "method" }];
  if (req.headers["content-type"] !== "application/json")
    return [415, { error: "json" }];
  return null;
}

export function sendJSON(res, code, body) {
  res.writeHead(code, {
    "Content-Type": "application/json; charset=utf-8",
    "Cache-Control": "no-store",
    "X-Content-Type-Options": "nosniff",
  });
  res.end(JSON.stringify(body));
}
