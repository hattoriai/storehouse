# @hattoriai/storehouse

The browser side of [Storehouse](https://github.com/hattoriai/storehouse),
files for Phoenix: files sent straight from the browser to the store (S3,
R2, or the app's local disk), checked by the app when they land.

```sh
npm install @hattoriai/storehouse
```

## Any frontend: `@hattoriai/storehouse/client`

For React, Vue, Svelte or plain JavaScript, around the app's
`Storehouse.Plug.Presign`, `Storehouse.Plug.Register` and (for large files)
`Storehouse.Plug.Multipart`. No dependencies; ESM, with types.

```js
import { createUploadQueue } from "@hattoriai/storehouse/client"

const queue = createUploadQueue({
  presignUrl: "/files/presign",
  registerUrl: "/files/register",
  multipartUrl: "/files/multipart",
})

const [upload] = queue.add(input.files, { meta: { story: storyId } })
upload.onProgress((fraction) => (bar.value = fraction))
const { status, value, error } = await upload.result
```

- Each file's SHA-256 is read in a Web Worker: a file the app has already
  is never sent (`"existing"`).
- The files of one `add` are signed together, sent a few at a time, each
  tried again after a network error, and registered together.
- Requests to the app are tried again after a network error, a 429 or a
  5xx, after their `Retry-After`; `upload.retry()` tries a failed upload
  again.
- Files past 100 MiB go in parts, each checked by its checksum, and go on
  from where they stopped after a reload.

### The queue as state

`subscribe` and `getSnapshot` give the uploads as frozen records, the same
array until one changes: for any framework's store.

```js
// React
const uploads = useSyncExternalStore(queue.subscribe, queue.getSnapshot)
```

```js
// Svelte
const uploads = readable(queue.getSnapshot(), (set) => queue.subscribe(() => set(queue.getSnapshot())))
```

`queue.clear()` takes the finished ones out.

### Also

`checksum(file)` (SHA-256, hex) and `dimensions(file)` (an image's size
from its header, turned as its EXIF says).

## LiveView: `@hattoriai/storehouse`

The uploader for `Storehouse.Live`'s direct uploads:

```js
import { Uploaders } from "@hattoriai/storehouse"

const liveSocket = new LiveSocket("/live", Socket, { uploaders: Uploaders })
```

In a Phoenix app, the same files are in the Hex package's `priv/static`:
`import {Uploaders} from "storehouse"`.

## Docs

[Uploads from any client](https://hexdocs.pm/storehouse/any_client.html),
[Direct uploads](https://hexdocs.pm/storehouse/direct_uploads.html). The
version is the Hex package's: they are released together.
