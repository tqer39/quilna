import { decodeImage, encodeImage, requestImage } from "./article-images";
import { el } from "./ui";

// 取得サーバーを通すことで、画像の転送先がXになる場合も接続前に拒否する。
// ブラウザの <img> に外部のURLを渡すと、転送先を確かめられない。
const concurrency = 2;
const pause = 10_000;
const settleDelay = 100;
const maxDimension = 480;
const cacheLimit = 200;
/** 取得できない画像は null として覚え、行を表示するたびに要求しない。 */
const cache = new Map<string, string | null>();
const loading = new Map<string, AbortController>();
const targets = new WeakMap<Element, string>();
const visible = new Set<HTMLElement>();
let observer: IntersectionObserver | undefined;
let paused: ReturnType<typeof setTimeout> | undefined;
let settling: ReturnType<typeof setTimeout> | undefined;

function forget(host: HTMLElement) {
  observer?.unobserve(host);
  targets.delete(host);
  return visible.delete(host);
}

function settle(host: HTMLElement) {
  const url = targets.get(host);
  const data = url === undefined ? undefined : cache.get(url);
  if (data === undefined) return;
  forget(host);
  if (data) host.replaceChildren(thumbnailImage(data));
}

async function load(url: string) {
  const controller = new AbortController();
  loading.set(url, controller);
  const signal = AbortSignal.any([
    controller.signal,
    AbortSignal.timeout(16_000),
  ]);
  try {
    const response = await requestImage(url, signal, true);
    signal.throwIfAborted();
    if (response.status === 429) {
      clearTimeout(paused);
      paused = setTimeout(() => {
        paused = undefined;
        pump();
      }, pause);
      return;
    }
    const image = response.ok
      ? await decodeImage(response).catch(() => null)
      : null;
    // 取り消しや時間切れで読み終えられなかった画像を、取得不可として覚えない。
    signal.throwIfAborted();
    cache.set(url, (image && encodeImage(image, maxDimension)?.data) ?? null);
    if (cache.size > cacheLimit) cache.delete(cache.keys().next().value!);
  } catch {
    // 通信の失敗は覚えず、次に表示範囲へ入ったときに取り直す。
    if (!controller.signal.aborted)
      for (const host of visible)
        if (targets.get(host) === url) visible.delete(host);
  } finally {
    // 取り消した後に同じ画像を取り直していたら、その要求には触れない。
    if (loading.get(url) === controller) {
      loading.delete(url);
      for (const host of [...visible]) settle(host);
      pump();
    }
  }
}

function pump() {
  for (const host of visible) {
    if (paused || settling || loading.size >= concurrency) return;
    const url = targets.get(host)!;
    if (!loading.has(url)) void load(url);
  }
}

/**
 * 見えている行がどれも必要としない取得を取り消し、空いた枠で次を始める。
 * 流し読みの途中で取り消しと再要求を繰り返さないよう、表示が落ち着くのを待つ。
 */
function refresh() {
  clearTimeout(settling);
  settling = setTimeout(() => {
    settling = undefined;
    const needed = new Set(Array.from(visible, (host) => targets.get(host)));
    for (const [url, controller] of loading)
      if (!needed.has(url)) {
        loading.delete(url);
        controller.abort();
      }
    pump();
  }, settleDelay);
}

export function thumbnailImage(data: string) {
  const img = el("img");
  img.alt = "";
  img.decoding = "async";
  img.src = data;
  return img;
}

export function clearThumbnail(host: HTMLElement) {
  if (forget(host)) refresh();
}

/** 行が表示範囲にある間だけ取得の対象にする。範囲を出た行は待ち行列から外れる。 */
export function loadThumbnail(host: HTMLElement, url: string) {
  targets.set(host, url);
  observer ??= new IntersectionObserver((entries) => {
    for (const { target, isIntersecting } of entries) {
      const host = target as HTMLElement;
      if (!targets.has(host)) continue;
      if (isIntersecting) {
        visible.add(host);
        settle(host);
      } else visible.delete(host);
    }
    refresh();
  });
  observer.observe(host);
}
