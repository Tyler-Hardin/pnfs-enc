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

[VERIFIED, and asserted by `encoded-move` (`zero-fill-trust`) so the sentence cannot
drift: a forged tail whose frame is all Z's, for a request of 1000 bytes, is stored
(status 0); after a truncate up of the file, the Z's between byte 1000 of the block and
the block's end are in the file, where the filesystem's own invariant says there are
zeros, and the blocks after it are a hole.] What a lying peer can therefore do is make
non-zero bytes appear past the end of *its own file* after a truncate up or an extend,
in the last block it wrote; a reader of that file - another client, a local process - sees
them. Nothing outside the file is touched. If that matters - a file the peer writes and
somebody else extends and trusts - do not export it with `pnfs`, or treat the zeros past
the end of a file as the writer's word, as they are.

## What a reader of a file can get out of the payload

**The data service serves a stored frame whole, so a peer that may read a file can
decode bytes of it that the file no longer holds.** A READ answers with the
descriptor of the live range (where it is in the file, and where it starts inside the
frame) and with the stored payload exactly as it is on the device. A key's frame is
immutable: when a later write replaces the middle of an extent, or a truncate cuts
its end, the filesystem trims the *key* and leaves the frame alone, and the old
bytes stay in the frame until the frame is rewritten (by a move, or by overwriting
the whole of it). The peer decodes the frame - that is what it is for - and nothing
stops it taking the bytes outside the live range. So a block that was overwritten
("redacted") with new contents, and data cut off by a truncate, can be recovered
from the payload by anyone who can read the file. `encoded-move` asserts exactly this
(`held-frame`), so the document and the service cannot drift apart. [VERIFIED by that
test on bcachefs. The btrfs backend sends its stored extent whole in the same way
(`btrfs_encoded_read()` hands back `disk_num_bytes`); that is from the code, not tested.]

This is a property of the design, not a bug that has a cheap fix: the service does not
decode (that is the point of the path), and a compressed frame cannot be trimmed
without being decompressed and compressed again. The decision is to keep serving at
full speed and say so. It is also not a new exposure in the usual sense: the peer
could read the file when it held those bytes, and a peer that reads a file over NFS at
all is trusted with what the file held; what changes is the window. To avoid it for
data that must not be recoverable after it is replaced or cut:

- rewrite the range so the frame is replaced: a write that covers the whole extent the
  overwritten block sat in, or a copy of the file, makes a new frame. A mover
  (`bcachefs device evacuate`, or a compression change that makes reconcile rewrite
  keys) should do the same for a key that has been trimmed, because the as-is rule
  (`bch2_write_prep_encoded_data()`) only copies a frame whose whole plaintext is live
  and otherwise decodes and encodes again - [SUSPECTED: from reading that code, not
  exercised; the test after a move cannot look, since a recompressed key's codec is not
  one the service hands out]; or
- do not export that data with `pnfs`. A mount without the layout is served by the MDS,
  which sends only the file's current bytes.

The write rule's zero-fill has the same shape in the other direction (above).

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

- a WRITE or a READ for a filesystem that is not served (`unit_max()` 0: a unit ceiling no bio
  can read, or blocks smaller than a page) is refused with EINVAL, a unit longer than the
  ceiling with ENODATA; a write the filesystem's own read path could not read back used to be
  stored and then took the server's kernel down on the next read of the file (`encoded-limits`);
- two WRITEs into one block at once are serialised (`encoded-move`: the loser is refused or
  overwrites, never replaced by zeros while reporting success).

The control is the handle exactly as handed out, which is served.

Known gaps: adversarial export membership with two filesystems, a read-only
export on a second filesystem, and a positive GSS path.
