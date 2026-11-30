// Types of @hattoriai/storehouse (storehouse.js): the LiveView uploader.

type Entry = {
  file: File
  meta: { method: string; url: string; headers?: Record<string, string> }
  progress(percent: number): void
  error(reason?: string): void
}

/** Phoenix LiveView's uploaders, with Storehouse's: `new LiveSocket(…, {uploaders: Uploaders})`. */
export declare const Uploaders: {
  Storehouse(entries: Entry[], onViewError: (fn: () => void) => void): void
}

export default Uploaders
