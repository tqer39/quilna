import test from "node:test";
import assert from "node:assert/strict";
import { FeedCollector } from "../../workers/feed-collector.mjs";
import { fetchCloudFeed } from "../../workers/feed-fetch.mjs";

class Storage {
  data = new Map();
  queue = Promise.resolve();
  fail = false;
  get(key) {
    return Promise.resolve(structuredClone(this.data.get(key)));
  }
  transaction(update) {
    const operation = this.queue.then(async () => {
      const next = structuredClone(this.data);
      const result = await update({
        get: async (key) => structuredClone(next.get(key)),
        put: async (key, value) => {
          if (this.fail) throw Error("disk-full");
          next.set(key, structuredClone(value));
        },
        delete: async (key) => {
          next.delete(key);
        },
        setAlarm: async (time) => {
          next.set("alarm", time);
        },
        deleteAlarm: async () => {
          next.delete("alarm");
        },
      });
      this.data = next;
      return result;
    });
    this.queue = operation.catch(() => {});
    return operation;
  }
}
const url = "https://zenn.dev/feed";
const xml = "<rss><channel><title>Example</title></channel></rss>";
function fixture(extra = {}) {
  const storage = new Storage();
  let time = 1_800_000_000_000,
    calls = 0;
  const options = {
    enabled: true,
    now: () => time,
    fetchFeed: async (address) => {
      calls++;
      return { url: address, xml };
    },
    ...extra,
  };
  const collector = new FeedCollector(storage, options);
  return {
    storage,
    collector,
    calls: () => calls,
    advance: (ms) => {
      time += ms;
    },
    restart: () => new FeedCollector(storage, options),
  };
}
const configure = (collector) =>
  collector.configure({ expectedRevision: 0, interval: 15, urls: [url] });

test("scheduled collection survives re-instantiation and keeps snapshots until durable client acknowledgement", async () => {
  const f = fixture();
  await configure(f.collector);
  await f.restart().alarm(); // No browser request runs the collection.
  const state = await f.restart().status();
  assert.equal(state.pending.length, 1);
  const id = state.pending[0].id;
  assert.equal((await f.restart().snapshot(id)).xml, xml);
  assert.equal((await f.restart().snapshot(id)).xml, xml); // Lost response is redelivered.
  f.advance(15 * 60_000);
  await f.restart().alarm();
  assert.equal(f.calls(), 2);
  assert.equal((await f.collector.status()).pending.length, 1); // Same document is not queued twice.
  await f.collector.acknowledge({ ids: [id] });
  await f.collector.acknowledge({ ids: [id] }); // Lost ACK response is safe to retry.
  assert.equal((await f.restart().status()).bytes, 0);
  await assert.rejects(f.restart().snapshot(id), /snapshot-missing/);
});

test("pause during a fetch discards its late result; configuration uses optimistic concurrency", async () => {
  let release;
  const f = fixture({
    fetchFeed: async () =>
      new Promise((resolve) => {
        release = resolve;
      }),
  });
  await configure(f.collector);
  const running = f.collector.alarm();
  while (!release) await new Promise((resolve) => setTimeout(resolve, 0));
  await f.collector.configure({
    expectedRevision: 1,
    interval: 0,
    urls: [url],
  });
  release({ url, xml });
  await running;
  assert.equal((await f.collector.status()).pending.length, 0);
  assert.equal(await f.storage.get("alarm"), undefined);
  await assert.rejects(
    f.collector.configure({ expectedRevision: 1, interval: 15, urls: [url] }),
    /collection-conflict/,
  );
});

test("removing one subscription retains undelivered snapshots and the other schedule across restart", async () => {
  const other = "https://blog.cloudflare.com/rss/";
  const f = fixture();
  await f.collector.configure({
    expectedRevision: 0,
    interval: 15,
    urls: [url, other],
  });
  await f.collector.alarm();
  const before = await f.collector.status();
  assert.equal(before.pending.length, 2);
  const after = await f.collector.configure({
    expectedRevision: 1,
    interval: 15,
    urls: [other],
  });
  assert.deepEqual(after.pending, before.pending);
  assert.deepEqual(
    after.feeds,
    before.feeds.filter((feed) => feed.url === other),
  );
  assert.equal(after.interval, 15);
  const resumed = f.restart();
  assert.deepEqual((await resumed.status()).pending, before.pending);
  for (const snapshot of before.pending)
    assert.equal((await resumed.snapshot(snapshot.id)).xml, xml);
  f.advance(16 * 60000);
  await resumed.alarm();
  assert.equal(f.calls(), 3); // Two initial sources, then only the retained source.
});

test("failures back off across restart, keep earlier snapshots and recover", async () => {
  let fail = false;
  const f = fixture({
    fetchFeed: async () => {
      if (fail) throw Error("private error");
      return { url, xml };
    },
  });
  await configure(f.collector);
  await f.collector.alarm();
  f.advance(15 * 60_000);
  fail = true;
  await f.restart().alarm();
  const first = await f.collector.status();
  assert.equal(first.feeds[0].failures, 1);
  assert.equal(first.pending.length, 1);
  f.advance(5 * 60_000);
  await f.restart().alarm();
  const second = await f.collector.status();
  assert.equal(second.feeds[0].failures, 2);
  assert.equal(second.feeds[0].nextAt - first.feeds[0].nextAt, 10 * 60_000);
  fail = false;
  f.advance(10 * 60_000);
  await f.restart().alarm();
  assert.equal((await f.collector.status()).feeds[0].error, "");
});

test("an acknowledgement write failure retains the snapshot and all chunks", async () => {
  const text = "😀".repeat(40_000);
  const f = fixture({ fetchFeed: async () => ({ url, xml: text }) });
  await configure(f.collector);
  await f.collector.alarm();
  const before = await f.collector.status();
  const id = before.pending[0].id;
  f.storage.fail = true;
  await assert.rejects(f.collector.acknowledge({ ids: [id] }), /disk-full/);
  assert.deepEqual(await f.collector.status(), before);
  assert.equal((await f.collector.snapshot(id)).xml, text);
  f.storage.fail = false;
  await f.collector.acknowledge({ ids: [id] });
  assert.equal(
    [...f.storage.data.keys()].some((key) => key.startsWith("rss:snapshot:")),
    false,
  );
});

test("full queue pauses without evicting articles, then ACK resumes collection", async () => {
  let version = 0;
  const f = fixture({ fetchFeed: async () => ({ url, xml: xml + version++ }) });
  await configure(f.collector);
  for (let i = 0; i < 101; i++) {
    await f.collector.alarm();
    f.advance(15 * 60_000);
  }
  const state = await f.collector.status();
  assert.equal(state.pending.length, 100);
  assert.equal(state.blocked, true);
  assert.equal(await f.storage.get("alarm"), undefined);
  const first = state.pending[0].id;
  assert.equal((await f.collector.snapshot(first)).xml, xml + "0");
  await f.collector.acknowledge({ ids: [first] });
  assert.equal((await f.collector.status()).blocked, false);
  assert.ok(await f.storage.get("alarm"));
  await f.collector.alarm();
  assert.equal((await f.collector.status()).pending.length, 100);
});

test("disabled runtime makes no requests and repeated alarms respect the persisted lease", async () => {
  const f = fixture();
  await configure(f.collector);
  const disabled = new FeedCollector(f.storage);
  await disabled.alarm();
  assert.equal(f.calls(), 0);
  assert.equal((await disabled.status()).available, false);
  await assert.rejects(configure(disabled), /collection-unconfigured/);
  await Promise.all([f.collector.alarm(), f.restart().alarm()]);
  assert.equal(f.calls(), 1);
  assert.equal((await f.collector.status()).pending.length, 1);
});

test("cloud fetch accepts an unlisted public publisher and a public redirect without forwarding credentials", async () => {
  const calls = [];
  const result = await fetchCloudFeed(
    "https://publisher.example.org/feed#new",
    {
      send: async (address, init) => {
        calls.push(address);
        assert.equal(init.redirect, "manual");
        assert.deepEqual(Object.keys(init.headers), ["Accept"]);
        return calls.length === 1
          ? new Response(null, {
              status: 302,
              headers: { Location: "https://feeds.example.net/news.xml" },
            })
          : new Response(xml, {
              headers: { "Content-Type": "application/rss+xml" },
            });
      },
    },
  );
  assert.deepEqual(calls, [
    "https://publisher.example.org/feed",
    "https://feeds.example.net/news.xml",
  ]);
  assert.deepEqual(result, { url: calls[1], xml });
});

test("cloud fetch restricts initial URLs and every redirect, and never forwards user cookies", async () => {
  let calls = 0;
  const send = async (_url, init) => {
    calls++;
    assert.equal(init.redirect, "manual");
    assert.deepEqual(Object.keys(init.headers), ["Accept"]);
    return new Response(null, {
      status: 302,
      headers: { Location: "https://127.0.0.1/private" },
    });
  };
  for (const value of [
    "http://zenn.dev/feed",
    "https://feed.localhost/feed",
    "https://127.1/private",
    "https://2130706433/private",
    "https://0x7f000001/private",
    "https://[::1]/private",
    "https://[::ffff:127.0.0.1]/private",
    "https://metadata.google.internal/",
    "https://service.local./rss",
    "https://home.arpa/rss",
    "file:///etc/passwd",
    "https://user:xxxx@zenn.dev/feed",
    "https://zenn.dev:444/feed",
  ])
    await assert.rejects(
      fetchCloudFeed(value, { send }),
      /feed-host-unsupported/,
    );
  assert.equal(calls, 0);
  await assert.rejects(fetchCloudFeed(url, { send }), /feed-host-unsupported/);
  assert.equal(calls, 1);
  await assert.rejects(
    fetchCloudFeed("https://QUILNA.PUBLIC.ORG./rss", {
      blockedHosts: ["quilna.public.org"],
      send,
    }),
    /feed-host-unsupported/,
  );
  assert.equal(calls, 1);
  await assert.rejects(
    fetchCloudFeed(url, {
      blockedHosts: ["quilna.public.org"],
      send: async () =>
        new Response(null, {
          status: 302,
          headers: { Location: "https://quilna.public.org/api/collection" },
        }),
    }),
    /feed-host-unsupported/,
  );
});

test("cloud fetch bounds responses and deadlines and rejects HTML and XML entities", async () => {
  for (const [body, type] of [
    ["a".repeat(2_000_001), "text/xml"],
    ["<!DOCTYPE rss>", "text/xml"],
    [xml, "text/html"],
  ])
    await assert.rejects(
      fetchCloudFeed(url, {
        send: async () =>
          new Response(body, { headers: { "Content-Type": type } }),
      }),
    );
  await assert.rejects(
    fetchCloudFeed(url, {
      send: async () => new Promise(() => {}),
      timeout: 5,
    }),
    /feed-timeout/,
  );
  await assert.rejects(
    fetchCloudFeed(url, {
      send: async () =>
        new Response(xml, {
          status: 206,
          headers: { "Content-Type": "application/rss+xml" },
        }),
    }),
    /feed-response/,
  );
  assert.deepEqual(
    await fetchCloudFeed(url, {
      send: async () =>
        new Response(xml, {
          headers: { "Content-Type": "application/rss+xml" },
        }),
    }),
    { url, xml },
  );
});

test("favicon transport only returns bounded raster data and retains public redirect guards", async () => {
  const png = Uint8Array.from([137, 80, 78, 71, 13, 10, 26, 10]);
  const result = await fetchCloudFeed("https://example.org/favicon.ico", {
    allowIcon: true,
    send: async (_url, init) => {
      assert.equal(init.headers.Cookie, undefined);
      assert.match(init.headers.Accept, /image\/png/);
      return new Response(png, { headers: { "Content-Type": "image/png" } });
    },
  });
  assert.equal(result.icon, "data:image/png;base64,iVBORw0KGgo=");
  for (const payload of [
    "<svg></svg>",
    "<!doctype html>",
    new Uint8Array(65537),
  ]) {
    await assert.rejects(
      fetchCloudFeed("https://example.org/favicon.ico", {
        allowIcon: true,
        send: async () => new Response(payload),
      }),
      /icon-/,
    );
  }
  let requests = 0;
  await assert.rejects(
    fetchCloudFeed("https://example.org/favicon.ico", {
      allowIcon: true,
      send: async () => {
        requests++;
        return new Response(null, {
          status: 302,
          headers: { Location: "https://127.0.0.1/secret" },
        });
      },
    }),
    /feed-host-unsupported/,
  );
  assert.equal(requests, 1);
  await assert.rejects(
    fetchCloudFeed(url, { allowIcon: true, allowHTML: true }),
    /feed-validators/,
  );
});

const xURLs = [
  "https://x.com/example/status/1",
  "https://X.COM/example",
  "https://x.com./example",
  "https://www.x.com/example",
  "https://twitter.com/example",
  "https://Mobile.Twitter.com./example",
  "https://t.co/example",
  "https://sub.t.co/example",
];

test("cloud fetch refuses X hosts before sending, without matching similar names", async () => {
  const sent = [];
  const send = async (target) => {
    sent.push(target);
    return new Response(xml, { headers: { "Content-Type": "text/xml" } });
  };
  for (const value of xURLs)
    for (const mode of [{}, { allowHTML: true }, { allowIcon: true }, { allowImage: true }])
      await assert.rejects(
        fetchCloudFeed(value, { send, ...mode }),
        /^Error: x-access-blocked$/,
        value,
      );
  assert.deepEqual(sent, []);
  const similar = [
    "https://notx.com/rss",
    "https://x.com.example.org/rss",
    "https://nottwitter.com/rss",
    "https://not-t.co/rss",
    "https://x.company/rss",
    "https://example.org/x.com",
  ];
  for (const value of similar) await fetchCloudFeed(value, { send });
  assert.deepEqual(sent, similar);
});

test("cloud fetch checks every redirect for X hosts before following it", async () => {
  for (const target of xURLs) {
    const sent = [];
    await assert.rejects(
      fetchCloudFeed("https://feeds.example.org/rss", {
        send: async (value) => {
          sent.push(value);
          return new Response(null, {
            status: 302,
            headers: {
              Location:
                sent.length === 1 ? "https://second.example.org/rss" : target,
            },
          });
        },
      }),
      /^Error: x-access-blocked$/,
      target,
    );
    assert.deepEqual(sent, [
      "https://feeds.example.org/rss",
      "https://second.example.org/rss",
    ]);
  }
});

test("cloud collection refuses X sources without changing settings or spending requests", async () => {
  const f = fixture();
  await assert.rejects(
    f.collector.configure({
      expectedRevision: 0,
      interval: 15,
      urls: ["https://x.com/example"],
    }),
    /^Error: x-access-blocked$/,
  );
  await assert.rejects(
    f.collector.source({ url: "https://t.co/example", discover: true }),
    /^Error: x-access-blocked$/,
  );
  assert.equal(f.storage.data.size, 0);
  assert.equal(f.calls(), 0);
});

test("collection can be stopped or trimmed while an earlier X source is still saved", async () => {
  const f = fixture();
  const saved = "https://x.com/example";
  await f.collector.configure({ expectedRevision: 0, interval: 15, urls: [url] });
  const state = f.storage.data.get("rss:state");
  state.feeds.push({ ...state.feeds[0], url: saved });
  const stopped = await f.collector.configure({
    expectedRevision: 1,
    interval: 0,
    urls: [url, saved],
  });
  assert.equal(stopped.interval, 0);
  assert.equal(f.storage.data.has("alarm"), false);
  const trimmed = await f.collector.configure({
    expectedRevision: 2,
    interval: 0,
    urls: [saved],
  });
  assert.deepEqual(
    trimmed.feeds.map((feed) => feed.url),
    [saved],
  );
});

test("a source that redirects to X reports the refusal and is not retried while others continue", async () => {
  const redirecting = "https://news.example.org/rss";
  const fetched = [];
  const f = fixture({
    fetchFeed: async (address) => {
      fetched.push(address);
      if (address === redirecting) throw Error("x-access-blocked");
      return { url: address, xml };
    },
  });
  await f.collector.configure({
    expectedRevision: 0,
    interval: 15,
    urls: [redirecting],
  });
  await f.collector.alarm();
  const refused = await f.collector.status();
  assert.equal(refused.feeds[0].error, "x-access-blocked");
  assert.equal(f.storage.data.has("alarm"), false);
  await f.collector.configure({
    expectedRevision: 1,
    interval: 15,
    urls: [redirecting, url],
  });
  for (let i = 0; i < 3; i++) {
    await f.restart().alarm();
    f.advance(60 * 60_000);
  }
  assert.deepEqual(fetched, [redirecting, url, url, url]);
  // 登録し直すと、転送をやめた配信元を改めて確かめられる。
  await f.collector.configure({ expectedRevision: 2, interval: 15, urls: [url] });
  await f.collector.configure({
    expectedRevision: 3,
    interval: 15,
    urls: [redirecting],
  });
  await f.collector.alarm();
  assert.equal(fetched.at(-1), redirecting);
});

test("thumbnail requests have their own limit and cannot use up article requests", async (t) => {
  t.mock.method(globalThis, "fetch", async (_target, init) =>
    init.headers.Accept.startsWith("image/")
      ? new Response(Uint8Array.from([137, 80, 78, 71, 13, 10, 26, 10]))
      : new Response(xml, { headers: { "Content-Type": "text/xml" } }),
  );
  const f = fixture();
  const cover = "https://news.example.org/cover.png";
  const thumbnail = { url: cover, image: true, thumbnail: true };
  for (let i = 0; i < 20; i++)
    assert.match((await f.collector.source(thumbnail)).image, /^data:image/);
  await assert.rejects(f.collector.source(thumbnail), /rate-limit/);
  for (let i = 0; i < 20; i++) await f.collector.source({ url });
  await assert.rejects(f.collector.source({ url }), /rate-limit/);
  await assert.rejects(f.collector.source({ url, thumbnail: true }));
});
