import {
  articleImageAccept,
  articleImageData,
  faviconData,
} from "../src/favicon-data.mjs";
// Production requires global_fetch_strictly_public: the Workers platform keeps
// global fetch on the public Internet. This is not the Node DNS-pinning adapter.
// Never replace this fetch with a private-origin/VPC binding.
import {
  conditionalHeaders,
  responseValidators,
  validSourceValidators,
} from "../src/http-validators.mjs";
import { refuseXAccess } from "../src/x-access.mjs";
export function cloudFeedURL(value, blockedHosts = []) {
  if (typeof value !== "string" || value.length > 2048) throw Error("feed-url");
  const url = new URL(value);
  url.hostname = url.hostname.replace(/\.$/, "");
  if (
    url.protocol !== "https:" ||
    url.username ||
    url.password ||
    url.port ||
    !/^(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$/i.test(
      url.hostname,
    ) ||
    /\.(localhost|local|internal|test|invalid|example|onion|arpa|home|lan|localdomain)$/i.test(
      url.hostname,
    ) ||
    blockedHosts.some(
      (host) => url.hostname === host.toLowerCase().replace(/\.$/, ""),
    )
  )
    throw Error("feed-host-unsupported");
  url.hash = "";
  return url;
}

// Kept apart from cloudFeedURL, which also identifies stored documents: those
// must stay readable and deletable even when their source may not be fetched.
export function cloudFetchURL(value, blockedHosts) {
  return refuseXAccess(cloudFeedURL(value, blockedHosts));
}

function retryAfterSeconds(value) {
  if (!value) return 0;
  const seconds = /^\d+$/.test(value)
    ? Number(value)
    : (Date.parse(value) - Date.now()) / 1000;
  return Number.isFinite(seconds) ? Math.max(0, Math.ceil(seconds)) : 0;
}

export async function fetchCloudFeed(
  value,
  {
    blockedHosts = [],
    send = fetch,
    timeout = 12000,
    allowHTML = false,
    allowIcon = false,
    allowImage = false,
    validators,
  } = {},
) {
  if (
    (allowImage && allowIcon) ||
    ((allowImage || allowIcon) && (allowHTML || validators !== undefined)) ||
    (validators !== undefined &&
      (!allowHTML || !validSourceValidators(validators)))
  )
    throw Error("feed-validators");
  const controller = new AbortController();
  let rejectDeadline;
  const deadline = new Promise((_, reject) => {
    rejectDeadline = reject;
  });
  const timer = setTimeout(() => {
    controller.abort();
    rejectDeadline(Error("feed-timeout"));
  }, timeout);
  try {
    return await Promise.race([
      deadline,
      (async () => {
        let url = cloudFetchURL(value, blockedHosts);
        for (let redirects = 0; redirects <= 3; redirects++) {
          const condition = conditionalHeaders(url.href, validators);
          const response = await send(url.href, {
            redirect: "manual",
            signal: controller.signal,
            headers: {
              ...condition,
              Accept: allowImage
                ? articleImageAccept
                : allowIcon
                  ? "image/png,image/jpeg,image/webp,image/gif,image/x-icon"
                  : "application/atom+xml, application/rss+xml, application/xml, text/xml" +
                    (allowHTML ? ", text/html, application/xhtml+xml" : ""),
            },
          });
          if ([301, 302, 303, 307, 308].includes(response.status)) {
            await response.body?.cancel();
            const location = response.headers.get("Location");
            if (!location) throw Error("feed-redirect");
            url = cloudFetchURL(new URL(location, url).href, blockedHosts);
            continue;
          }
          const received = responseValidators(
            url.href,
            response.headers.get("ETag"),
            response.headers.get("Last-Modified"),
          );
          if (response.status === 304) {
            await response.body?.cancel();
            if (!Object.keys(condition).length) throw Error("feed-response");
            return {
              url: url.href,
              notModified: true,
              ...(received ? { validators: received } : {}),
            };
          }
          if (allowIcon || allowImage) {
            if (response.status !== 200 || !response.body) {
              await response.body?.cancel();
              throw Error("feed-response");
            }
            const reader = response.body.getReader();
            let size = 0;
            const chunks = [];
            try {
              for (;;) {
                const { done, value } = await reader.read();
                if (done) break;
                size += value.byteLength;
                if (size > (allowImage ? 4_000_000 : 65536))
                  throw Error("icon-size");
                chunks.push(value);
              }
              const bytes = new Uint8Array(size);
              let offset = 0;
              for (const chunk of chunks) {
                bytes.set(chunk, offset);
                offset += chunk.byteLength;
              }
              return allowImage
                ? { url: url.href, image: articleImageData(bytes) }
                : { url: url.href, icon: faviconData(bytes) };
            } finally {
              await reader.cancel().catch(() => {});
              reader.releaseLock();
            }
          }
          const html = /^(text\/html|application\/xhtml\+xml)(;|$)/i.test(
            response.headers.get("Content-Type") ?? "",
          );
          if (
            response.status !== 200 ||
            !response.body ||
            (!(allowHTML && html) &&
              !/^(application\/(rss\+xml|atom\+xml|xml)|text\/(xml|plain))(;|$)/i.test(
                response.headers.get("Content-Type") ?? "",
              ))
          ) {
            await response.body?.cancel();
            const failure = Error("feed-response");
            failure.status = response.status;
            failure.retryAfter = retryAfterSeconds(
              response.headers.get("Retry-After"),
            );
            throw failure;
          }
          const charset =
            /charset=["']?([^;\s"']+)/i.exec(
              response.headers.get("Content-Type") ?? "",
            )?.[1] ?? "utf-8";
          const reader = response.body.getReader();
          try {
            const decoder = new TextDecoder(charset, { fatal: true });
            let xml = "",
              size = 0;
            for (;;) {
              const { done, value: chunk } = await reader.read();
              if (done) break;
              size += chunk.byteLength;
              if (size > 2_000_000) throw Error("feed-size");
              xml += decoder.decode(chunk, { stream: true });
            }
            xml += decoder.decode();
            if (!xml.trim() || (!html && /<!\s*(DOCTYPE|ENTITY)/i.test(xml)))
              throw Error("feed-xml");
            return {
              url: url.href,
              [html ? "html" : "xml"]: xml,
              ...(html && received ? { validators: received } : {}),
            };
          } finally {
            await reader.cancel().catch(() => {});
            reader.releaseLock();
          }
        }
        throw Error("feed-redirect");
      })(),
    ]);
  } finally {
    clearTimeout(timer);
  }
}
