#!/usr/bin/env python3
"""Rekindle · 最小 qcow2 v3 创建器（自研，零第三方二进制，铁律 6 供应链合规）

用途（替代 qemu-img，避免 brew 源码编译 qemu 的长等待）：
  create  --out F --size BYTES [--backing NAME]   创建空 qcow2（可带只读 backing 盘）
  convert --raw F --out F                          稀疏 raw → qcow2（仅拷贝非零簇）

实现：qcow2 v3，簇 64K，refcount_order=4（项宽 2^4=16bit 计数），无快照、无加密、无外部数据文件。
格式依据 QEMU docs/interop/qcow2.txt；写入结构：
  [0]头簇 [1]refcount表 [2..]refcount块 [..]L1表 [..]L2表 [..]backing名 [..]数据簇
"""
import argparse
import struct
import sys

CLUSTER_BITS = 16
CLUSTER = 1 << CLUSTER_BITS
RC_PER_BLOCK = CLUSTER // 2          # 16bit refcount → 32768 簇/块
L2_ENT = CLUSTER // 8                # 64bit 表项 → 8192 簇/L2 表
MAGIC = b"QFI\xfb"
COPIED = 1 << 63                     # QCOW_OFLAG_COPIED：独占所有权，免 COW


def align_up(n, a=CLUSTER):
    return (n + a - 1) // a * a


def build_header(size, l1_off, l1_size, rt_off, rt_clusters,
                 backing_off=0, backing_len=0):
    h = bytearray(CLUSTER)
    struct.pack_into(">4sIQIIQIIQQIIQ", h, 0,
                     MAGIC, 3,            # magic, version
                     backing_off, backing_len,
                     CLUSTER_BITS, size,
                     0,                   # crypt_method
                     l1_size, l1_off,
                     rt_off, rt_clusters,
                     0,                   # nb_snapshots
                     0)                   # snapshots_offset
    # v3 扩展区（偏移 72 起；snapshots_offset 占 64-71）
    struct.pack_into(">QQQII", h, 72,
                     0,                   # incompatible_features
                     0,                   # compatible_features
                     0,                   # autoclear_features
                     4,                   # refcount_order：项宽=2^order 位 → 4=16bit
                                          #（W3 血泪坑：order=2 会被 QEMU 按 4bit 解析，
                                          #  导致 get_refcount(0)=0 → "L2 at offset 0" corrupt）
                     104)                 # header_length
    struct.pack_into(">II", h, 104, 0, 0)  # 扩展区结束标记（type=0 且 len=0，共 8 字节）
    return bytes(h)


def write_refcounts(f, total_clusters, used_set):
    """refcount 表 + 块：used 簇计数 1，其余 0"""
    rblocks = (total_clusters + RC_PER_BLOCK - 1) // RC_PER_BLOCK
    f.seek(CLUSTER)
    for i in range(rblocks):
        f.write(struct.pack(">Q", (2 + i) * CLUSTER))
    f.seek(2 * CLUSTER)
    for i in range(rblocks):
        block = bytearray(CLUSTER)
        base = i * RC_PER_BLOCK
        for c in used_set:
            if base <= c < base + RC_PER_BLOCK:
                struct.pack_into(">H", block, (c - base) * 2, 1)
        f.write(block)
    return rblocks


def cmd_create(args):
    size = args.size
    vclusters = (size + CLUSTER - 1) // CLUSTER
    l1_size = (size + CLUSTER * L2_ENT - 1) // (CLUSTER * L2_ENT)
    name = args.backing.encode() if args.backing else b""
    # 关键：refcount 结构必须覆盖**整个虚拟盘**的簇空间，而非仅文件已占部分。
    # 否则客内核写高偏移时 QEMU 查 refcount 越界视为 free → 分配 offset 0 →
    # "Preventing invalid allocation of L2 table at offset 0"（W3 实测根因）。
    rblocks = (vclusters + RC_PER_BLOCK - 1) // RC_PER_BLOCK
    rt_clusters = (rblocks * 8 + CLUSTER - 1) // CLUSTER
    if rt_clusters != 1:
        sys.exit("不支持：refcount 表超过 1 簇（虚拟盘 > 16TiB）")
    # 簇布局：0头 1=RT 2..=RB (rblocks) 然后 L1；backing 名在头簇内偏移 112
    # （QEMU 约定：必须位于 refcount 表之前，否则报 "Invalid backing file offset"）
    rt_off = CLUSTER
    rb_off = 2 * CLUSTER
    l1_off = rb_off + rblocks * CLUSTER
    backing_off = 112 if name else 0
    if name and len(name) > CLUSTER - 112:
        sys.exit("backing 名过长")
    used = {0, 1}
    used |= set(range(2, 2 + rblocks))
    used |= set(range(l1_off // CLUSTER, l1_off // CLUSTER + l1_size))
    if max(used) >= RC_PER_BLOCK:
        sys.exit("不支持：元数据簇超过单 refcount 表容量")
    with open(args.out, "wb") as f:
        f.write(build_header(size, l1_off, l1_size, rt_off, rt_clusters,
                             backing_off, len(name) if name else 0))
        write_refcounts(f, vclusters, used)
        f.seek(l1_off)
        f.write(b"\x00" * (l1_size * CLUSTER))
        if name:
            f.seek(backing_off)
            f.write(name)
        f.seek((l1_off // CLUSTER + l1_size) * CLUSTER - 1)
        f.write(b"\x00")
    print(f"[qcow2] create {args.out} size={size} vclusters={vclusters} "
          f"rblocks={rblocks} backing={args.backing or '-'}")


def cmd_convert(args):
    raw_size = args.raw.stat().st_size
    n_clusters = (raw_size + CLUSTER - 1) // CLUSTER
    l1_size = (n_clusters + L2_ENT - 1) // L2_ENT
    # 扫描非零簇
    data = []
    with open(args.raw, "rb") as f:
        for i in range(n_clusters):
            buf = f.read(CLUSTER)
            if buf and buf.strip(b"\x00"):
                data.append((i, buf))
    n_data = len(data)
    l2_used = sorted({i // L2_ENT for i, _ in data})
    # refcount 结构须同时覆盖虚拟盘全部簇（n_clusters）与文件实际占用簇
    rblocks = (n_clusters + RC_PER_BLOCK - 1) // RC_PER_BLOCK
    while True:
        total = 2 + rblocks + l1_size + len(l2_used) + n_data
        rb = (total + RC_PER_BLOCK - 1) // RC_PER_BLOCK
        if rb <= rblocks:
            break
        rblocks = rb
    rt_clusters = (rblocks * 8 + CLUSTER - 1) // CLUSTER
    assert rt_clusters == 1, "refcount 表超过 1 簇未实现"
    rb_off = 2 * CLUSTER
    l1_off = rb_off + rblocks * CLUSTER
    l2_off = l1_off + l1_size * CLUSTER
    data_off = l2_off + len(l2_used) * CLUSTER
    l2_pos = {idx: j for j, idx in enumerate(l2_used)}
    with open(args.out, "wb") as f:
        f.write(build_header(raw_size, l1_off, l1_size, CLUSTER, rt_clusters))
        # refcounts：元数据 + 数据簇计数 1；覆盖范围取虚拟盘与实占的较大者
        meta_end = 2 + rblocks + l1_size + len(l2_used)
        used = set(range(meta_end)) | {meta_end + j for j in range(n_data)}
        write_refcounts(f, max(n_clusters, meta_end + n_data), used)
        # L1 表
        f.seek(l1_off)
        l1 = bytearray(l1_size * CLUSTER)
        for idx in l2_used:
            struct.pack_into(">Q", l1, idx * 8,
                             l2_off + l2_pos[idx] * CLUSTER | COPIED)
        f.write(l1)
        # L2 表
        f.seek(l2_off)
        for idx in l2_used:
            l2 = bytearray(CLUSTER)
            for ci, (cidx, _) in enumerate(data):
                if cidx // L2_ENT == idx:
                    struct.pack_into(">Q", l2, (cidx % L2_ENT) * 8,
                                     data_off + ci * CLUSTER | COPIED)
            f.write(l2)
        # 数据簇
        for _, buf in data:
            f.write(buf + b"\x00" * (CLUSTER - len(buf)))
    print(f"[qcow2] convert {args.raw.name} -> {args.out}: "
          f"{n_data}/{n_clusters} 簇实占 ({n_data * CLUSTER // 1024 // 1024} MiB)")


def main():
    p = argparse.ArgumentParser(description=__doc__)
    sub = p.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("create")
    c.add_argument("--out", required=True)
    c.add_argument("--size", required=True, type=int)
    c.add_argument("--backing", default=None)
    c.set_defaults(fn=cmd_create)
    v = sub.add_parser("convert")
    v.add_argument("--raw", required=True, type=lambda s: __import__("pathlib").Path(s))
    v.add_argument("--out", required=True)
    v.set_defaults(fn=cmd_convert)
    args = p.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
