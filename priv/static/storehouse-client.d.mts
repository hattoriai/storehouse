// Types of @hattoriai/storehouse/client (storehouse-client.mjs).

export interface QueueOptions {
  /** The app's Storehouse.Plug.Presign. */
  presignUrl: string
  /** The app's Storehouse.Plug.Register. */
  registerUrl: string
  /**
   * Sent with each request to the app: an authorization, a CSRF token; or a
   * function that gives them, asked at each request (a token that changes).
   * The page's `<meta name="csrf-token">` is sent as `x-csrf-token` unless
   * this has one.
   */
  headers?: Record<string, string> | (() => Record<string, string>)
  /** Uploads to the store at once. Default 4. */
  concurrency?: number
  /** Files presigned in one request, at most. Default 50. */
  presignBatchSize?: number
  /** Files registered in one request, at most. Default 10. */
  registerBatchSize?: number
  /** How long a finished upload waits for others to register with, while others are on their way. Default 400 ms. */
  registerMaxWaitMs?: number
  /** Tries again after a network error or the store's 5xx. Default 2. */
  retries?: number
  /** Tries again for a request to the app, after a network error, a 429 or a 5xx (after its Retry-After). Default 3. */
  requestRetries?: number
  /** Read each file's SHA-256 to find the files the app has. Default true. */
  checksum?: boolean
  /** Files larger than this are not read for their checksum. Default 512 MiB. */
  checksumMaxBytes?: number
  /** The app's Storehouse.Plug.Multipart: large files go in parts through it. */
  multipartUrl?: string
  /** Files of this size or more go in parts, with multipartUrl. Default 100 MiB. */
  multipartThreshold?: number
  /** Parts of one file sent at once. Default 4. */
  partConcurrency?: number
  /** Tries again for each part, after a network error or a 5xx. Default 3. */
  partRetries?: number
  /** Where an upload in parts is remembered across reloads. Default localStorage; null for nowhere. */
  storage?: Pick<Storage, "getItem" | "setItem" | "removeItem"> | null
  /**
   * In place of fetch: a JSON POST to the app, giving its answer. To be tried
   * again, an error it throws has `status` (0 for no answer), and may have
   * `retryAfter` (seconds) and `code` (the app's error).
   */
  fetch?: (url: string, body: unknown) => Promise<any>
  /** In place of XMLHttpRequest: the browser's PUT to the store. */
  put?: (
    signed: SignedUpload,
    file: Blob,
    onProgress: (fraction: number) => void,
    signal: AbortSignal
  ) => Promise<void>
}

export interface AddOptions<Meta = unknown> {
  /**
   * Given with each file to the app's Presign and Register (`"meta"` of
   * each item): a story, a purpose, alt text. A function gives each file's.
   */
  meta?: Meta | ((file: File | Blob) => Meta)
}

export interface SignedUpload {
  key: string
  method: string
  url: string
  headers: Record<string, string>
  /** What the app signed, given back to it at register. */
  token?: string
}

export type UploadStatus =
  | "pending"
  | "uploading"
  | "uploaded"
  | "registered"
  | "existing"
  | "error"
  | "cancelled"

/** Storehouse's codes; an app's own refusals may add others. */
export type UploadErrorCode =
  | "not_accepted"
  | "too_large"
  | "too_small"
  | "wrong_aspect_ratio"
  | "storage_full"
  | "invalid_item"
  | "invalid_token"
  | "not_owner"
  | "missing_parts"
  | "wrong_size"
  | "too_many"
  | "upload_failed"
  | (string & {})

export type UploadResult<Registered = unknown, Existing = Registered> =
  /** The app's JSON for the file, as its Register plug gave it. */
  | { status: "registered"; value: Registered }
  /** A file the app has already: not uploaded. */
  | { status: "existing"; value: Existing }
  /** A code to say in the app's own words. */
  | { status: "error"; error: UploadErrorCode }
  | { status: "cancelled" }

export interface Upload<Registered = unknown, Existing = Registered, Meta = unknown> {
  readonly id: number
  readonly file: File | Blob
  readonly meta: Meta | null
  readonly status: UploadStatus
  /** Its key in the store, once presigned. */
  readonly key: string | null
  /** How much is sent, from 0 to 1. */
  readonly fraction: number
  /** Its SHA-256 in hex, once read; null when it was not. */
  readonly checksum?: string | null
  readonly result: Promise<UploadResult<Registered, Existing>>
  onProgress(fn: (fraction: number) => void): void
  cancel(): void
  /** After an error or a cancel, the upload again: its new result. */
  retry(): Promise<UploadResult<Registered, Existing>>
}

/** An upload as `getSnapshot` gives it: frozen, a new object when it changes. */
export interface UploadRecord<Registered = unknown, Existing = Registered, Meta = unknown> {
  readonly id: number
  readonly name: string
  readonly size: number
  readonly type: string | null
  readonly status: UploadStatus
  readonly fraction: number
  readonly key: string | null
  readonly checksum: string | null
  readonly meta: Meta | null
  readonly result: UploadResult<Registered, Existing> | null
}

export interface UploadQueue<Registered = unknown, Existing = Registered, Meta = unknown> {
  add(file: File | Blob, options?: AddOptions<Meta>): Upload<Registered, Existing, Meta>
  add(files: FileList | Iterable<File | Blob>, options?: AddOptions<Meta>): Upload<Registered, Existing, Meta>[]
  on(
    event: "progress" | "uploaded" | "registered" | "existing" | "error" | "cancelled",
    fn: (upload: Upload<Registered, Existing, Meta>, detail?: unknown) => void
  ): () => void
  /** Told of every change of the queue's uploads. Gives the function that stops it. */
  subscribe(fn: () => void): () => void
  /** The uploads, frozen: the same array until one of them changes. */
  getSnapshot(): readonly UploadRecord<Registered, Existing, Meta>[]
  /** The finished uploads (registered, existing, error, cancelled) out of the snapshot. */
  clear(): void
}

export function createUploadQueue<Registered = unknown, Existing = Registered, Meta = unknown>(
  options: QueueOptions
): UploadQueue<Registered, Existing, Meta>
/** The SHA-256 of a file, in hex, or null where the browser cannot read it. */
export function checksum(file: Blob): Promise<string | null>
/** An image's width and height, as the browser draws it, or null. */
export function dimensions(file: Blob): Promise<{ width: number; height: number } | null>
