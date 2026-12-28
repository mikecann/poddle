# Account-deletion storage patches

`convex-dev-feedback-0.0.1-deletion.5.tgz` starts from the existing
`convex-dev-feedback-0.0.1.tgz`. The readable changes are in
`feedback-account-deletion.patch`: owned temporary uploads (one that turns out to be
attached loses its upload record, never its file), source-request snapshot
cleanup, a bounded collector for snapshots whose source was already removed (it keeps
its place in `storageGc` and never writes to the snapshots that stay, so the previous
version of the component can still be deployed over the same data), and
`users.removeAccountTraces`/`users.hasAccountTraces` for a person's votes,
notifications and log lines (answers to Chef's questions, on a new
`devLogs.by_author` index) on other people's requests. Their role row is demoted
to member rather than deleted, so build-only Chef functions stay closed.
The component API declaration changes are included in the patch. Apply it to an
unpacked copy with `patch -p1`, compile the five modified component TypeScript
files with this repo's TypeScript compiler (`--ignoreConfig --declaration --target ESNext
--module NodeNext --moduleResolution NodeNext --skipLibCheck --rootDir src`), copy
those five files' JS and declarations to `dist/component/`, then run
`npm pack --ignore-scripts`.

`convex-test-0.0.63-storage.tgz` starts from upstream `convex-test@0.0.63` with
`convex-test-storage-syscalls.patch` applied. The patch implements the two new
mutation storage syscalls through the harness's existing transactional storage
implementation. This enables tests of the same storage mutations used by the
app. Storage mutation support and the file byte limits were separately verified
on a real anonymous local backend on Tinker Desk.

Uploads now pass through `/uploads/<capability>` and store chunks with their
owner in one transaction. Compaction and final assembly also keep ownership
atomic. A killed request leaves owned chunks, and each subsequent write checks
the current account before it stores anything. Unused capabilities and files
expire after one hour; deletion sweeps them immediately. An import retains its
source storage id until parsing ends, including failure, so interruption cannot
lose ownership.

Maintenance also scans expired storage from the versions that issued raw upload
URLs, using a persisted creation-time/id cursor so old referenced files cannot
hide newer orphaned files. It preserves import sources, owned files and Chef
attachments and run screenshots. Chef's conditional build artifacts are retained
from a bounded run inventory; if that inventory exceeds 100 runs, this collector
conservatively removes no component files. Poddle has cloud builds disabled.

New uploads are limited to 16 MiB, the backend's proven atomic file read/write
limit. Screenshots retain the existing 10 MiB attachment limit. This reduces the
previous 25 MiB limit for new voice notes. Existing larger stored attachments
remain readable. HTTP stores nothing of a body that says it's too big, and removes
the parts it had stored of one that turns out to be. Either way it reads the rest
first, because answering early drops the connection, then asks for a smaller file.
Parts are stored as they arrive, because an HTTP action has 64 MB of memory and
holding a 16 MiB file to cut it up ran out.

Upload capabilities and chunk records are immutable: they are created and
consumed or deleted, with no status flags or lifecycle transitions.
An immutable claim binds each capability to one transfer before its HTTP body is
read. Concurrent requests cannot reuse it. Failed transfers consume their
capability and delete partial owned files where possible; if cleanup itself is
interrupted, expiry or account deletion can still find those files. HTTP errors
retain CORS headers and return a short message without internal error details.
Storage cleanup checks for missing files, so repeated sweeps and late parser
completion remain safe after another cleanup already removed the blob.
