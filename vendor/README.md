# Vendored components

`convex-dev-auth-2.0.0-beta.0-poddle.4.tgz` is the installed upstream Auth v2
2.0.0-beta.0 package plus `auth-account-deletion.patch` and then
`auth-browser-recovery.patch`. The first patch adds three
app-internal component functions: bounded removal of a retired user's provider
bindings, sessions and refresh-token hashes; a remaining-credentials check; and
ending only the sessions someone started before a given time, for people the old
version let back in after a deletion.
It does not change provider verification or token issuance. Every batch uses
indexed `take`, because component queries cannot paginate on the real backend.
The browser patch allows a deletion recovery to supply its captured access token
to `signOut` in SPA mode. It checks both the in-memory and shared persisted session
before revoking its captured refresh token, then checks again under the same
cross-tab lock used by sign-in writes and refreshes before clearing credentials.
A delayed storage event cannot cause A's cleanup to revoke or erase B's session.
The lock is released during revocation so another sign-in can complete.
Callers without that optional token retain the upstream sign-out behavior.
To reproduce: unpack upstream 2.0.0-beta.0, apply both patches with `patch -p1`,
and run `npm pack` in that package folder. Keep source and runtime JS together.
After changing a package here, use `npm ci`: a plain `npm install` can leave the
old one in `node_modules`, and a deploy would then ship it.
Poddle's own tombstone and refresh wrapper fence access before cleanup finishes.
