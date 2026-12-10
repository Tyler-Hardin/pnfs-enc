# Security shape

The data service is the part of this that can hand out data, so it is the part
to read before touching anything else.

## The model

Clients are trusted with the *data* - anyone who can reach the data service may
read and write whatever the export machinery resolves - but no bug and no
malicious client may corrupt the filesystem. NFS permissions, read-only exports
and snapshots are the answer to the access questions, exactly as they are for
NFS.

The service is a **trusted-LAN service**: its port has no transport security of
its own, so it belongs behind the same network boundary as nfsd. That is a
deployment property, not something the code enforces or checks.

## What the service enforces

The data service does not invent authorization; it uses nfsd's own.

- `encoded_ds_authenticate()` calls `svc_set_client()`, the helper lockd uses:
  it sets `rq_client` from the caller's credentials and denies a caller nfsd
  does not know. The NULL procedure is still allowed, so the service can be
  probed.
- Every file is resolved and opened by `encoded_ds_open()` through
  `nfsd_open()`, which runs `fh_verify()`: the export is found by fsid for
  *this* client (`rq_client`), the handle is checked to be inside the export
  (`nfsd_acceptable`), and root and all-squash are applied (`nfsd_setuser`).
  Mode bits and read-only exports are checked by `nfsd_permission()`.
- The open runs on the client's credentials, and the task's credentials are
  restored per request.
- `NFSD_MAY_NOT_BREAK_LEASE` is used, for the same reason nfsd's COMMIT uses it:
  the writer reaches the file through the MDS first, and that open is what
  breaks the delegation. It is not a coherence hole.
- **RPCSEC_GSS (`sec=krb5*`) is not supported and there is no plan to add it.** An
  export of a filesystem that offers the encoded layout, with the `pnfs` flag, that names
  a GSS flavour among its `sec=` options is **refused when it is loaded**: nfsd logs
  `refusing to export <path> with pnfs: the encoded-extent layout does not support
  RPCSEC_GSS`, and the export is not installed (it shows as a negative entry in
  `/proc/net/rpc/nfsd.export/content`). Drop `pnfs` or the GSS flavours. The refusal
  happens when `mountd` installs the export, on the first mount, not at `exportfs` time;
  and a child export nested under a `crossmnt` parent falls back to the parent's options,
  so check the log. Only filesystems with an encoded-extent backend are affected; a pnfs
  export of anything else with `sec=krb5` is untouched.
- An export that names no flavours accepts whatever the client sends; a GSS caller there
  is declined a layout (`NFS4ERR_LAYOUTUNAVAILABLE`) and carries on over the MDS, which
  does speak GSS. The data service's own RPC client is created with the mount's
  credentials.
- **A mount that asked for transport security (`xprtsec=tls` or `mtls`) is offered no
  layout either.** The data service has no TLS of its own, and a layout would send the
  file's data in the clear beside a connection that was made encrypted. Such a mount is
  ordinary NFS, on the TLS session, at full speed (`encoded-tls`).
- **A filesystem with blocks smaller than a page is not served** (`unit_max` 0, so no
  layout is offered; the module says why once). At 512-byte blocks the stored tail of a file
  written through the data service was wrong; the cause has since been found and fixed (a
  slab-object buffer in the client, `doc/gotchas.md` 49), and the check is kept until a
  release decides to lift it. `bcachefs format` picks 512 for small devices; pass
  `--block_size=4096` for service today.

## What a write's frame is trusted for

A WRITE stores a client-built frame as one extent key that is exactly the frame
(`doc/design.md`, "The write rule"). The service refuses any call whose shape is not
that, so a peer cannot make the filesystem hold a key that is not a whole number
of blocks (`encoded-move` sends forged requests to check). What it *cannot* check is
the frame's contents: when a request ends inside a block, the frame carries zeros
between the request's end and the block's, and the service cannot see them without
decoding. A peer that puts something else there makes those bytes appear in the
file if it is later extended past that point without being written (a truncate up,
a sparse write). That is the same trust the frame's data already needs, and it
crosses no boundary: the bytes sit in a file the peer was allowed to write, in the
range it could have written directly by writing past the end. The service never
decodes a peer's frame to check, which is the point of the path. The reference
client always zero-fills.

## What the filesystem half guarantees

Every write goes through the backend's own allocation, checksum and validation;
a payload the backend will not describe is refused rather than stored; anything
not understood falls back to plain NFS; encryption is refused, not
reimplemented; no checksum code is duplicated.

## Tested refusals

The suites send forged and out-of-policy requests, with a positive control:

- a handle outside the export is refused with STALE (70);
- a request presenting another uid against a root-only inode is refused with
  EACCES;
- an AUTH_NULL request against a `sec=sys` export is refused with WRONGSEC
  (10016).

The control is the handle exactly as handed out, which is served.

Known gaps: adversarial export membership with two filesystems, a read-only
export on a second filesystem, and a positive GSS path.
