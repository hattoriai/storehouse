# Changelog

All notable changes to Storehouse are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and Storehouse follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.7.0] - 2026-12-15

`Storehouse.Archive` tells the app each entry as it goes in
(`:on_entry`), and a stream into S3 of any size fits its 10,000 parts.
Nothing in an app's code has to change.

### Added

- **`Storehouse.Archive`'s `:on_entry`.** `stream/2` and `store/3` call
  it with each entry's name once its bytes are in the archive, in order,
  with any format: to tell a person how far an export is ("12 of 40
  stories"). `store_later/3` does not keep it, as a job keeps no function.

### Fixed

- **A large archive, upload or copy fits S3's 10,000 parts.** A stream
  into S3 (`stream_open/2`) kept `:part_size` (8 MiB) whatever its size,
  so one past about 78 GiB failed at its 10,001st part. It now goes in
  larger parts when its size is known: `Storehouse.Archive.store/3` gives
  the most the archive can be (`:max_bytes`), an upload streamed through
  the app the size the browser gave, and a copy the file's (`:bytes`). A
  stream of unknown size keeps `:part_size`.

## [0.6.1] - 2026-12-15

`Storehouse.S3` stores a file of any size: past `:multipart_threshold`,
in the parts of a multipart upload. Nothing in an app's code has to
change.

### Fixed

- **`Storehouse.S3` stores a large file in parts.** `put/3` (and so
  `Storehouse.store/2`) sent every file in one `PUT`, which S3 and R2
  refuse past 5 GiB: an export of a few gigabytes could not be stored. A
  file past `:multipart_threshold` (100 MiB by default) now goes in the
  parts of a multipart upload, read from the disk `:part_size` at a time,
  two on their way at once, each with its checksum, as an upload streamed
  through the app does. A part that fails ends the upload, and nothing of
  it stays in the bucket. A file that would need more than S3's 10,000
  parts goes in larger ones, so a file of any size can be stored.
  `multipart_threshold: :infinity` keeps one `PUT` for every file, for a
  store that has no multipart API or refuses its checksums.

## [0.6.0] - 2026-12-01

A stored file says which store it is in, by the store's name, and files
move from one store to another with their records. Files are stored from
memory or a data URL, an image's sides and shape are checked, S3 keeps
files encrypted with a KMS key and in a storage class, and Igniter sets
Storehouse up and upgrades it.

To upgrade from 0.5, nothing in an app's code has to change: an app that
names no stores works as before. To have files record their store, name
the stores, `config :storehouse, stores: [media: MyApp.Media, ...]`, and,
when you choose, write the names into the files stored before with
`mix storehouse.backfill_store_names`; with Igniter,
`mix igniter.upgrade storehouse` names the stores and prints those
commands. The [Upgrading](upgrading.html) guide has the steps. Three
things work differently:

- **Breaking:** a library of files (`Storehouse.Ecto.Blob`) keeps its
  store's name in `store`, `"media"`, where it kept the module's,
  `"MyApp.Media"`; the default store's is `"default"`. A row as it was is
  still read, and `mix storehouse.backfill_store_names --schema
  Storehouse.Ecto.Blob` gives it the name. A store the list leaves out is
  still kept by its module's name. Code that reads `blob.store` as a
  module's name reads `Storehouse.fetch_store/1` of it instead.
- **Breaking:** a blob whose store is neither a name of the list nor a
  store module of the app raises when it is used, where it used the
  default store, and could reach another file under the same key.
- A file's map and JSON (`Storehouse.File.to_map/2`, the batch upload's
  response, a record's column) have `"store"`. Code that compares them
  whole sees one more key.

### Added

- `Storehouse.store_bytes/2` stores a file held in memory, and
  `Storehouse.store_data_url/2` one sent as a base64 data URL, both
  checked by their bytes as `store/2` checks a file, with its options;
  past `:max_bytes`, refused before they are written or decoded.
- An image's sides and shape are checked from its bytes, as its size
  is: `:min_width`, `:min_height`, `:max_width`, `:max_height` and
  `:aspect_ratio` (`{16, 9}` to 1%, `:square`, `:landscape`,
  `:portrait`), in `store/2`, direct, streamed and tus uploads,
  `Storehouse.Live` and `Storehouse.Ecto.put_file/4`, which says "is too
  small" or "is not of the right shape" (`Storehouse.Check.dimensions/3`).
  The client's error codes have `"too_small"` and `"wrong_aspect_ratio"`.
- `Storehouse.S3`'s `:server_side_encryption` (`"AES256"`, `"aws:kms"`,
  `"aws:kms:dsse"`), `:kms_key_id`, `:bucket_key` and `:storage_class`:
  how the bucket keeps each file, sent with every file written, stored,
  uploaded from the browser (signed), streamed, in parts or copied.
- `config :storehouse, stores:` names the stores (`Storehouse.stores/0`,
  `Storehouse.fetch_store/1`). `store: :media` picks one in any call, an
  Ecto field, `Storehouse.Live.allow/3`, `Storehouse.Redirect` and
  `Storehouse.Local.Plug`; `copy/2`, `copy_prefix/2` and
  `mix storehouse.copy` take names. `adapter:` and modules work as before.
- A stored file has its store's name, `Storehouse.File`'s `:store`, in
  its JSON and in a record's column too: an app with more than one store
  (videos in one, other files in another) knows where each file is. A
  module renamed changes the list, not the records. A file stored before,
  or of a store the list leaves out, has none (`nil`).
- `Storehouse.Ecto.backfill_store_names/4` and
  `mix storehouse.backfill_store_names` write their store's name into the
  files that have none, and into a library's rows of a module's name.
- `Storehouse.Ecto.move/4` and `mix storehouse.move` move the files of a
  field, or a library's, from one store to another: each file copied, its
  record then saying the new store, and the old copy deleted. A query
  moves a part of the records at a time, both stores in use meanwhile.
- Both read the records a batch at a time, each batch a job of the app's
  runner (or here, with `now: true`), and can be stopped and run again.
- `mix storehouse.install` (and `mix igniter.install storehouse`), with
  Igniter: the local disk in development and tests, a store in
  production by its provider (`--store s3`, `r2`, `tigris`, `minio`,
  `b2`, `spaces`, `gcs` or `local`) from environment variables, the plug
  of the local disk's files in the endpoint, and with `--library` the
  migration of a library of files. Igniter is an optional dependency.
- `mix igniter.upgrade storehouse` makes the changes a version asks of an
  app's code: to this one, it names the app's stores in
  `config :storehouse, stores:` and prints the commands that write the
  names into the files stored before.

## [0.5.0] - 2026-11-30

A PDF and a video have a preview, and thumbnails drawn from it; files go
on MySQL and SQLite as on PostgreSQL; large files go to the local disk in
parts; and the files no record has are found.

To upgrade from 0.4, nothing in an app's code changes. Three things work
differently:

- An Office document is one by its contents: a ZIP that only claims to be
  a `.docx` is `application/zip`, and refused where only documents are
  taken.
- `Storehouse.Ecto.update/3` and `delete/3` inside a transaction delete
  the files the record let go of once it commits. An app that deleted
  them itself after the commit can stop: deleting them twice is harmless.
- `Storehouse.fetch/2` streams a download into the store, where it did
  into a temporary file.

### Added

- `Storehouse.Ecto` runs on MySQL (8.0.13 or later) and SQLite, as on
  PostgreSQL. A list of files (`{:array, Storehouse.Ecto.File}`) is a
  JSON array in a `:map` column, as the docs now say, on all three; on
  PostgreSQL, a column of an array of maps made before works as it is.
  `Storehouse.Ecto.Migrations` makes the library's tables on all three:
  on MySQL, the indexed columns are `VARCHAR`s (a key of up to 512
  characters). On PostgreSQL the tables are as before.
- `Storehouse.Ecto.Orphans` and `mix storehouse.orphans`: the files of a
  store that no record has (left by a `Repo.update/2`, a `DELETE` in SQL,
  or a job given up), listed, and deleted with `--delete`. Files newer
  than a day, temporary, expiring and variants are never orphans; the
  records are read again before anything is deleted.
- `Storehouse.Local` takes uploads in parts, as `Storehouse.S3` does:
  `Storehouse.presign_multipart/4`, `Storehouse.Plug.Multipart` and the
  JavaScript client send a large file to the local disk a part at a time,
  each signed with its size and checksum, through `Storehouse.Local.Plug`,
  and resumed after a reload. The parts wait under the root, in
  `@multipart/`, which no key names; `Storehouse.Sweeper` gives up the
  uploads never completed. `Storehouse.Tus.Plug` sends its parts there
  too: a tus upload to the local disk no longer waits whole in the
  system's temporary directory.
- Previews: `Storehouse.Analyzer.Preview` makes a PDF's first page and a
  video's frame (MP4, WebM, QuickTime) a JPEG of at most 1600 pixels a
  side, with Poppler's `pdftoppm` and FFmpeg, each run for at most a
  minute. It is kept beside the file's variants
  (`Storehouse.Variants.preview_key/2`), deleted with the file (with no
  variants configured too) and forgotten by a CDN with it;
  `Storehouse.preview_url/2` gives its URL. A PDF's and a video's
  variants, and `Storehouse.Variants.Plug`'s, are drawn from it.
- `Storehouse.Analyzer.Duration`: a video's length, with `ffprobe`.
- `Storehouse.Variants`'s `stored: true` says that a renderer of URLs'
  variants are kept in the store under the variants' prefix (imgproxy's,
  put in R2 by a Cloudflare Worker): `Storehouse.delete/2` and
  `delete_prefix/2` then delete them with their original, as they do a
  drawn variant.
- `Storehouse.Archive.extract/3` unpacks a zip into a directory after
  checking every entry: at most `:max_entries` (50,000) and `:max_bytes`
  (10 GiB), no entry of a megabyte or more compressed past `:max_ratio`
  (100 to one), every name a relative path inside the directory, none
  twice and none there already; an entry larger or smaller than it
  declared is deleted with the rest. It reads `Storehouse.Archive`'s own
  zips.
- `Storehouse.presign_upload/4` with `bytes` `nil` signs an upload of any
  size up to `:max_bytes`, then required: a file another machine makes,
  whose size is known only once made (a PDF a renderer sets).
  `Storehouse.Local.Plug` takes no more; on S3, which cannot bound a `PUT`
  whose length it did not sign, `verify_upload/2` with the same
  `:max_bytes` deletes a larger file.
- `Storehouse.Analyzer.Exif`: a JPEG's, PNG's or WebP's Exif tags (camera,
  lens, exposure, dates, author), as JSON keeps them: text without the
  NULs cameras pad it with, fractions as numbers. Never the location.
- `Storehouse.Archive` takes `{:stored, key, bytes}`, a stored file of a
  size the app has kept: `size/2` asks the store nothing for it.
- `config :storehouse, tmp_dir:`: the directory of the files Storehouse
  writes to the app's disk for a while (an image analyzed or rendered,
  a download with `:analyze`), on a disk of its own for large files
  (`Storehouse.tmp_dir/0`). The default is the system's.

### Changed

- The JavaScript client (`@hattoriai/storehouse/client`):
  - the files of one `add` are presigned in one request once all their
    checksums are read (each went alone when their hashes finished at
    different times);
  - `subscribe`, `getSnapshot` and `clear`: the uploads as frozen
    records, for any framework's store (React's `useSyncExternalStore`);
  - `upload.retry()`; a request to the app is tried again after a
    network error, a `429` or a `5xx`, after its `Retry-After`;
  - `add(files, {meta})` gives each file's presign and register a
    `"meta"`; `Storehouse.Plug.Register`'s `:then` of three arguments has
    the request's items;
  - a lone upload is registered at once, not 400 ms later;
  - `dimensions/1` reads an image's size from its header (JPEG with its
    EXIF orientation, PNG, GIF, WebP), not by decoding it;
  - `headers` may be a function; types for the app's JSON, error codes,
    and the snapshot.
- The npm package has types for its main entry (the LiveView uploader),
  `default` conditions, `sideEffects: false`, and a README of its own.
- `Storehouse.fetch/2` streams the download straight into a store that
  streams (S3, the local disk), with nothing on the app's disk: its first
  bytes are checked before the rest is sent on, and a file refused, or
  the same as one of `:existing`, does not stay. With `:analyze` or
  `:preview`, it is downloaded to `tmp_dir/0` first, as before.
- Office documents are checked by their contents, not by the browser's
  claim. A ZIP is a Word, Excel or PowerPoint document (`.docx`, `.xlsx`,
  `.pptx`) when it has that document's main part (`word/document.xml`,
  …), and an OpenDocument (`.odt`, `.ods`, `.odp`) when its `mimetype`
  entry says so; any other ZIP, one renamed `.docx` or one with macros,
  is `application/zip`. An older Office file (`.doc`, `.xls`, `.ppt`) is
  one by the stream its directory names, and only the claim of a large
  one, whose directory is past the start read, stands. A document is
  found with no claim too, or with another.
- `Storehouse.Batch.register/2` (and `Storehouse.Plug.Register`) asks
  the store about a batch's files at once, eight at a time: their first
  bytes and checksums. A hundred files took some 300 requests one after
  the other. Each is then checked in its order, as before.
- `:existing_many` for a batch (`Storehouse.Batch`, the plugs): a
  function of all its checksums at once that gives a map of those found,
  in place of `:existing`'s one call per file.
- A file `Storehouse.Analyzer.EditMetadata` rewrites has its stored
  variants deleted, to be drawn again from the file as it is now, as well
  as purged from a CDN.
- `Storehouse.Ecto.update/3` and `delete/3` inside a transaction delete
  the files the record let go of once it has committed. Before, they
  deleted none, and the app had to after the commit. A job reads the
  record again and deletes only what it no longer has: after a rollback,
  nothing. With `Storehouse.Runner.Oban` on the same repo, the job is in
  the transaction itself.

### Documentation

- The README says what Storehouse is for, and when a smaller library
  fits better.
- The Serving guide says what a bucket sends with a file (its type, and
  `attachment` for what a browser should not show), what it cannot
  (`nosniff`, a CSP), when that matters (a bucket on a host of your own
  site), and how a CDN in front adds them.

### Fixed

- `Storehouse.Ecto.Usage.record/4` counts the usages it adds itself:
  MySQL counted one already there as added. A blob's id is given to the
  database as it keeps it (its text on SQLite), and `used/3` reads it so.
- On SQLite, which has no `FOR UPDATE`, the analysis saved in a record
  and `Storehouse.Ecto.Usage.delete/3` take the database's write lock as
  their transactions begin, so that analyses saved at once (as
  `mix storehouse.reprocess` saves them) wait for each other rather than
  fail as busy.

## [0.4.2] - 2026-11-30

A phone's videos are recognised, and a photo whose metadata is edited in
place no longer stays in a CDN as it was.

### Fixed

- QuickTime video (`.mov`, what an iPhone records) is recognised from
  its bytes as `video/quicktime`, stored with a `.mov` key and served
  inline, as MP4 is. Before, it was `application/octet-stream`, so an
  upload that accepted `video/quicktime`, as the examples of
  `Storehouse.Plug.Multipart`, `Storehouse.Tus.Plug` and the "Uploads from
  any client" guide do, was refused.
- `Storehouse.Analyzer.EditMetadata` purges a file it rewrites from a CDN
  in front (`Storehouse.Purge`), as a deleted file is. A file's key names
  bytes that never change, so a CDN caches it for a year: after `strip:
  :gps`, it went on serving the photo with its location.

### Documentation

- The README's comparison is checked against each library's code as of
  November 2026, and corrected where it was wrong; the install snippet
  says `~> 0.4`; the JavaScript client is on npm.

## [0.4.1] - 2026-11-30

Storehouse requires the Plug and Vix releases that fix their latest
security and crash bugs, so an app that updates Storehouse gets them too.

### Security

- Storehouse takes plug 1.20.4 or later, for CVE-2026-120287
  (GHSA-qj4r-jh2r-rw3f): `Plug.Parsers.MULTIPART` did not count empty
  headers towards its length limit, so a request could exhaust memory.
  1.20.3 fixed CVE-2026-56814 (files and skipped parts not counted towards
  that limit) and CVE-2026-56813 (`;` in cookie attributes). Storehouse
  parses no request bodies itself, but the apps that use it do.
- With Vix, Storehouse takes 0.43.0 or later. Earlier versions could
  crash the BEAM on certain SVG input, and `Storehouse.Renderer.Vix` and
  the placeholders open uploaded files with libvips. The guides' snippets
  now say `{:vix, "~> 0.43"}`.

## [0.4.0] - 2026-11-10

### Added

- A photograph's own crop: `Storehouse.variant_url/3` and
  `Storehouse.variant/3` take `crop: {x, y, width, height}`, fractions of
  the upright original, for an avatar its owner framed. Each crop is its
  own variant, with its own key and URL; a URL without one is as before.
  `Storehouse.Renderer.Vix` cuts the crop from the original loaded only as
  large as it needs, then fills or fits the preset's box;
  `Storehouse.Renderer.Imgproxy` gives it as `c:` with an `fp` gravity.
  In the plug's URLs the crop is in the query, signed with the new
  `:secret` of `Storehouse.Variants` (32 bytes or more); a crop without its
  signature is `404`. `Storehouse.Variant` has a `:crop` field.

## [0.3.2] - 2026-11-04

### Fixed

- `Storehouse.Local` writes a file beside its key and renames it into
  place, as a streamed upload already did. Before, it copied the file to
  its key directly: a reader could see a part of it, and a copy that
  failed (a full disk) left that part at the key, which nothing removed.
  A put of a key that has a file still replaces it.

## [0.3.1] - 2026-10-26

Storehouse starts `:inets`, whose HTTP dates it reads.

### Fixed

- Storehouse lists `:inets` among its applications: `Storehouse.Proxy`
  (a request's `If-Modified-Since`) and `Storehouse.S3` (a file's
  `Last-Modified`) read HTTP dates with `:httpd_util`, part of `:inets`.
  An app's release without `:inets` failed on those with an
  `UndefinedFunctionError`, and compiling Storehouse as a dependency
  warned that `:httpd_util.convert_request_date/1` was undefined.

## [0.3.0] - 2026-10-26

A store's config may be a function that gives it each time, and a listing
goes on from where it stopped.

### Added

- The config of `Storehouse.S3`, `Storehouse.Local` and `Storehouse.Purge`
  (and of the stores made with `use`) may be `{module, function, args}`:
  a function that gives it each time it is needed, so that an app gives
  keys it keeps encrypted only then, and never leaves them in the
  application's environment.

- `Storehouse.list/2` lists every file of a store for `""`, as
  `copy_prefix/2` copies them (#61); `delete_prefix/2` still refuses it.
- `Storehouse.list/2` and `copy_prefix/2` take `:after`, a key: the files
  after it, to go on from where a listing or a copy stopped. `Storehouse.S3`
  starts there itself (`start-after`), through the new optional callback
  `c:Storehouse.Adapter.list/2`; another store's files before are skipped.

## [0.2.0] - 2026-10-23

### Security

- Storehouse takes plug_crypto 2.2.1 or later, for EEF-CVE-2026-105963
  (GHSA-ffw9-w85g-f2vh): with an argument of the wrong type,
  `Plug.Crypto`'s functions could write the secret they were given to the
  logs, in the stack trace. Storehouse's own call, in `Storehouse.Local`,
  gives it binaries only, but an app that
  updates Storehouse now gets the fixed plug_crypto too.
- An upload's URL straight to S3 is signed with `If-None-Match: *`: the
  bucket takes it only where no file is, so the URL cannot replace a file
  once `verify_upload/2` checked it. The bucket's CORS must allow
  `if-none-match`; a store that refuses the header takes
  `if_none_match: false`.
- `Storehouse.Local.Plug` and the local store put an upload in place
  only where no file is (a link, which fails on one): two uploads of a
  key at once can no longer replace a checked file.
- `:max_pixels` refuses an image whose header gives a side of a million
  pixels or more, which it took as of unknown size.
- `Storehouse.fetch/2`'s `:max_bytes` holds for every answer, a
  redirect's or an error's as much as the file's, and `:timeout` for the
  whole download: with `:httpc`, an answer other than a `200` or `206`
  was read whole, however large. Its file is created where none is.

### Added

- `Storehouse.Ecto.add_files/4` and `remove_file/3`: files added to a
  list field after those the record has, and one taken out by its key,
  deleted from the store once the record is saved. `:max_files` caps a
  list field, an error of the field (`reason: :too_many`). The Ecto guide
  shows a record with many files, and maps Active Storage's calls to
  Storehouse's.

- `storehouse/client` sends the page's CSRF token (its
  `<meta name="csrf-token">`) with each request to the app, unless its
  `headers` give one.

- Resumable uploads by the tus protocol (1.0.0, with creation,
  creation-with-upload, termination and expiration):
  `Storehouse.Tus.Plug`, through the app, into a bucket's multipart
  upload a part at a time (the adapter's `multipart_put/4`), or into a
  file stored when it is whole, checked as every upload is; the uploads
  in progress kept in ETS by `Storehouse.Tus`, which gives up those that
  expired, each in the store it went to, or in a `Storehouse.Tus.State`
  of the app's. One owner has at most `:max_uploads` in progress (10),
  their sizes counted against its room. Tested against tuspy, a tus
  client.

- Very large files sent from the browser straight to the bucket in parts:
  `Storehouse.presign_multipart/4` (checked as `presign_upload/4` is,
  with parts of a size S3 takes), `presign_parts/4` (each part signed
  with its SHA-256), `multipart_parts/3` (what the store has, to go on
  after a reload), `complete_multipart/4` (put together from the store's
  parts, never the browser's word, a missing part or another size
  refused, then checked as `verify_upload/2` checks) and
  `abort_multipart/3`; the adapter callbacks behind them, which
  `Storehouse.S3` has; `Storehouse.Plug.Multipart`, the same as JSON
  endpoints, each request with the token `start` signed (its key, owner,
  size and parts), each part's URL signed for its size; and the
  JavaScript client sending large files in parts, a few at a time, each
  tried again, remembered across reloads.
  `Storehouse.Sweeper` gives up multipart uploads never completed.
- A library of files, optional: `Storehouse.Ecto.Migrations` makes a
  table of files (`storehouse_blobs`, or the app's own names) and of
  which records use them; `Storehouse.Ecto.Blob` puts a stored file in
  it (the same file of the same owner one row, `{:existing, blob}`),
  gives it back as a file, and checks ids are an owner's
  (`owned/4`, `validate_owned/5`); `Storehouse.Ecto.Usage` keeps each
  record's set of files (`record/4`, from ids in JSON as much as in
  columns), says what uses a file (`used_by/3`), and refuses to delete
  one in use (`delete/3`, `{:error, {:in_use, records}}`), with the
  database's foreign key behind it. `Storehouse.Ecto.Blob.Schema` for a
  schema of the app's own.
- A CDN in front: `:cache_control` on `Storehouse.S3` (and per call, on
  `store/2` and `presign_upload/4`) keeps a `Cache-Control` with each
  file, however it came in (stored, presigned and signed, streamed,
  copied or promoted); `Storehouse.Local.Plug` takes `:cache_control`
  too, but for a private store, whose files are `private` and kept no
  longer than their signed URL. `Storehouse.Purge` tells the CDN to forget a file deleted, its
  variants and the app's routes to it, by URL, `Cache-Tag` or prefix, as
  a job of the runner whose arguments never hold the credentials;
  `Storehouse.Purge.Cloudflare` is one purger. `Storehouse.Proxy` streams
  a file the app authorises through the app, with ranges, `ETag`,
  `Last-Modified` and `304`s. A store's `head` gives `:modified_at`.
- Responsive images: `Storehouse.Responsive.resolve/3`, a photograph's
  `src`, `srcset`, `sizes`, size, placeholder, colour and hashes from a
  preset's ladder (never wider than the original, each width at its
  step), as JSON or as `Storehouse.Components.img/1`; `urls/3`, `warm/3`
  and `warm_later/3`, which make its sizes before the first visitor asks
  (in the app, or over HTTP through imgproxy and a CDN), on the app's
  runner, off unless configured; and `Storehouse.Analyzer.Warm`.
- Variants: `Storehouse.variant_url/3` and `Storehouse.variant/3`, by
  presets only (`Storehouse.Variants`: widths or a ladder of them, a box
  to fit or fill, a crop's focus, formats chosen by `Accept`, quality,
  colour profile, metadata), at URLs that change only when their preset
  does. A renderer (`Storehouse.Renderer`) makes them in the app
  (`Storehouse.Renderer.Vix`, libvips: never enlarged, turned per EXIF,
  without metadata), once across a cluster's nodes, stored under
  `variants/<key>/` and served by `Storehouse.Variants.Plug` for a year;
  or gives URLs of a service (`Storehouse.Renderer.Imgproxy`, signed), or
  is the app's own, which refuses an original past `:max_pixels` (200
  MP) by its header. An original deleted, swept or promoted takes its
  variants with it, and one past its time has none.
- Placeholders: `Storehouse.Analyzer.Placeholder`, a step that makes a
  photograph's placeholder while it loads (a tiny WebP, JPEG or PNG as a
  data URI) and its average colour, with libvips through Vix (optional),
  shrinking it as it loads, turned as its EXIF says, in sRGB, with none of
  its metadata. Or as a hash, for a frontend to decode:
  `Storehouse.Analyzer.ThumbHash` and `Storehouse.Analyzer.BlurHash`, of
  `Storehouse.Image.ThumbHash` and `Storehouse.Image.BlurHash`, encoders in plain
  Elixir that give the reference implementations' bytes.
- Archives: `Storehouse.Archive` makes an archive of stored files,
  binaries, the app's functions and streams as a stream (`stream/2`), into
  the store as it is made (`store/3`, S3's multipart upload), or out of
  the request as a job of the app's runner, then the app's function with
  it (`store_later/3`), with nothing on the disk and no more than a chunk
  in memory. Its formats are of `Storehouse.Archive.Format`: zip
  (`Storehouse.Archive.Zip`, the default: deflate where it shrinks, the
  rest in deflate's stored blocks, which say where each file ends;
  AES-256 with a password, ZIP64 past 4 GB or 65,535 files), tar
  (`Storehouse.Archive.Tar`, pax headers, gzipped when it shrinks), or the
  app's. `max_bytes:` splits it in whole archives, `expires_in:` makes it
  expire, and `size/2` gives its size before it is made. Names that could
  leave the folder are refused, and a stored file whose size changed
  stops it.
- Files that expire: `store/2`'s `:expires_in` keeps a file under an
  expiring key (`Storehouse.expiring_key/2`: the prefix
  `Storehouse.expiring_prefix/0`, the days it is kept, when it expires),
  for a bucket's lifecycle rule of that many days; `Storehouse.Sweeper`
  deletes them on stores with none, `Storehouse.expires_at/1` says when,
  and `signed_url/2` never signs past it (`{:error, :expired}` after).
- Reprocessing: `Storehouse.Ecto.reprocess/5` runs analysis steps over
  the files of a field in every record a query gives, a batch at a time
  in the order of the primary key, skipping files that have every step's
  result already (or with `:force`, none), so it can be stopped and run
  again; as jobs of the app's runner, or `now: true` where it is called,
  with `:after` to start after a primary key and `:on_progress`.
  `mix storehouse.reprocess` runs it with its progress.
- Work out of the request, on a runner the app chooses
  (`Storehouse.Runner`): a file's analysis later, deletions later and a
  mirror's copies are jobs (`Storehouse.Job`, a worker and arguments JSON
  holds), kept and retried by the runner. `Storehouse.Runner.Oban` keeps
  them in Oban, through deploys, on the queue and instance of
  `config :storehouse, Storehouse.Runner.Oban`, and is the default when
  the app runs Oban; `Storehouse.Runner.Memory` keeps them in a process of
  the app's otherwise; an app's own module (another job system, a
  workflow engine) takes either's place, in `config :storehouse, :runner`
  or a call's `:runner`. Telemetry `[:storehouse, :job, ...]` for each
  run and each job given up.
- Moving between stores: `Storehouse.copy/2` copies a file from one
  store to another (in S3 itself between buckets the same credentials
  reach, on the disk between two local stores, else a chunk at a time
  with its checksum checked) and `Storehouse.copy_prefix/2` copies many,
  several at once, skipping those already there, so it can run again;
  `mix storehouse.copy` runs it with its progress. `Storehouse.Mirror` is
  a store that writes to a primary and copies each file to its mirrors
  as jobs of the app's runner, retried until they answer, never failing
  the primary's write. The optional adapter callback `uploaded/1` is told
  of a file uploaded straight to the store once `verify_upload/2` keeps
  it. A file streamed to S3 in one request now keeps its checksum there
  too.
- Editing a photo's metadata without re-encoding it, only when asked:
  `Storehouse.Image.JPEG` removes the location (`strip(jpeg, :gps)`, the Exif
  GPS directory zeroed and XMP's GPS properties removed), keeps only the
  tags named (`strip(jpeg, {:keep, tags})`), and writes the author's
  name, copyright and description (`put_tags/2`), in a JPEG's own
  segments, its tables and image data copied byte for byte and an MPF
  index of the pictures after it kept right. `Storehouse.Analyzer.EditMetadata`
  is the step that writes the edited file back over the original, its
  checksum and size now in its result, while the file's `:checksum`
  stays the upload's. It reads only a photo's metadata into memory
  (`Storehouse.Image.JPEG.edit_file/3`). What makes the changes is a
  `Storehouse.Image.MetadataEditor`, Storehouse's own (`Builtin`, JPEG) unless
  the step's `:editor` or `config :storehouse, :metadata_editor` names
  one of the app's, around ExifTool for other types. A step may now give
  `{:ok, result, path}`: the steps after it read the file it left.
- PNG and WebP metadata, edited as a JPEG's: `Storehouse.Image.PNG` (Exif,
  XMP and text chunks, each with its checksum; written tags also as the
  `Author`, `Copyright` and `Description` text readers show; an APNG's
  frames copied) and `Storehouse.Image.WebP` (Exif and XMP chunks, and the
  `VP8X` header's flags; a simple WebP given a header when it is given
  Exif; an animation's frames copied), both reading only the metadata
  chunks into memory. `Storehouse.Image.MetadataEditor.Builtin` edits all
  three.
- Reading a file back: `Storehouse.head/2` (its size, stored type and
  checksum, without reading it), `Storehouse.read/2` (all of it, refused
  past `:max_bytes` before a byte is read), `Storehouse.stream/2` (a chunk
  at a time, as the stream is taken; `Storehouse.ReadError` when the
  store fails halfway) and `Storehouse.download/3` (to a path). The
  optional adapter callbacks `head/1` and `read_range/3`
  (`Storehouse.Local`, `Storehouse.S3`), and telemetry spans for each.
- Cleanup: `Storehouse.list/2` (the files under a prefix, a page at a
  time) and `Storehouse.delete_prefix/2` (a thousand at a time, with S3's
  DeleteObjects), with the optional adapter callbacks `list/1` and
  `delete_many/1`. `Storehouse.delete_later/2` and
  `Storehouse.delete_prefix_later/2` delete as jobs of the app's runner,
  tried again until the store answers, and `Storehouse.Sweeper` deletes
  the temporary files older than a day on stores with no lifecycle rules
  (one node of a cluster at a time; `Storehouse.Sweeper.sweep/1` at
  once).
- `Storehouse.Memory`, a store in memory for tests: every callback, each
  test's files its own (`checkout/0`, `allow/2`, `$callers`) so async
  tests never share them, `fail_next/2` for error paths, and
  `put_upload/2` for the browser's part of a direct upload.
  `Storehouse.Test`: `assert_stored/1`, `refute_stored/1` and
  `stored_files/0`.
- A file's own metadata: `metadata` on `Storehouse.File` (`%{}` by
  default), kept by `Storehouse.Ecto.File`, given with `store/2`'s and
  `verify_upload/2`'s `:metadata` and merged with
  `Storehouse.File.put_metadata/2` and `Storehouse.Ecto.put_metadata/3,4`.
  `Storehouse.Metadata` keeps it to what JSON and `jsonb` hold. Every key
  of it is the app's.
- `Storehouse.File` as JSON (`JSON.Encoder`, and `Jason.Encoder` with
  Jason), without its analysis; `Storehouse.File.to_map/2` chooses what
  goes.
- Work after the upload: `Storehouse.Analyzer`, a step of the app's that
  reads a stored file. What it made of the file is the file's `:analysis`,
  by step name: a `Storehouse.Analysis` (status, result, error, when),
  apart from the metadata, read with `Storehouse.File.analysis/2` and
  `analyzed/2` and kept in the column by `Storehouse.Ecto.File`. `Storehouse.analyze/3` runs steps at once, each once (or again
  with `force: true`), a failure kept with why; `store/2`'s `:analyze`
  runs them on the file just stored, from its path.
  `Storehouse.analyze_later/3` runs them as a job of the app's runner,
  then calls the app's `:then`.
  `Storehouse.Ecto.analyze_later/5`, and `insert/3` and `update/3` with
  `:analyze`, save the results in the record's column. A span per step,
  `[:storehouse, :analyze, ...]`. `Storehouse.Analyzer.Size`, a step that
  asks the store a file's real size and type.
- Files of an owner: `:owner` on `store/2`, `presign_upload/4`,
  `verify_upload/2`, `Storehouse.Live.allow/3` and `consume/3`, and
  `Storehouse.Ecto.put_file/4`, puts keys under the owner's prefix and
  refuses another's (`:not_owner`); `Storehouse.owns?/2` and
  `owner_key/2`. `:room` refuses a file larger than the room left
  (`:storage_full`): at presign by the size declared, at `verify_upload/2`
  by the size the store gives, and as a LiveView upload streams in
  (`mode: :stream`). `Storehouse.usage/2` counts an owner's files in the
  store.
- What happens to files, told as it happens (`Storehouse.Notify`): `:stored`
  (`store/2`, `verify_upload/2`), `:analyzed` (with the steps that ran;
  later analysis once the app's `:then` has it), `:failed` (a step, with
  why) and `:deleted` (a key, or a prefix and its count), to the app's
  `config :storehouse, notify: {module, function, args}`, or a call's
  `notify:`. `Storehouse.Notify.PubSub` broadcasts them on the app's
  `Phoenix.PubSub`, on a topic of the app's.
- The images of cameras and phones, checked by their bytes: HEIC and
  HEIF, AVIF (the primary image's size, cropped and turned as its `clap`
  and `irot` say), TIFF in either byte order (turned as its orientation
  says), and DNG as `image/x-adobe-dng`, a download. `Storehouse.Check.photos/0`
  lists those a page can show beside PNG, JPEG, GIF and WebP;
  `images/0` is as it was.
- The same file again: `:existing`, a function of a checksum, on
  `store/2`, `presign_upload/4` and `verify_upload/2` gives
  `{:existing, file}` for a file the app has, never another owner's, with
  nothing stored (and, at verify, the copy just uploaded deleted).
  `presign_upload/4`'s `:checksum` (hex or Base64,
  `Storehouse.claimed_checksum/1`) signs the upload with it: S3, the local
  plug and `Storehouse.Memory` take only those bytes.
- The JavaScript is on npm as `@hattoriai/storehouse` (the name
  `storehouse` there is another's), published from CI when a release is
  published, by npm's trusted publishing (no token) and with provenance;
  a Phoenix app imports it from `deps/storehouse` as before.
- Several stores: `use Storehouse.S3` and `use Storehouse.Local` define a
  store of the app's own, with its config under its name (or another
  app's, `otp_app:`), usable wherever a store is (`adapter:`). An Ecto
  field's `store:` (`Storehouse.Ecto.File` is now a parameterized type)
  makes its files permanent, deletes them and analyzes them there;
  `Storehouse.Ecto.store/2`. `Storehouse.Local.Plug`'s `:store` serves a
  second local store.
- Uploads from any client: `Storehouse.Batch.presign/2` and `register/2`
  sign and check a batch of uploads straight to the store, one result per
  file (`{:ok, _}`, `{:existing, file}` or `{:error, code}`), the room
  shared by the batch, the same bytes twice in a batch one file. Each
  upload comes with a token, its key and owner signed with the app's
  secret: `register/2` checks only a key with its token, and leaves any
  other file as it is. `Storehouse.Plug.Presign` and
  `Storehouse.Plug.Register` answer them in JSON (and take
  `application/json` only), with the owner, the room and the files the
  app has asked of functions of the conn, the endpoint's
  `secret_key_base`, and the app's own JSON of its records from `:then`.
- `storehouse/client`, in the npm package: the browser's part of uploads
  from any client (`createUploadQueue`), for the presign and register
  plugs, with no dependencies. Each file's SHA-256 read in a Web Worker
  and sent with its presign, the files added together presigned in one
  request, a few sent at once and each tried again on a network error or
  the store's 5xx, registered in batches; a result, progress and cancel
  for each. Types in `storehouse-client.d.mts`.

### Fixed

- The plugs of uploads from any client (`Storehouse.Plug.Presign`,
  `Register`, `Multipart`) lost their options when a server called their
  `init/1` again on options already made (Bandit with `plug: {plug, opts}`).
- `Storehouse.S3` sent a `PUT` without a body (a copy) as
  `application/octet-stream`, whatever type it signed.

### Changed

- Storehouse makes its requests (S3, `fetch/2`, purges, warming) with
  Req, now a dependency, in place of `:httpc`: one HTTP client, which
  streams every answer.
- The README is shorter, and its comparison table plain. Everything
  Storehouse does is in the new Features guide.
- A file with a HEIF `ftyp` box was `application/octet-stream`; it is now
  `image/heic`, `image/heif` or `image/avif`.
- Storehouse's JSON is in one place, a module of its own: the app's
  `config :storehouse, :json_library`, else Elixir's own `JSON` when it
  is there, else Jason. No other part of it calls a JSON library.
- Storehouse takes Elixir 1.17 (with Jason, which 1.17 needs for JSON),
  and CI tests it there too.
- `Storehouse.Ecto.delete_files/2` (and so `update/3` and `delete/3`)
  deletes through `Storehouse.delete_later/2`: retried by the cleaner when
  it runs, at once as before when it does not.

## [0.1.0]

The first release: the storage of Kotoba and Hakushi, taken out of them.

### Added

- `Storehouse.store/2`: a file checked by its bytes and stored under a
  new, safe key, as a `Storehouse.File`, with `:accept`, `:max_bytes`,
  `:max_pixels`, `:key` and `:preview`.
- `Storehouse.Check`: the type of a file from its bytes (PNG, JPEG, GIF
  and WebP images with their width and height, a JPEG's turned as its
  EXIF says; PDF; MP4 and WebM video; ZIP and Office documents; plain
  text), and every other file as `application/octet-stream`.
- `Storehouse.Adapter`, the behaviour of a store (Kotoba's and Hakushi's
  callbacks), `Storehouse.Local` and `Storehouse.Local.Plug`, which serves
  files with their checked type, safe headers and byte ranges.
- `Storehouse.fetch/2`: a file from an address of the hosts an app
  allows, with redirects checked and the download stopped at
  `:max_bytes`.
- `Storehouse.S3`: Amazon S3, and the stores that speak its API
  (Cloudflare R2, MinIO, Tigris, LocalStack), with no other library: it
  signs its requests itself (Signature Version 4).
- Direct uploads: `Storehouse.presign_upload/4` signs an upload the
  browser makes straight to the store (its key, type and size), and
  `Storehouse.verify_upload/2` checks the file there by its first bytes,
  and deletes it when it is not what it said. `Storehouse.Live.allow/3`
  does both for a LiveView upload, with the uploader of `storehouse.js`.
  `Storehouse.Local.Plug` takes direct uploads too, for development.
- Private files: `Storehouse.signed_url/2`, from S3 or the local plug
  (`private: true` serves only signed URLs), and `Storehouse.Redirect`,
  a lasting URL that checks the person and redirects to a signed one.
- `Storehouse.Live.consume/3`: the files of a LiveView upload, each
  stored once, with a result for each.
- Streamed uploads: `Storehouse.Live.allow/3` with `mode: :stream` sends
  a file through the LiveView and on to the store as each chunk comes
  (`Storehouse.Live.Writer`), with no file on the app's disk: to S3 in
  the parts of a multipart upload, each with its checksum, two in flight
  from a process of their own, the upload held back when they are; its
  first bytes checked on the way. The optional adapter callbacks
  `stream_open/2`, `stream_write/2`, `stream_close/1` and `stream_abort/1`
  (`Storehouse.S3`, `Storehouse.Local`).
- Temporary, then permanent: `cache: true` stores a file under the
  temporary prefix (`Storehouse.cache_prefix/0`), and `Storehouse.promote/2`
  makes it permanent with a copy in the store (the optional adapter
  callback `copy/2`: S3's CopyObject, the local disk's copy).
- `Storehouse.Ecto`: files in a record's columns (`Storehouse.Ecto.File`,
  or a list of them), put with `put_file/4`, checked against the field's
  limits, made permanent in the save's transaction, and, with `update/3`
  and `delete/3`, deleted from the store once the record no longer has
  them.
- Checksums: each `Storehouse.File` has the SHA-256 of its bytes
  (`checksum`, Base64), sent to S3 with the file
  (`x-amz-checksum-sha256`), which checks and keeps it;
  `Storehouse.checksum/1` gives it of a copy, and the optional adapter
  callback `checksum/1` gives a stored file's.
- Telemetry: `[:storehouse, :store | :fetch | :presign_upload |
  :verify_upload | :delete, :start | :stop | :exception]` spans, with the
  file or the reason a file was refused.
- Keys (`Storehouse.key/2`, `safe_name/2`, `valid_key?/1`), display names
  (`clean_name/1`) and `safe_url?/1`.
