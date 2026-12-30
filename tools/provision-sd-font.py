#!/usr/bin/env python3
"""Host helper to pack and inspect read-only NIHFONT1 microSD font partitions.

Safety: never writes to a host block device unless the caller explicitly passes
a path to `pack --output`. `--self-test` operates purely in a temporary dir.
"""
from __future__ import annotations

import argparse
import os
import struct
import sys
import tempfile
import zlib
from pathlib import Path

MAGIC = b"NIHFONT1"
PARTITION_TYPE = 0xDB
MIN_PARTITION_LBA = 16384
VERSION = 1
SECTOR_BYTES = 512


def detect_face_count(data: bytes) -> int:
    if len(data) < 12:
        raise ValueError("font file too small")
    tag = struct.unpack_from(">I", data, 0)[0]
    if tag == 0x74746366:  # 'ttcf'
        count = struct.unpack_from(">I", data, 8)[0]
        if count < 1 or count > 8:
            raise ValueError(f"unsupported TTC face count: {count}")
        return count
    if tag in (0x00010000, 0x74727565):
        return 1
    raise ValueError(f"unsupported SFNT/TTC tag: 0x{tag:08x}")


def encode_header(font_bytes: int, crc32: int, face_count: int, name: str, flags: int = 0) -> bytes:
    header = bytearray(SECTOR_BYTES)
    header[0:8] = MAGIC
    struct.pack_into("<IQIHH", header, 8, VERSION, font_bytes, crc32 & 0xFFFFFFFF, face_count, flags)
    raw_name = name.encode("utf-8")[:47]
    header[28 : 28 + len(raw_name)] = raw_name
    return bytes(header)


def parse_header(sector: bytes) -> dict:
    if len(sector) != SECTOR_BYTES:
        raise ValueError("header sector must be 512 bytes")
    if sector[0:8] != MAGIC:
        raise ValueError("invalid NIHFONT1 magic")
    version, font_bytes, crc32, face_count, flags = struct.unpack_from("<IQIHH", sector, 8)
    if version != VERSION:
        raise ValueError(f"unsupported NIHFONT1 version: {version}")
    name = sector[28:76].split(b"\x00", 1)[0].decode("utf-8", errors="replace")
    return {
        "version": version,
        "font_bytes": font_bytes,
        "crc32": crc32,
        "face_count": face_count,
        "flags": flags,
        "name": name,
    }


def parse_mbr_font_partition(mbr: bytes) -> tuple[int, int] | None:
    if len(mbr) != SECTOR_BYTES or mbr[510:512] != b"\x55\xaa":
        return None
    for idx in range(1, 4):
        off = 446 + idx * 16
        ptype = mbr[off + 4]
        if ptype != PARTITION_TYPE:
            continue
        first_lba, sector_count = struct.unpack_from("<II", mbr, off + 8)
        if first_lba >= MIN_PARTITION_LBA and sector_count >= 2:
            return first_lba, sector_count
    return None


def pack_font(font_path: Path, output_path: Path, name: str | None = None) -> dict:
    data = font_path.read_bytes()
    face_count = detect_face_count(data)
    crc = zlib.crc32(data) & 0xFFFFFFFF
    label = name or font_path.stem
    header = encode_header(len(data), crc, face_count, label)
    pad = (-len(data)) % SECTOR_BYTES
    output_path.parent.mkdir(parents=True, exist_ok=True)
    with output_path.open("wb") as out:
        out.write(header)
        out.write(data)
        if pad:
            out.write(b"\x00" * pad)
    sectors = 1 + (len(data) + pad) // SECTOR_BYTES
    return {"name": label, "font_bytes": len(data), "crc32": crc, "face_count": face_count, "sectors": sectors}


def inspect_image(path: Path) -> dict:
    with path.open("rb") as f:
        first = f.read(SECTOR_BYTES)
        if len(first) != SECTOR_BYTES:
            raise ValueError("image smaller than 512 bytes")
        if first[0:8] == MAGIC:
            hdr_offset = 0
            header = parse_header(first)
        else:
            part = parse_mbr_font_partition(first)
            if part is None:
                raise ValueError("neither NIHFONT1 partition image nor MBR with 0xDB partition >= LBA 16384")
            first_lba, sector_count = part
            hdr_offset = first_lba * SECTOR_BYTES
            f.seek(hdr_offset)
            header = parse_header(f.read(SECTOR_BYTES))
            if header["font_bytes"] > (sector_count - 1) * SECTOR_BYTES:
                raise ValueError("font_bytes exceeds MBR partition size")
            header["first_lba"] = first_lba
            header["sector_count"] = sector_count

        f.seek(hdr_offset + SECTOR_BYTES)
        remaining = header["font_bytes"]
        crc = 0
        while remaining > 0:
            chunk = f.read(min(1024 * 1024, remaining))
            if not chunk:
                raise ValueError("truncated font payload")
            crc = zlib.crc32(chunk, crc)
            remaining -= len(chunk)
        crc &= 0xFFFFFFFF
        header["crc_match"] = crc == header["crc32"]
        if not header["crc_match"]:
            raise ValueError(f"CRC mismatch: header=0x{header['crc32']:08x} actual=0x{crc:08x}")
        return header


def self_test() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        td = Path(tmp)
        fake_font = td / "tiny.ttf"
        fake_font.write_bytes(b"\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" + b"NIHOS-TEST-FONT" * 64)
        part_img = td / "font.img"
        meta = pack_font(fake_font, part_img, "TinyTest")
        inspected = inspect_image(part_img)
        assert inspected["crc_match"] is True
        assert inspected["name"] == "TinyTest"
        assert inspected["font_bytes"] == meta["font_bytes"]
        assert inspected["face_count"] == 1

        # Verify MBR detection rejects slot 0 and LBA < 16384, accepts slot 1 >= 16384.
        mbr = bytearray(SECTOR_BYTES)
        mbr[510:512] = b"\x55\xaa"
        mbr[446 + 4] = PARTITION_TYPE
        struct.pack_into("<II", mbr, 446 + 8, 20000, 100)
        assert parse_mbr_font_partition(bytes(mbr)) is None
        mbr[446 + 16 + 4] = PARTITION_TYPE
        struct.pack_into("<II", mbr, 446 + 16 + 8, 10240, 100)
        assert parse_mbr_font_partition(bytes(mbr)) is None
        struct.pack_into("<II", mbr, 446 + 16 + 8, MIN_PARTITION_LBA, meta["sectors"])
        assert parse_mbr_font_partition(bytes(mbr)) == (MIN_PARTITION_LBA, meta["sectors"])

        # Synthetic sparse disk image with MBR + font partition at LBA 16384.
        disk_img = td / "disk.img"
        with disk_img.open("wb") as df:
            df.write(mbr)
            df.seek(MIN_PARTITION_LBA * SECTOR_BYTES)
            df.write(part_img.read_bytes())
        disk_info = inspect_image(disk_img)
        assert disk_info["crc_match"] and disk_info["first_lba"] == MIN_PARTITION_LBA

        # Corrupt one byte and ensure inspect rejects CRC mismatch.
        corrupt = bytearray(part_img.read_bytes())
        corrupt[SECTOR_BYTES + 20] ^= 0xFF
        bad_img = td / "bad.img"
        bad_img.write_bytes(corrupt)
        try:
            inspect_image(bad_img)
            raise AssertionError("expected CRC failure")
        except ValueError as exc:
            assert "CRC mismatch" in str(exc)
    print("provision-sd-font self-test OK")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true", help="Run temporary-file self-test")
    sub = parser.add_subparsers(dest="cmd")

    p_pack = sub.add_parser("pack", help="Pack a .ttf/.otc/.ttc into a NIHFONT1 partition image")
    p_pack.add_argument("--font", type=Path, required=True)
    p_pack.add_argument("--output", type=Path, required=True)
    p_pack.add_argument("--name", type=str, default=None)

    p_insp = sub.add_parser("inspect", help="Validate a NIHFONT1 partition or MBR disk image")
    p_insp.add_argument("image", type=Path)

    args = parser.parse_args()
    if args.self_test:
        return self_test()
    if args.cmd == "pack":
        meta = pack_font(args.font, args.output, args.name)
        print(f"packed name={meta['name']} bytes={meta['font_bytes']} sectors={meta['sectors']} faces={meta['face_count']} crc32=0x{meta['crc32']:08x}")
        return 0
    if args.cmd == "inspect":
        info = inspect_image(args.image)
        print(info)
        return 0
    parser.print_help()
    return 1


if __name__ == "__main__":
    sys.exit(main())
