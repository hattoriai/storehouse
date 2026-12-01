# Upgrading

What changes for an app from one version to the next, and what to do.
The [CHANGELOG](changelog.html) has everything that changed.

With [Igniter](https://hexdocs.pm/igniter), `mix igniter.upgrade storehouse`
updates Storehouse and makes the changes to the app's code each version
asks for, as this guide says them, then prints what is left to run.

## From 0.5

An app's code needs no change: an app that names no stores works as
before. Three things work differently, and two steps, both optional, let
files record the store they are in.

### What works differently

**A library's `store` keeps a name.** `Storehouse.Ecto.Blob` (and a
schema of `use Storehouse.Ecto.Blob.Schema`) writes the name of the
store in `store`: `"default"` for the default store, or a name of
`config :storehouse, stores:`. It wrote the module's name,
`"Storehouse.S3"` or `"MyApp.Media"`. Rows written before are read as
they are, and a store the list leaves out is still written by its
module's name.

Code that reads `blob.store` itself, as a module's name, gets the module
from `Storehouse.fetch_store/1`, which takes both:

```elixir
# Before
module = Module.safe_concat([blob.store])

# Now
{:ok, module} = Storehouse.fetch_store(blob.store)
```

**A blob of a store that is not there raises.** A blob whose `store` is
neither a name of the list nor a store module of the app raises
`ArgumentError` when it is used (`Storehouse.Ecto.Blob.to_file/1`, its
deletion). It used the default store, where another file can have the
same key. A store module renamed, or taken out of the app, is the usual
cause: name the store (below), and its rows are found by their name.

**A file's map has `"store"`.** `Storehouse.File` has `:store`, so its
map (`Storehouse.File.to_map/2`), its JSON, a batch upload's response and
a record's column (`Storehouse.Ecto.File`) have `"store"`: `nil` until
stores are named. A test that compares one of them whole sees one more
key.

### Name the stores

`mix igniter.upgrade storehouse` names the app's store modules (those of
`use Storehouse.S3`, `use Storehouse.Local` and `use Storehouse.Mirror`)
by their last part, and prints the commands of the next step for the
app's fields of files. By hand, give each store the app keeps files in a
name:

```elixir
# config/config.exs
config :storehouse, stores: [media: MyApp.Media, private: MyApp.PrivateFiles]
```

The default store (`config :storehouse, adapter:`) is `"default"`,
unless the list names it. From then on, each file records the name of
the store it went to (`file.store`), calls and fields can pick a store by
it (`store: :media`), and a module renamed changes this list, not the
records. See "A file's store" in the [Stores](stores.html) guide.

### Write the names into the files stored before

Files stored before have no store (`nil`). When you choose, write the
names in, a field at a time, and a library's rows:

```sh
mix storehouse.backfill_store_names --repo MyApp.Repo --schema MyApp.User --field avatar
mix storehouse.backfill_store_names --repo MyApp.Repo --schema MyApp.User --field photos
mix storehouse.backfill_store_names --repo MyApp.Repo --schema Storehouse.Ecto.Blob
```

Each file gets its field's store (`store:` of `Storehouse.Ecto.File`), or
the default; a library's rows that keep a module's name get its name.
The records are read a batch at a time, each batch a job of the app's
runner, so it can run on a live app, be stopped, and run again; `--now`
does the batches in the task. `Storehouse.Ecto.backfill_store_names/4`
does the same from code.

A file whose field says no store, but that was stored in another one
(an `adapter:` given in the call), would get the wrong name. Give such
files theirs first, with `store:` and a query that picks their records,
then run the task for the rest: it leaves the files that have a name.

```elixir
query = from(p in MyApp.Post, where: p.kind == "video")
Storehouse.Ecto.backfill_store_names(MyApp.Repo, query, :attachment, store: :videos)
```
