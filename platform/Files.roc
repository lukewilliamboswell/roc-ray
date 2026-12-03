## Files beneath directory handles, and their typed terminal outcomes.
##
## An app never names a file by an ambient path. It asks `io.files()` for a
## directory handle and names files relative to it:
##
## ```roc
## init! = App.init(
##     { app_id: AppId("dev.example.notes") },
##     |io| {
##         saves = io.files().open_app_data!()?
##         Ok({ saves: saves })
##     },
## )
##
## update! = |model, input, _io| {
##     if input.devices.is_key_pressed(KeyS) {
##         saves = model.saves
##         Task.spawn!(input, || Saved(saves.write_text!({ path: "slot1.json", contents: encode(model) })))
##     }
##     Ok(model)
## }
## ```
##
## Where a handle can come from:
##
## - `open_app_data!`, `open_app_config!`, `open_app_cache!`: the app's private storage under
##   the user's home, created on first use. Needs `App.Config.app_id`.
## - `open_beside_executable!`: the directory the executable is in, read-only -- the
##   app's own bundle.
## - `open_working_directory!` and `open_working_directory_read!`: the launch directory,
##   when the app declares `WorkingDirectory`.
## - `open_dir!` and `open_dir_read!`: a directory a `Directory`,
##   `WorkingDirectory`, or `FilesAny` declaration covers.
## - `accept_drop!` and `accept_arg!`: a file or directory the user dropped on
##   the window or named as an argument, as a `Designated` item.
##
## A `Dir` can write; a `ReadDir` cannot, and `Dir.read_only` narrows one to
## the other. `subdir` narrows either to a directory beneath it. A handle is an
## ordinary value: keep it in the model, pass it to a helper, capture it in a
## task. Code that has the handle can access what is inside that directory,
## and nothing else.
##
## Paths beneath a handle use `RelativePath`: no leading `/`, no drive, no
## backslash, and no empty, `.`, or `..` component. Symbolic links beneath a
## handle are not followed, and an existing link where a write would land is
## not written through.
##
## Two errors say why a target was refused, and they mean different things:
##
## - `PathInvalid`: the path's shape, or a link it meets, is refused. The rule
##   is the same wherever the path would have led, so fix the path.
## - `PermissionDenied`: no grant covers the target. That is a directory no
##   declaration covers, a stub handle, a drop that is not from this cycle, or
##   a string that is not one of the app's arguments. Declare more, or ask
##   the user to choose the item.
##
## Every effect here waits except `subdir`, `read_only`, `dir`,
## `accept_drop!` and `accept_arg!`, which open nothing. A
## waiting effect is legal in `init!`, where it blocks startup, and in tasks,
## where it parks the task; it is refused in `update!` and `render!`.
import Host
import Resource
import Time

Files := [].{

	## A nonempty path with components confined beneath a directory handle.
	RelativePath :: Str.{

		## Validate a dynamic path for use beneath a handle.
		from_str : Str -> Try(RelativePath, [PathInvalid])
		from_str = |path| if (is_safe_relative(path)) Ok(RelativePath.(path)) else Err(PathInvalid)

		## Validate a quoted literal at compile time.
		from_quote : Str -> Try(RelativePath, [BadQuotedBytes(Str)])
		from_quote = |path|
			match from_str(path) {
				Ok(relative) => Ok(relative)
				Err(PathInvalid) => Err(BadQuotedBytes("Expected a nonempty relative path with no drive, backslash, NUL, or empty, dot, or parent component."))
			}

		## The validated path text.
		to_str : RelativePath -> Str
		to_str = |RelativePath.(path)| path

		## Compare validated path text.
		is_eq : _

		## Hash validated path text.
		to_hash : _
	}

	## Select the directory represented by a handle or a path beneath it.
	PathTarget : [ThisDirectory, At(RelativePath)]

	## Permission to read a directory or to read and write it.
	DirectoryMode : Host.DirectoryMode

	## One entry returned by `list!` or `DirectoryCursor.next!`.
	Entry : Host.FilesEntry

	## The filesystem kind relevant to a non-recursive directory walk.
	EntryKind : Host.FilesEntryKind

	## Why `read_text!` produced no UTF-8 string.
	##
	## `PathInvalid` is a path that is not plainly relative, or that meets a
	## symbolic link. `PermissionDenied` is a stub handle, which gives no
	## access. `NotFound` is no file at that path. `TooLarge` is a file past
	## `read_text!`'s 64 kibibyte ceiling, which is a refusal rather than a
	## failure: nothing went wrong and the file is there. `NotUtf8` is a file
	## that was read and is not valid UTF-8, reported rather than delivered as
	## an invalid `Str`. `Busy` is the host's thirty-two file-delivery slots all
	## being held by byte lists an app has retained; nothing was read, and the
	## same call later can succeed. `Unavailable` is the app shutting down
	## while the read was parked.
	##
	## `ReadFailed` is every other refusal, and a permission the process does
	## not have is one of them: the host does not distinguish it from a read
	## that failed for any other reason. `stat!` does, so a path that may be
	## unreadable can be stat'd first to tell the two apart.
	ReadTextError : [PermissionDenied, PathInvalid, NotFound, ReadFailed, Busy, Unavailable, TooLarge, NotUtf8]

	## Why `read_bytes!` produced no byte list.
	##
	## The same tags as `ReadTextError` minus `NotUtf8`, since nothing about
	## the bytes is inspected, and with a much larger ceiling: `TooLarge` here
	## is a file past 16 mebibytes. `ReadFailed` covers a permission denial in
	## exactly the same way.
	ReadBytesError : [PermissionDenied, PathInvalid, NotFound, ReadFailed, Busy, Unavailable, TooLarge]

	## Options for a whole-file read. The ceiling includes the entire file.
	## Zero permits only an empty file.
	ReadBytesRequest := {
		path : RelativePath,
		max_bytes : U64 ?? default_read_bytes_max,
	}

	## Replace a file with UTF-8 text.
	WriteTextRequest : { path : RelativePath, contents : Str }

	## Replace a file with bytes.
	WriteBytesRequest : { path : RelativePath, contents : List(U8) }

	## Whole-file read options for a file that was already designated.
	ReadBytesOptions := {
		max_bytes : U64 ?? default_read_bytes_max,
	}

	## `TooLarge` means the file exceeds the request's limit.
	## `LimitExceedsMax` means the requested limit exceeds the host's 64 MiB
	## per-file maximum. `Busy` means the host cannot admit this read now.
	ReadBytesWithError : [PermissionDenied, PathInvalid, NotFound, ReadFailed, Busy, Unavailable, TooLarge, LimitExceedsMax({ requested : U64, max : U64 })]

	## Why `list!` produced no directory entries.
	##
	## `NotADirectory` is a path that is there and is a file. `TooLarge` is a
	## directory whose listing would exceed 8192 entries or one mebibyte of
	## encoded names, whichever binds first. The rest mean what they mean for a
	## read, `ReadFailed` included. `InvalidName` is a name the host cannot represent as UTF-8.
	ListError : [PermissionDenied, PathInvalid, NotFound, NotADirectory, ReadFailed, Busy, Unavailable, TooLarge, InvalidName]

	## Why a directory cursor could not be opened. `Busy` means the host
	## has no cursor slot or could not admit the worker operation.
	CursorOpenError : [PermissionDenied, PathInvalid, Busy, NotADirectory, NotFound, ReadFailed, Unavailable]

	## A nonempty batch in filesystem order, or the end of the directory.
	CursorBatch : [Entries(List(Entry)), End]

	## Why a cursor could not deliver its next batch.
	##
	## `Busy` means a call already has the cursor or the host could not admit
	## the work. The refused call consumes no entries.
	## `PermissionDenied` is a resource-free stub. `Unavailable` means the
	## app is shutting down. `InvalidName` means the filesystem supplied a
	## name this API cannot represent as UTF-8. `InvalidName` and `ReadFailed`
	## end the enumeration and are returned again by subsequent calls.
	CursorReadError : [PermissionDenied, Busy, InvalidName, ReadFailed, Unavailable]

	## One open, non-recursive directory enumeration. Copies share its
	## position. Drop the final reference to release it, including before
	## reaching the end. This is a live view in filesystem order. While the
	## directory is unchanged it yields each entry once. Concurrent changes
	## may cause entries to be omitted or repeated.
	DirectoryCursor :: Resource.DirectoryCursor.{

		## Resource-free handle for pure tests.
		stub : DirectoryCursor
		stub = DirectoryCursor.(Resource.Handle.stub({}))

		## Advance by up to 64 entries. Once `End` arrives it is returned
		## again on subsequent calls. If a read encounters a terminal error
		## after obtaining entries, those entries are returned first.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it
		## parks the task; refused in `update!` and `render!`.
		next! : DirectoryCursor => Try(CursorBatch, CursorReadError)
		next! = |DirectoryCursor.(handle)|
			match Host.files_cursor_next!(handle) {
				Ok(Batch(entries)) => Ok(Entries(entries))
				Ok(End) => Ok(End)
				Err(PermissionDenied) => Err(PermissionDenied)
				Err(Busy) => Err(Busy)
				Err(InvalidName) => Err(InvalidName)
				Err(ReadFailed) => Err(ReadFailed)
				Err(Unavailable) => Err(Unavailable)
			}
	}

	## What one path is, how big it is, and when it last changed.
	##
	## `size_bytes` is the file's length; for a directory it is whatever the
	## filesystem reports for the directory itself, which is not the size of
	## what is inside it. `modified` is wall-clock time, so it is comparable
	## with `Time.now!` and with a `modified` this app recorded earlier, and it
	## is not comparable with `input.time`.
	Metadata : { kind : EntryKind, size_bytes : U64, modified : Time.Timestamp }

	## Why `stat!` could not describe the path.
	##
	## `NotFound` is nothing at that path, including a path a component of
	## which is a file rather than a directory, and a name this filesystem
	## cannot represent. `AccessRefused` is a directory on the way to the path
	## this process may not look inside -- the one failure a stat can name that
	## a read cannot. `PathInvalid` and `PermissionDenied` mean what they mean
	## for a read, except that a link at the end of the path is described as
	## `Other` rather than refused. `Unavailable` is the app shutting down while the stat was
	## parked, and `ReadFailed` is every other refusal.
	##
	## There is no `Busy`: a stat holds no host-owned payload, so there is no
	## delivery slot for it to run out of.
	MetadataError : [NotFound, AccessRefused, PathInvalid, PermissionDenied, ReadFailed, Unavailable]

	## Why a write did not leave the file on disk. This is `Files`' own
	## `WriteError`; `Stdout` and `Stderr` declare a different one under the
	## same name, for the different things a stream write can refuse.
	##
	## `NotFound` means a component of the path is a file rather than a
	## directory, or names something that cannot be created; the missing
	## directories a write would otherwise trip over are created for it.
	## `NoSpace` is the filesystem being full or over quota. `AccessRefused` is
	## the operating system refusing the write, such as a read-only file or
	## filesystem. `PathInvalid` is a path that is not plainly relative, one
	## that meets a symbolic link, or an existing symbolic link at the path
	## itself. `PermissionDenied` is a stub handle. `WriteFailed` is every
	## other refusal the host cannot name more precisely.
	WriteError : [NotFound, AccessRefused, PathInvalid, PermissionDenied, NoSpace, WriteFailed, Unavailable]

	## Why a directory handle could not be opened.
	##
	## `PermissionDenied` is a directory no declaration covers. `PathInvalid`
	## is a declared path with a `..` component, which only `FilesAny` can
	## cover; only `open_dir!` and `open_dir_read!` return it. `NotFound` is
	## a read-only directory that is not there -- a writable one is created --
	## and `NotADirectory` is a path that is there and is a file.
	## `AccessRefused` is the operating system refusing to open it, and
	## `OpenFailed` is every other refusal. `Unavailable` is the app shutting
	## down while the open was parked.
	OpenError : [PermissionDenied, PathInvalid, NotFound, NotADirectory, AccessRefused, OpenFailed, Unavailable]

	## A directory the app may read beneath, and nothing else.
	##
	## Get one from `io.files()`, from `Dir.read_only`, or from `subdir`.
	ReadDir :: { authority : Resource.Authority, root : Str, prefix : Str }.{

		## Resource-free handle for pure tests. Every effect through it is
		## `PermissionDenied`.
		stub : ReadDir
		stub = ReadDir.(stub_handle)

		## The directory `path` names beneath this one. Pure: nothing is
		## opened, and a directory that is not there is found out on first use.
		subdir : ReadDir, RelativePath -> ReadDir
		subdir = |ReadDir.(handle), path| ReadDir.({ ..handle, prefix: joined(handle.prefix, path.to_str()) })

		## Read a bounded UTF-8 file into a `Str`: at most 64 kibibytes, and a
		## file past that is `TooLarge` rather than truncated. One that is not
		## valid UTF-8 is `NotUtf8` rather than an invalid `Str`.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		read_text! : ReadDir, RelativePath => Try(Str, ReadTextError)
		read_text! = |ReadDir.(handle), path| perform_read_text!(handle, path.to_str())

		## Read a bounded file as ordinary Roc bytes: at most 16 mebibytes, and
		## a file past that is `TooLarge`.
		##
		## As with `read_bytes_with!`, a sublist retains the entire backing
		## allocation. `List.release_excess_capacity` copies out the part worth
		## keeping.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		read_bytes! : ReadDir, RelativePath => Try(List(U8), ReadBytesError)
		read_bytes! = |ReadDir.(handle), path| perform_read_bytes!(handle, path.to_str())

		## Read the entire file within the request's ceiling. The worker hands
		## its buffer to Roc without a payload copy.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it
		## parks the task; refused in `update!` and `render!`.
		read_bytes_with! : ReadDir, ReadBytesRequest => Try(List(U8), ReadBytesWithError)
		read_bytes_with! = |ReadDir.(handle), { path, max_bytes }| perform_read_bytes_with!(handle, path.to_str(), max_bytes)

		## List one directory without walking its children. `ThisDirectory`
		## selects this handle's directory. Entry order is the filesystem's, unsorted.
		## A listing is bounded at 8192 entries and one mebibyte of encoded
		## names, and a directory past either is `TooLarge`.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		list! : ReadDir, PathTarget => Try(List(Entry), ListError)
		list! = |ReadDir.(handle), path| perform_list!(handle, path)

		## Open a cursor beneath this handle. Use `""` to enumerate the
		## handle's own directory. The host admits up to 16 open or opening
		## cursors, including cursors retained at end of input.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it
		## parks the task; refused in `update!` and `render!`.
		open_cursor! : ReadDir, PathTarget => Try(DirectoryCursor, CursorOpenError)
		open_cursor! = |ReadDir.(handle), path| perform_open_cursor!(handle, path)

		## What one path is, how big it is, and when it last changed; `""` is
		## this handle's own directory. A symbolic link is reported as `Other`
		## rather than followed.
		##
		## Polling `modified` from a task, sleeping between stats, is how an app
		## hot-reloads a shader, a level, or a dataset it did not write.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		stat! : ReadDir, PathTarget => Try(Metadata, MetadataError)
		stat! = |ReadDir.(handle), path| perform_stat!(handle, path)

		## Internal bridge for platform operations that open things beneath a
		## handle, such as an asset store or a database.
		for_host : ReadDir -> Resource.Dir
		for_host = |ReadDir.(handle)| Resource.Dir.for_host(handle)
	}

	## A directory the app may read and write beneath, and nothing else.
	##
	## Get one from `io.files()` or from `subdir`.
	Dir :: { authority : Resource.Authority, root : Str, prefix : Str }.{

		## Resource-free handle for pure tests. Every effect through it is
		## `PermissionDenied`.
		stub : Dir
		stub = Dir.(stub_handle)

		## The same directory, without the right to write.
		read_only : Dir -> ReadDir
		read_only = |Dir.(handle)| ReadDir.(handle)

		## The directory `path` names beneath this one. Pure, as for `ReadDir`;
		## a missing directory is created by the first write into it.
		subdir : Dir, RelativePath -> Dir
		subdir = |Dir.(handle), path| Dir.({ ..handle, prefix: joined(handle.prefix, path.to_str()) })

		## As `ReadDir.read_text!`.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		read_text! : Dir, RelativePath => Try(Str, ReadTextError)
		read_text! = |Dir.(handle), path| perform_read_text!(handle, path.to_str())

		## As `ReadDir.read_bytes!`.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		read_bytes! : Dir, RelativePath => Try(List(U8), ReadBytesError)
		read_bytes! = |Dir.(handle), path| perform_read_bytes!(handle, path.to_str())

		## As `ReadDir.read_bytes_with!`.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		read_bytes_with! : Dir, ReadBytesRequest => Try(List(U8), ReadBytesWithError)
		read_bytes_with! = |Dir.(handle), { path, max_bytes }| perform_read_bytes_with!(handle, path.to_str(), max_bytes)

		## As `ReadDir.list!`.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		list! : Dir, PathTarget => Try(List(Entry), ListError)
		list! = |Dir.(handle), path| perform_list!(handle, path)

		## As `ReadDir.open_cursor!`.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it
		## parks the task; refused in `update!` and `render!`.
		open_cursor! : Dir, PathTarget => Try(DirectoryCursor, CursorOpenError)
		open_cursor! = |Dir.(handle), path| perform_open_cursor!(handle, path)

		## As `ReadDir.stat!`.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		stat! : Dir, PathTarget => Try(Metadata, MetadataError)
		stat! = |Dir.(handle), path| perform_stat!(handle, path)

		## Replace a file's contents with a `Str`, creating it and any missing
		## directories on the way. The write replaces the whole file: there is
		## no append, and no partial write is reported as success. An existing
		## symbolic link at the path is refused rather than written through.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		write_text! : Dir, WriteTextRequest => Try({}, WriteError)
		write_text! = |Dir.(handle), { path, contents }| perform_write_text!(handle, { path, contents })

		## Replace a file's contents with ordinary Roc bytes, exactly as
		## `write_text!` does with a string.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		write_bytes! : Dir, WriteBytesRequest => Try({}, WriteError)
		write_bytes! = |Dir.(handle), { path, contents }| perform_write_bytes!(handle, { path, contents })

		## Internal bridge for platform operations that open things beneath a
		## handle, such as a database.
		for_host : Dir -> Resource.Dir
		for_host = |Dir.(handle)| Resource.Dir.for_host(handle)
	}

	## One file or directory the user chose for the app: dropped on its window,
	## or named as an argument when it was launched. The user's choice counts
	## as permission, so none is declared, and the handle gives access to
	## exactly that item and nothing beside it.
	##
	## Read it as a file with `read_text!`, `read_bytes!`, and `stat!`, or,
	## when it is a directory, open what is inside it with `dir`.
	Designated :: { authority : Resource.Authority, path : Str, parent : Str, name : Str }.{

		## Resource-free handle for pure tests. Every effect through it is
		## `PermissionDenied`.
		stub : Designated
		stub = Designated.({ authority: Resource.Authority.stub, path: "", parent: "", name: "" })

		## The absolute path that was designated, for showing to the user.
		path : Designated -> Str
		path = |Designated.(item)| item.path

		## Read the designated file into a `Str`, as `ReadDir.read_text!` does.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		read_text! : Designated => Try(Str, ReadTextError)
		read_text! = |Designated.(item)| perform_read_text!(parent_handle(item), item.name)

		## Read the designated file as bytes, as `ReadDir.read_bytes!` does.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		read_bytes! : Designated => Try(List(U8), ReadBytesError)
		read_bytes! = |Designated.(item)| perform_read_bytes!(parent_handle(item), item.name)

		## Read this designated file within an explicit byte ceiling.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		read_bytes_with! : Designated, ReadBytesOptions => Try(List(U8), ReadBytesWithError)
		read_bytes_with! = |Designated.(item), { max_bytes }| perform_read_bytes_with!(parent_handle(item), item.name, max_bytes)

		## What the designated item is, how big it is, and when it last changed.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		stat! : Designated => Try(Metadata, MetadataError)
		stat! = |Designated.(item)| perform_stat_at!(parent_handle(item), At(item.name))

		## The designated item as a directory, when it is one. Pure; an item that
		## is not a directory is found out on first use.
		dir : Designated -> ReadDir
		dir = |Designated.(item)| ReadDir.({ authority: item.authority, root: item.path, prefix: "" })
	}

	## Opaque filesystem authority supplied by App.Io: where directory handles
	## come from.
	Access :: Resource.Authority.{

		## Private platform construction; no application can manufacture the argument.
		for_host : Resource.Authority -> Access
		for_host = |authority| Access.(authority)

		## The app's private data directory, created on first use: saves,
		## databases, anything the app keeps for itself. Needs
		## `App.Config.app_id`; without one the app stops, naming it.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		open_app_data! : Access => Try(Dir, OpenError)
		open_app_data! = |Access.(authority)| open_root!(authority, { root: AppData, mode: ReadWrite }) |> map_dir

		## The app's private configuration directory, created on first use.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		open_app_config! : Access => Try(Dir, OpenError)
		open_app_config! = |Access.(authority)| open_root!(authority, { root: AppConfig, mode: ReadWrite }) |> map_dir

		## The app's private cache directory, created on first use: files it
		## can recreate if the user clears it.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		open_app_cache! : Access => Try(Dir, OpenError)
		open_app_cache! = |Access.(authority)| open_root!(authority, { root: AppCache, mode: ReadWrite }) |> map_dir

		## The directory the executable is in, read-only: the app's own bundle.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		open_beside_executable! : Access => Try(ReadDir, OpenError)
		open_beside_executable! = |Access.(authority)| open_root!(authority, { root: BesideExecutable, mode: ReadOnly }) |> map_read_dir

		## The launch directory, writable. Needs `WorkingDirectory(ReadWrite)`.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		open_working_directory! : Access => Try(Dir, OpenError)
		open_working_directory! = |Access.(authority)| open_root!(authority, { root: WorkingDirectory, mode: ReadWrite }) |> map_dir

		## The launch directory, read-only. Needs `WorkingDirectory` in either
		## mode.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		open_working_directory_read! : Access => Try(ReadDir, OpenError)
		open_working_directory_read! = |Access.(authority)| open_root!(authority, { root: WorkingDirectory, mode: ReadOnly }) |> map_read_dir

		## A declared directory, writable. A directory that is not there is
		## created, with any missing parents, so the first run of an app finds
		## an empty directory rather than `NotFound`.
		##
		## An absolute path names the directory directly; a relative one is
		## opened beneath the working directory. Whether a declaration covers
		## the path is decided from its text, not by asking the filesystem:
		##
		## - `Directory(dir, ReadWrite)` covers `dir` and every path beneath it
		##   written the same way: an absolute declaration covers absolute
		##   paths, a relative one covers relative paths.
		## - `WorkingDirectory(ReadWrite)` covers every relative path.
		## - `FilesAny(ReadWrite)` covers every path.
		##
		## A path no declaration covers is `PermissionDenied`. A path with a
		## `..` component is `PathInvalid` unless `FilesAny` covers it, because
		## its text alone does not say where it leads. The declared directory is
		## taken as named, links and all; past it, the path is opened one
		## component at a time, and a symbolic link on the way is `PathInvalid`,
		## so a link inside a declared directory cannot lead the handle outside
		## it. Under `FilesAny`, links are followed. Links beneath the handle
		## never are.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		open_dir! : Access, Str => Try(Dir, OpenError)
		open_dir! = |Access.(authority), path| open_root!(authority, { root: Declared(path), mode: ReadWrite }) |> map_dir

		## Accept a file or directory the user dropped on the window, from the
		## `update!` whose `input.dropped` delivered it.
		##
		## ```roc
		## update! = |model, input, io| {
		##     for drop in input.dropped {
		##         match io.files().accept_drop!(drop.path) {
		##             Ok(item) => Task.spawn!(input, || Opened(item.path(), item.read_bytes!()))
		##             Err(PermissionDenied) => {}
		##         }
		##     }
		##     Ok(model)
		## }
		## ```
		##
		## Only a path the host delivered this cycle is accepted; a string made
		## up, or kept from an earlier cycle, is `PermissionDenied`. Nothing is
		## opened, so it is legal wherever a drop can be seen.
		##
		## Legal in `init!`, `update!`, and tasks; refused in `render!`.
		accept_drop! : Access, Str => Try(Designated, [PermissionDenied])
		accept_drop! = |Access.(authority), path| designate!(authority, Drop(path))

		## Accept a file or directory named as an application argument, such
		## as `my-tool data.csv`. The operator naming it is the grant.
		##
		## Only a string byte-identical to one of the app's arguments (what
		## `io.read_args!()` returns in `init!`) is accepted, and the item is
		## read-only. Anything else is `PermissionDenied`: the operator did not
		## name it. A relative argument names an item beneath the directory the
		## app was launched in, fixed when it is accepted. Legal in `init!`,
		## `update!`, and tasks; refused in `render!`.
		accept_arg! : Access, Str => Try(Designated, [PermissionDenied])
		accept_arg! = |Access.(authority), arg| designate!(authority, Arg(arg))

		## A declared directory, read-only, covered by a declaration in either
		## mode. Coverage is decided as for `open_dir!`, but nothing is created:
		## a directory that is not there is `NotFound`.
		##
		## Legal in `init!`, where it blocks startup, and in tasks, where it parks
		## the task; refused in `update!` and `render!`.
		open_dir_read! : Access, Str => Try(ReadDir, OpenError)
		open_dir_read! = |Access.(authority), path| open_root!(authority, { root: Declared(path), mode: ReadOnly }) |> map_read_dir
	}

}

## A handle's root, as the host resolved it, and the relative path of the
## directory it names beneath that root. The root is where every operation
## starts walking, so a `subdir` can never be reached through a link.
Handle : { authority : Resource.Authority, root : Str, prefix : Str }

stub_handle : Handle
stub_handle = { authority: Resource.Authority.stub, root: "", prefix: "" }

## Resolve a path selector beneath the handle's already validated prefix.
target_for_host : Str, Files.PathTarget -> Host.FilesTarget
target_for_host = |prefix, target|
	match target {
		ThisDirectory if prefix == "" => ThisDirectory
		ThisDirectory => At(prefix)
		At(path) => At(joined(prefix, path.to_str()))
	}

joined : Str, Str -> Str
joined = |prefix, path|
	if prefix == "" {
		path
	} else if path == "" {
		prefix
	} else {
		"${prefix}/${path}"
	}

## Mirrors `isSafeRelative` in `src/confined_path.zig`, which the host checks
## again on every use.
is_safe_relative : Str -> Bool
is_safe_relative = |path|
	if path == "" or Str.starts_with(path, "/") or Str.contains(path, "\\") or Str.contains(path, ":") or Str.contains(path, "\u(0)") {
		Bool.False
	} else {
		Str.split_on(path, "/").all(|part| part != "" and part != "." and part != "..")
	}

## An ordinary nested file path is relative.
expect is_safe_relative("saves/slot1.json")

## Parent traversal is refused.
expect !is_safe_relative("../up")

## A dot component is refused.
expect !is_safe_relative("a/./b")

## An absolute path is refused.
expect !is_safe_relative("/etc")

## An empty path component is refused.
expect !is_safe_relative("a//b")

## An empty path is refused for subdirectories.
expect !is_safe_relative("")

## A drive-qualified path is refused.
expect !is_safe_relative("C:x")

## The Roc constructor accepts the same common nested paths as the host.
expect List.all(["a.txt", "dir/a.txt", "a/b/c"], |path| Files.RelativePath.from_str(path).map_ok(|relative| relative.to_str()) == Ok(path))

## The Roc constructor rejects the same invalid paths as the host.
expect List.all(
	["", "/etc/passwd", "../up", "a/../b", "./a", "a//b", "a/", "a\\b", "C:x", "a\u(0)b"],
	|path| Files.RelativePath.from_str(path) == Err(PathInvalid),
)

## A quoted path is validated with the same constructor.
expect {
	path : Files.RelativePath
	path = "saves/config.json"
	path.to_str() == "saves/config.json"
}

## A malformed path literal returns a compile-time diagnostic.
expect match Files.RelativePath.from_quote("../outside") {
	Err(BadQuotedBytes(_)) => True
	Ok(_) => False
}

## A root selector encodes the directory itself.
expect target_for_host("", ThisDirectory) == ThisDirectory

## A relative selector encodes its validated path.
expect target_for_host("profile", At("saves")) == At("profile/saves")

## Selecting a narrowed handle itself keeps its prefix.
expect target_for_host("profile", ThisDirectory) == At("profile")

## An empty prefix keeps the relative path.
expect joined("", "a") == "a"

## An empty relative path keeps the prefix.
expect joined("a", "") == "a"

## A nested path is joined beneath its prefix.
expect joined("a", "b/c") == "a/b/c"

designate! : Resource.Authority, Host.FilesDesignation => Try(Files.Designated, [PermissionDenied])
designate! = |authority, source|
	match Host.files_designate!(authority, source) {
		Ok(item) => Ok(Files.Designated.({ authority, path: item.path, parent: item.parent, name: item.name }))
		Err(PermissionDenied) => Err(PermissionDenied)
	}

parent_handle : { authority : Resource.Authority, path : Str, parent : Str, name : Str } -> Handle
parent_handle = |item| { authority: item.authority, root: item.parent, prefix: "" }

open_root! : Resource.Authority, Host.FilesOpenRootArgs => Try(Handle, Files.OpenError)
open_root! = |authority, args|
	match Host.files_open_root!(authority, args) {
		Ok(path) => Ok({ authority, root: path, prefix: "" })
		Err(AccessRefused) => Err(AccessRefused)
		Err(NotADirectory) => Err(NotADirectory)
		Err(NotFound) => Err(NotFound)
		Err(OpenFailed) => Err(OpenFailed)
		Err(PathInvalid) => Err(PathInvalid)
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(Unavailable) => Err(Unavailable)
	}

map_dir : Try(Handle, err) -> Try(Files.Dir, err)
map_dir = |result| result.map_ok(|handle| Files.Dir.(handle))

map_read_dir : Try(Handle, err) -> Try(Files.ReadDir, err)
map_read_dir = |result| result.map_ok(|handle| Files.ReadDir.(handle))

## Re-lift a write's closed error union onto the open one `Files` exposes.
lifted : Try({}, Host.FilesWriteError) -> Try({}, Files.WriteError)
lifted = |result|
	match result {
		Ok({}) => Ok({})
		Err(NoSpace) => Err(NoSpace)
		Err(NotFound) => Err(NotFound)
		Err(AccessRefused) => Err(AccessRefused)
		Err(PathInvalid) => Err(PathInvalid)
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(Unavailable) => Err(Unavailable)
		Err(WriteFailed) => Err(WriteFailed)
	}

## Private handle-taking implementations. Each passes the handle's root and
## the path beneath it; the host checks the path again and walks it without
## following a link.
perform_read_text! : Handle, Str => Try(Str, Files.ReadTextError)
perform_read_text! = |handle, path|
	match Host.files_read_text!(handle.authority, { root: handle.root, path: joined(handle.prefix, path) }) {
		# closed error union to open error union
		Ok(contents) => Ok(contents)
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(PathInvalid) => Err(PathInvalid)
		Err(Busy) => Err(Busy)
		Err(NotFound) => Err(NotFound)
		Err(NotUtf8) => Err(NotUtf8)
		Err(ReadFailed) => Err(ReadFailed)
		Err(TooLarge) => Err(TooLarge)
		Err(Unavailable) => Err(Unavailable)
	}

default_read_bytes_max : U64
default_read_bytes_max = 16 * 1024 * 1024

perform_read_bytes! : Handle, Str => Try(List(U8), Files.ReadBytesError)
perform_read_bytes! = |handle, path|
	read_bytes_result(
		Host.files_read_bytes!(handle.authority, { root: handle.root, path: joined(handle.prefix, path), max_bytes: default_read_bytes_max }),
		|_limit| crash "Files.read_bytes!: the host must admit the default per-file limit",
	)

perform_read_bytes_with! : Handle, Str, U64 => Try(List(U8), Files.ReadBytesWithError)
perform_read_bytes_with! = |handle, path, max_bytes|
	read_bytes_result(
		Host.files_read_bytes!(handle.authority, { root: handle.root, path: joined(handle.prefix, path), max_bytes }),
		|limit| Err(LimitExceedsMax(limit)),
	)

read_bytes_result : Try(List(U8), Host.FilesReadBytesError), ({ requested : U64, max : U64 } -> Try(List(U8), _)) -> Try(List(U8), _)
read_bytes_result = |result, on_limit_exceeded|
	match result {
		Ok(bytes) => Ok(bytes)
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(PathInvalid) => Err(PathInvalid)
		Err(Busy) => Err(Busy)
		Err(NotFound) => Err(NotFound)
		Err(ReadFailed) => Err(ReadFailed)
		Err(TooLarge) => Err(TooLarge)
		Err(Unavailable) => Err(Unavailable)
		Err(LimitExceedsMax(limit)) => on_limit_exceeded(limit)
	}

perform_list! : Handle, Files.PathTarget => Try(List(Files.Entry), Files.ListError)
perform_list! = |handle, path|
	match Host.files_list!(handle.authority, { root: handle.root, target: target_for_host(handle.prefix, path) }) {
		# closed error union to open error union
		Ok(entries) => Ok(entries)
		Err(InvalidName) => Err(InvalidName)
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(PathInvalid) => Err(PathInvalid)
		Err(Busy) => Err(Busy)
		Err(NotADirectory) => Err(NotADirectory)
		Err(NotFound) => Err(NotFound)
		Err(ReadFailed) => Err(ReadFailed)
		Err(TooLarge) => Err(TooLarge)
		Err(Unavailable) => Err(Unavailable)
	}

perform_open_cursor! : Handle, Files.PathTarget => Try(Files.DirectoryCursor, Files.CursorOpenError)
perform_open_cursor! = |handle, path|
	match Host.files_open_cursor!(handle.authority, { root: handle.root, target: target_for_host(handle.prefix, path) }) {
		Ok(cursor) => Ok(Files.DirectoryCursor.(cursor))
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(PathInvalid) => Err(PathInvalid)
		Err(Busy) => Err(Busy)
		Err(NotADirectory) => Err(NotADirectory)
		Err(NotFound) => Err(NotFound)
		Err(ReadFailed) => Err(ReadFailed)
		Err(Unavailable) => Err(Unavailable)
	}

perform_stat! : Handle, Files.PathTarget => Try(Files.Metadata, Files.MetadataError)
perform_stat! = |handle, path| perform_stat_at!(handle, target_for_host(handle.prefix, path))

perform_stat_at! : Handle, Host.FilesTarget => Try(Files.Metadata, Files.MetadataError)
perform_stat_at! = |handle, target|
	match Host.files_stat!(handle.authority, { root: handle.root, target }) {
		# closed error union to open error union
		Ok(stat) =>
		# The host normalizes the instant before it crosses, so the only
		# way this fails is a host that is wrong about its own contract.
		# Saying so is more use than reporting it as a filesystem error an
		# app could act on.
			match Time.Timestamp.from_parts({ seconds: stat.modified_seconds, nanosecond: stat.modified_nanosecond }) {
				Ok(modified) => Ok({ kind: stat.kind, size_bytes: stat.size_bytes, modified: modified })
				Err(InvalidNanosecond(_)) => crash ("roc-ray: Files.stat! received a modification time the host had not normalized")
			}
		Err(NotFound) => Err(NotFound)
		Err(AccessRefused) => Err(AccessRefused)
		Err(PathInvalid) => Err(PathInvalid)
		Err(PermissionDenied) => Err(PermissionDenied)
		Err(ReadFailed) => Err(ReadFailed)
		Err(Unavailable) => Err(Unavailable)
	}

perform_write_text! : Handle, Files.WriteTextRequest => Try({}, Files.WriteError)
perform_write_text! = |handle, { path, contents }|
	lifted(Host.files_write_text!(handle.authority, { root: handle.root, path: joined(handle.prefix, path.to_str()), contents }))

perform_write_bytes! : Handle, Files.WriteBytesRequest => Try({}, Files.WriteError)
perform_write_bytes! = |handle, { path, contents }|
	lifted(Host.files_write_bytes!(handle.authority, { root: handle.root, path: joined(handle.prefix, path.to_str()), contents }))
