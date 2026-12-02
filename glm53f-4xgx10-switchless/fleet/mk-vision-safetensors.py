#!/usr/bin/env python3
"""Export a checkpoint's model.visual.* tensors as one vision.safetensors for the glm53f vision sidecar.

tools/vision/vision_encoder.py accepts either the sharded checkpoint (reads model.visual.* via the index) or a
single vision.safetensors whose keys are the Glm5NextVisionModel state-dict names (the prefix stripped). This
writes the single file straight from the safetensors byte ranges — no torch, no safetensors package, so it runs
on a bare box next to the checkpoint. The sidecar still needs config.json + processor_config.json beside it.

Usage: mk-vision-safetensors.py <checkpoint-dir> <out-file>
Verify: python -c "..." with transformers Glm5NextVisionModel + load_state_dict(strict=True) on CPU.
"""
import hashlib
import json
import os
import struct
import sys

PREFIX = "model.visual."


def main(ckpt, out):
    idx = json.load(open(os.path.join(ckpt, "model.safetensors.index.json")))["weight_map"]
    vis = {k: f for k, f in idx.items() if k.startswith(PREFIX)}
    if not vis:
        sys.exit(f"no {PREFIX}* tensors in {ckpt}")
    byfile = {}
    for k, f in vis.items():
        byfile.setdefault(f, []).append(k)

    entries = []
    for f in sorted(byfile):
        with open(os.path.join(ckpt, f), "rb") as fh:
            n = struct.unpack("<Q", fh.read(8))[0]
            hdr = json.loads(fh.read(n))
            base = 8 + n
            for k in byfile[f]:
                e = hdr[k]
                a, b = e["data_offsets"]
                fh.seek(base + a)
                entries.append((k[len(PREFIX):], e["dtype"], e["shape"], fh.read(b - a)))
    entries.sort(key=lambda x: x[0])

    header, off = {}, 0
    for name, dt, shape, buf in entries:
        header[name] = {"dtype": dt, "shape": shape, "data_offsets": [off, off + len(buf)]}
        off += len(buf)
    hj = json.dumps(header, separators=(",", ":")).encode()
    hj += b" " * ((8 - len(hj) % 8) % 8)

    tmp = out + ".tmp"
    with open(tmp, "wb") as o:
        o.write(struct.pack("<Q", len(hj)))
        o.write(hj)
        for _, _, _, buf in entries:
            o.write(buf)
    os.replace(tmp, out)

    h = hashlib.sha256()
    with open(out, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 22), b""):
            h.update(chunk)
    print(f"tensors: {len(entries)}  shards read: {len(byfile)}")
    print(f"payload: {off} bytes ({off / 2**20:.2f} MiB)  file: {os.path.getsize(out)}")
    print(f"sha256: {h.hexdigest()}")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    main(sys.argv[1], sys.argv[2])
