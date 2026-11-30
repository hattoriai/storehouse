// Storehouse's upload client, for a frontend that is not a LiveView (React,
// Vue, Svelte, plain JavaScript): files sent straight to the store, around
// the app's Storehouse.Plug.Presign and Storehouse.Plug.Register (see the
// guide "Uploads from any client"). No dependencies.
//
//     import {createUploadQueue} from "@hattoriai/storehouse/client"
//
//     const queue = createUploadQueue({
//       presignUrl: "/files/presign",
//       registerUrl: "/files/register",
//     })
//
//     for (const upload of queue.add(input.files, {meta: {story: id}})) {
//       upload.onProgress((fraction) => bar.style.width = `${fraction * 100}%`)
//       upload.result.then(({status, value}) => ...)
//     }
//
//     // Or the whole queue as state: queue.subscribe(render), queue.getSnapshot()
//     // (React: useSyncExternalStore(queue.subscribe, queue.getSnapshot)).
//
// The page's CSRF token (<meta name="csrf-token">, as Phoenix's layouts
// have it) goes with each request to the app, unless headers gives one.
//
// The files of one add are read for their SHA-256 (in a Web Worker), then
// presigned together, sent to the store (a few at once, each tried again on
// a network error), and registered with the others that finish about then,
// at once when nothing else is on its way. A file the app has already is not
// sent: its result is "existing". A request to the app that meets a network error, a 429 or a
// 5xx is tried again, after its Retry-After.
//
// With multipartUrl (Storehouse.Plug.Multipart), a file of multipartThreshold
// or more goes in parts, a few at a time, each with its checksum and each
// tried again on its own, then is put together and checked by the app.
// Its upload is remembered (localStorage): after a reload, the same file
// added again goes on from the parts the store has.

const DEFAULTS = {
  concurrency: 4,
  presignBatchSize: 50,
  registerBatchSize: 10,
  registerMaxWaitMs: 400,
  retries: 2,
  requestRetries: 3,
  checksum: true,
  checksumMaxBytes: 512 * 1024 * 1024,
  multipartThreshold: 100 * 1024 * 1024,
  partConcurrency: 4,
  partRetries: 3,
};

/**
 * The SHA-256 of a file, in hex, read off the main thread in a Web Worker
 * where there is one; null where the browser cannot (no crypto.subtle, an
 * insecure origin).
 * @param {Blob} file
 * @returns {Promise<string | null>}
 */
export async function checksum(file) {
  if (!globalThis.crypto?.subtle) return null;
  try {
    const worker = digestWorker();
    if (worker) return await worker(file);
    return hex(await crypto.subtle.digest("SHA-256", await file.arrayBuffer()));
  } catch {
    return null;
  }
}

function hex(buffer) {
  return Array.from(new Uint8Array(buffer), (b) => b.toString(16).padStart(2, "0")).join("");
}

let digest = undefined;

function digestWorker() {
  if (digest !== undefined) return digest;
  digest = null;
  if (typeof Worker === "undefined" || typeof Blob === "undefined" || !globalThis.URL?.createObjectURL) return digest;

  const source = `onmessage = async ({data: {id, file}}) => {
    try {
      const sum = await crypto.subtle.digest("SHA-256", await file.arrayBuffer())
      postMessage({id, hex: Array.from(new Uint8Array(sum), b => b.toString(16).padStart(2, "0")).join("")})
    } catch (error) { postMessage({id, hex: null}) }
  }`;

  try {
    const worker = new Worker(URL.createObjectURL(new Blob([source], { type: "text/javascript" })));
    const waiting = new Map();
    let next = 0;
    worker.onmessage = ({ data }) => {
      waiting.get(data.id)?.(data.hex);
      waiting.delete(data.id);
    };
    digest = (file) =>
      new Promise((resolve) => {
        const id = next++;
        waiting.set(id, resolve);
        worker.postMessage({ id, file });
      });
  } catch {
    digest = null;
  }
  return digest;
}

/**
 * An image's width and height, as the browser draws it (a JPEG turned as
 * its EXIF orientation says), read from its header where it can be (JPEG,
 * PNG, GIF, WebP), else by decoding it; null for a file that is not an
 * image the browser can read.
 * @param {Blob} file
 * @returns {Promise<{width: number, height: number} | null>}
 */
export async function dimensions(file) {
  if (!file.type?.startsWith("image/")) return null;
  try {
    const head = new DataView(await file.slice(0, 512 * 1024).arrayBuffer());
    const size = headerSize(head);
    if (size) return size;
  } catch {}
  if (typeof createImageBitmap !== "function") return null;
  try {
    const bitmap = await createImageBitmap(file);
    const size = { width: bitmap.width, height: bitmap.height };
    bitmap.close?.();
    return size;
  } catch {
    return null;
  }
}

function headerSize(view) {
  const u8 = (at) => view.getUint8(at);
  const ascii = (at, length) => String.fromCharCode(...Array.from({ length }, (_, i) => u8(at + i)));
  if (view.byteLength < 30) return null;

  if (u8(0) === 0x89 && ascii(1, 3) === "PNG" && ascii(12, 4) === "IHDR")
    return { width: view.getUint32(16), height: view.getUint32(20) };

  if (ascii(0, 4) === "GIF8") return { width: view.getUint16(6, true), height: view.getUint16(8, true) };

  if (ascii(0, 4) === "RIFF" && ascii(8, 4) === "WEBP") {
    const chunk = ascii(12, 4);
    if (chunk === "VP8X") return { width: 1 + uint24(view, 24), height: 1 + uint24(view, 27) };
    if (chunk === "VP8 ") return { width: view.getUint16(26, true) & 0x3fff, height: view.getUint16(28, true) & 0x3fff };
    if (chunk === "VP8L") {
      const bits = view.getUint32(21, true);
      return { width: (bits & 0x3fff) + 1, height: ((bits >> 14) & 0x3fff) + 1 };
    }
    return null;
  }

  if (u8(0) === 0xff && u8(1) === 0xd8) return jpegSize(view);
  return null;
}

const uint24 = (view, at) => view.getUint8(at) | (view.getUint8(at + 1) << 8) | (view.getUint8(at + 2) << 16);

function jpegSize(view) {
  let at = 2;
  let orientation = 1;
  while (at + 9 < view.byteLength) {
    if (view.getUint8(at) !== 0xff) return null;
    const marker = view.getUint8(at + 1);
    const length = view.getUint16(at + 2);
    if (marker === 0xe1) orientation = exifOrientation(view, at + 4, length - 2) || orientation;
    if (marker >= 0xc0 && marker <= 0xcf && ![0xc4, 0xc8, 0xcc].includes(marker)) {
      const height = view.getUint16(at + 5);
      const width = view.getUint16(at + 7);
      return orientation >= 5 ? { width: height, height: width } : { width, height };
    }
    at += 2 + length;
  }
  return null;
}

function exifOrientation(view, at, length) {
  if (length < 14 || view.getUint32(at) !== 0x45786966) return null;
  const tiff = at + 6;
  const little = view.getUint16(tiff) === 0x4949;
  const ifd = tiff + view.getUint32(tiff + 4, little);
  const entries = view.getUint16(ifd, little);
  for (let i = 0; i < entries; i++) {
    const entry = ifd + 2 + i * 12;
    if (entry + 12 > view.byteLength) return null;
    if (view.getUint16(entry, little) === 0x0112) return view.getUint16(entry + 8, little);
  }
  return null;
}

function xhrPut({ method, url, headers }, file, onProgress, signal) {
  return new Promise((resolve, reject) => {
    const xhr = new XMLHttpRequest();
    const abort = () => xhr.abort();
    const settle = (fn) => (value) => {
      signal.removeEventListener("abort", abort);
      fn(value);
    };
    xhr.open(method, url, true);
    for (const [name, value] of Object.entries(headers || {})) xhr.setRequestHeader(name, value);
    xhr.upload.onprogress = (event) => event.lengthComputable && onProgress(event.loaded / event.total);
    xhr.onload = settle(() => (xhr.status >= 200 && xhr.status < 300 ? resolve() : reject(new StoreError(xhr.status))));
    xhr.onerror = settle(() => reject(new StoreError(0)));
    xhr.onabort = settle(() => reject(new CancelledError()));
    signal.addEventListener("abort", abort, { once: true });
    xhr.send(file);
  });
}

class StoreError extends Error {
  constructor(status) {
    super(`the store answered ${status || "nothing"}`);
    this.status = status;
  }
}

class CancelledError extends Error {
  constructor() {
    super("cancelled");
  }
}

/**
 * A queue of uploads: see the top of this file.
 * @param {import("./storehouse-client.mjs").QueueOptions} options
 * @returns {import("./storehouse-client.mjs").UploadQueue}
 */
export function createUploadQueue(options) {
  const opts = { ...DEFAULTS, ...options };
  const fetchJson = opts.fetch || defaultFetch(opts);
  const put = opts.put || xhrPut;
  const listeners = new Map();
  const subscribers = new Set();
  const storage = () => (opts.storage === undefined ? globalThis.localStorage : opts.storage);

  const emit = (event, ...args) => (listeners.get(event) || []).forEach((fn) => fn(...args));

  let uploads = [];
  let snapshot = Object.freeze([]);
  let stale = false;
  let nextId = 1;

  let toPresign = [];
  let presignTimer = null;
  let toRegister = [];
  let registerTimer = null;
  const waiting = [];
  let sending = 0;
  let preparing = 0;
  let presigning = 0;

  function changed() {
    stale = true;
    subscribers.forEach((fn) => fn());
  }

  function getSnapshot() {
    if (stale) {
      stale = false;
      snapshot = Object.freeze(uploads.map(record));
    }
    return snapshot;
  }

  function record(upload) {
    return Object.freeze({
      id: upload.id,
      name: upload.file.name || "file",
      size: upload.file.size,
      type: upload.file.type || null,
      status: upload.status,
      fraction: upload.fraction,
      key: upload.key,
      checksum: upload.checksum ?? null,
      meta: upload.meta,
      result: upload.outcome ?? null,
    });
  }

  // A request to the app, tried again after a network error, a 429 or a 5xx.
  async function request(url, body) {
    for (let attempt = 0; ; attempt++) {
      try {
        return await fetchJson(url, body);
      } catch (error) {
        const status = error?.status;
        const again = status === 0 || status === 429 || status >= 500;
        if (!again || attempt >= opts.requestRetries) throw error;
        const after = Number(error.retryAfter);
        await sleep(Number.isFinite(after) && after >= 0 ? after * 1000 : Math.min(500 * 2 ** attempt, 10_000));
      }
    }
  }

  function add(files, addOptions = {}) {
    const list = files instanceof Blob ? [files] : Array.from(files);
    const added = list.map((file) => newUpload(file, metaOf(addOptions.meta, file)));
    uploads = [...uploads, ...added];
    changed();
    prepare(added);
    return files instanceof Blob ? added[0] : added;
  }

  const metaOf = (meta, file) => (typeof meta === "function" ? meta(file) : meta);

  function newUpload(file, meta) {
    const progress = [];
    const upload = {
      id: nextId++,
      file,
      meta: meta ?? null,
      status: "pending",
      key: null,
      fraction: 0,
      onProgress: (fn) => progress.push(fn),
      cancel: () => {
        if (upload.done) return;
        upload.controller.abort();
        finish(upload, { status: "cancelled" });
        if (upload.abortParts) {
          upload.abortParts();
          forget(storage(), remembered(file));
        }
      },
      retry: () => {
        if (!upload.done || !["error", "cancelled"].includes(upload.status)) return upload.result;
        reset(upload);
        changed();
        prepare([upload]);
        return upload.result;
      },
    };
    upload.setProgress = (fraction) => {
      upload.fraction = fraction;
      progress.forEach((fn) => fn(fraction));
      emit("progress", upload, fraction);
      changed();
    };
    reset(upload);
    return upload;
  }

  function reset(upload) {
    upload.done = false;
    upload.status = "pending";
    upload.outcome = undefined;
    upload.key = null;
    upload.signed = null;
    upload.fraction = 0;
    upload.controller = new AbortController();
    upload.signal = upload.controller.signal;
    upload.result = new Promise((resolve) => (upload.settle = resolve));
  }

  function finish(upload, result) {
    if (upload.done) return;
    upload.done = true;
    upload.status = result.status;
    upload.outcome = result;
    upload.settle(result);
    emit(result.status, upload, result.value ?? result.error);
    changed();
  }

  function setStatus(upload, status) {
    upload.status = status;
    changed();
  }

  async function prepare(batch) {
    preparing += batch.length;
    await Promise.all(
      batch.map(async (upload) => {
        if (upload.checksum !== undefined) return;
        const file = upload.file;
        upload.checksum = opts.checksum && file.size <= opts.checksumMaxBytes ? await checksum(file) : null;
      })
    );
    preparing -= batch.length;
    batch.forEach(enqueue);
    if (toPresign.length >= opts.presignBatchSize) presignNow();
    else if (toPresign.length) presignTimer ??= setTimeout(presignNow, 0);
    else flushIfIdle();
  }

  function enqueue(upload) {
    if (upload.done) return;
    if (opts.multipartUrl && upload.file.size >= opts.multipartThreshold) {
      upload.multipart = true;
      waiting.push(upload);
      return sendNext();
    }
    toPresign.push(upload);
  }

  async function presignNow() {
    clearTimeout(presignTimer);
    presignTimer = null;
    const batch = toPresign.splice(0, opts.presignBatchSize).filter((u) => !u.done);
    if (toPresign.length) presignTimer = setTimeout(presignNow, 0);
    if (!batch.length) return flushIfIdle();

    const items = batch.map(({ file, checksum: sum, meta }) => {
      const item = { name: file.name || "file", type: file.type || null, bytes: file.size };
      if (sum) item.checksum = sum;
      if (meta != null) item.meta = meta;
      return item;
    });

    presigning++;
    let results;
    try {
      results = (await request(opts.presignUrl, { uploads: items })).uploads;
    } catch (error) {
      for (const upload of batch) finish(upload, { status: "error", error: error.code || "upload_failed" });
      return;
    } finally {
      presigning--;
    }

    batch.forEach((upload, i) => {
      const result = results[i] || { error: "upload_failed" };
      if (upload.done) return;
      if (result.upload) {
        upload.key = result.upload.key;
        upload.signed = result.upload;
        changed();
        waiting.push(upload);
      } else if (result.existing) {
        upload.setProgress(1);
        finish(upload, { status: "existing", value: result.existing });
      } else {
        finish(upload, { status: "error", error: result.error || "upload_failed" });
      }
    });
    sendNext();
    flushIfIdle();
  }

  function sendNext() {
    while (sending < opts.concurrency && waiting.length) {
      const upload = waiting.shift();
      if (upload.done) continue;
      sending++;
      send(upload).finally(() => {
        sending--;
        sendNext();
        flushIfIdle();
      });
    }
  }

  // Nothing else on its way: what waits to be registered goes now.
  function flushIfIdle() {
    const idle = !sending && !waiting.length && !preparing && !presigning && !toPresign.length;
    if (idle && toRegister.length) registerNow();
  }

  async function send(upload, attempt = 0) {
    if (upload.multipart) return sendParts(upload);
    setStatus(upload, "uploading");
    try {
      await put(upload.signed, upload.file, (fraction) => upload.setProgress(Math.min(fraction, 0.99)), upload.signal);
    } catch (error) {
      if (upload.done) return;
      const again = typeof error?.status === "number" && (error.status === 0 || error.status >= 500);
      if (again && attempt < opts.retries) {
        await sleep(500 * 2 ** attempt);
        return send(upload, attempt + 1);
      }
      return finish(upload, { status: "error", error: "upload_failed" });
    }
    if (upload.done) return;
    upload.status = "uploaded";
    upload.setProgress(1);
    emit("uploaded", upload);
    toRegister.push(upload);
    if (toRegister.length >= opts.registerBatchSize) registerNow();
    else registerTimer ??= setTimeout(registerNow, opts.registerMaxWaitMs);
  }

  async function registerNow() {
    clearTimeout(registerTimer);
    registerTimer = null;
    const batch = toRegister.splice(0, opts.registerBatchSize).filter((u) => !u.done);
    if (toRegister.length) registerTimer = setTimeout(registerNow, opts.registerMaxWaitMs);
    if (!batch.length) return;

    let results;
    try {
      const items = batch.map((u) => {
        const item = { key: u.key, token: u.signed.token, name: u.file.name || "file" };
        if (u.meta != null) item.meta = u.meta;
        return item;
      });
      results = (await request(opts.registerUrl, { uploads: items })).uploads;
    } catch (error) {
      for (const upload of batch) finish(upload, { status: "error", error: error.code || "upload_failed" });
      return;
    }

    batch.forEach((upload, i) => {
      const value = results[i];
      if (value && typeof value === "object" && "error" in value && Object.keys(value).length === 1)
        finish(upload, { status: "error", error: value.error });
      else if (value && typeof value === "object" && "existing" in value)
        finish(upload, { status: "existing", value: value.existing });
      else finish(upload, { status: "registered", value });
    });
  }

  async function sendParts(upload) {
    const { file } = upload;
    const url = (action) => `${opts.multipartUrl.replace(/\/$/, "")}/${action}`;
    const store = storage();
    const name = remembered(file);
    setStatus(upload, "uploading");

    try {
      let started = recall(store, name);
      let have = [];

      if (started) {
        try {
          have = (await request(url("list"), named(started))).parts;
        } catch {
          started = null;
        }
      }

      if (!started) {
        const item = { name: file.name || "file", type: file.type || null, bytes: file.size };
        if (upload.checksum) item.checksum = upload.checksum;
        if (upload.meta != null) item.meta = upload.meta;
        const answer = await request(url("start"), item);
        if (answer.existing) {
          upload.setProgress(1);
          return finish(upload, { status: "existing", value: answer.existing });
        }
        started = answer.upload;
        remember(store, name, started);
      }

      upload.key = started.key;
      upload.uploadId = started.upload_id;
      upload.abortParts = () => request(url("abort"), named(started)).catch(() => {});

      const size = started.part_bytes;
      const count = Math.max(Math.ceil(file.size / size), 1);
      const done = new Set(have.map((part) => part.number));
      const sent = new Map(have.map((part) => [part.number, part.bytes]));
      const progress = () => upload.setProgress(Math.min([...sent.values()].reduce((a, b) => a + b, 0) / file.size, 0.99));
      progress();

      const todo = [];
      for (let n = 1; n <= count; n++) if (!done.has(n)) todo.push(n);

      const sendPart = async (n) => {
        const part = file.slice((n - 1) * size, Math.min(n * size, file.size));
        const sum = await partChecksum(part);
        for (let attempt = 0; ; attempt++) {
          if (upload.done) return;
          try {
            const [signed] = (await request(url("sign"), { ...named(started), parts: [sum ? { number: n, checksum: sum } : { number: n }] })).parts;
            await put(signed, part, (fraction) => {
              sent.set(n, part.size * fraction);
              progress();
            }, upload.signal);
            sent.set(n, part.size);
            progress();
            return;
          } catch (error) {
            if (upload.done) return;
            const again = error?.status === 0 || error?.status >= 500 || error?.code === "upload_failed";
            if (!again || attempt >= opts.partRetries) throw error;
            await sleep(500 * 2 ** attempt);
          }
        }
      };

      const workers = Array.from({ length: Math.min(opts.partConcurrency, todo.length) }, async () => {
        while (todo.length && !upload.done) await sendPart(todo.shift());
      });
      await Promise.all(workers);
      if (upload.done) return;

      const answer = await request(url("complete"), { ...named(started), name: file.name || "file" });
      forget(store, name);
      upload.setProgress(1);
      if (answer.existing) finish(upload, { status: "existing", value: answer.existing });
      else finish(upload, { status: "registered", value: answer });
    } catch (error) {
      finish(upload, { status: "error", error: error?.code || "upload_failed" });
    }
  }

  return {
    add,
    on(event, fn) {
      listeners.set(event, [...(listeners.get(event) || []), fn]);
      return () => listeners.set(event, (listeners.get(event) || []).filter((f) => f !== fn));
    },
    subscribe(fn) {
      subscribers.add(fn);
      return () => subscribers.delete(fn);
    },
    getSnapshot,
    clear() {
      const left = uploads.filter((upload) => !upload.done);
      if (left.length !== uploads.length) {
        uploads = left;
        changed();
      }
    },
  };
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

const remembered = (file) => `storehouse:${file.name}:${file.size}:${file.lastModified ?? ""}`;

async function partChecksum(blob) {
  if (!globalThis.crypto?.subtle) return null;
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", await blob.arrayBuffer()));
  return btoa(String.fromCharCode(...digest));
}

const named = ({ key, upload_id, token }) => ({ key, upload_id, token });

function recall(storage, name) {
  try {
    const saved = storage?.getItem(name);
    return saved ? JSON.parse(saved) : null;
  } catch {
    return null;
  }
}

function remember(storage, name, started) {
  try {
    storage?.setItem(name, JSON.stringify({ ...named(started), part_bytes: started.part_bytes }));
  } catch {}
}

function forget(storage, name) {
  try {
    storage?.removeItem(name);
  } catch {}
}

// The page's CSRF token, from the <meta name="csrf-token"> that Phoenix's
// (and Rails') layouts render, unless the app's headers have one.
function csrfHeader(headers) {
  if (Object.keys(headers).some((name) => name.toLowerCase() === "x-csrf-token")) return {};
  const meta = typeof document === "undefined" ? null : document.querySelector('meta[name="csrf-token"]');
  const token = meta && meta.getAttribute("content");
  return token ? { "x-csrf-token": token } : {};
}

function defaultFetch(opts) {
  return async (url, body) => {
    const headers = (typeof opts.headers === "function" ? opts.headers() : opts.headers) || {};
    let response;
    try {
      response = await fetch(url, {
        method: "POST",
        credentials: "same-origin",
        headers: { "content-type": "application/json", accept: "application/json", ...csrfHeader(headers), ...headers },
        body: JSON.stringify(body),
      });
    } catch {
      throw Object.assign(new Error("no answer from the app"), { status: 0, code: "upload_failed" });
    }
    const data = await response.json().catch(() => ({}));
    if (!response.ok)
      throw Object.assign(new Error(data.error || `the app answered ${response.status}`), {
        status: response.status,
        code: data.error || "upload_failed",
        retryAfter: response.headers.get("retry-after"),
      });
    return data;
  };
}
