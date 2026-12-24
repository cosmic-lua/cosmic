"""Reads each case of the sets as Python does: `python3 -I judge.py SETS OUT`.

It writes each case to OUT as `xml-NAME`, `tar-NAME` or `zip-NAME`, and what Python makes of it beside it, with `.lines`
at the end of its name, in the lines that run.tl spells for cosmic.
"""

import binascii
import bz2
import gzip
import hashlib
import io
import os
import pathlib
import pyexpat
import re
import sys
import tarfile
import zipfile


def spelled(data):
    if isinstance(data, str):
        data = data.encode("utf-8", "surrogateescape")
    return "".join(chr(b) if 32 <= b < 127 and b != 92 else "\\x%02x" % b for b in data)


def read_xml(data):
    lines = []
    parser = pyexpat.ParserCreate()
    parser.buffer_text = True

    def start(name, attributes):
        pairs = sorted(" %s=%s" % (spelled(k), spelled(v)) for k, v in attributes.items())
        lines.append("start " + spelled(name) + "".join(pairs))

    parser.StartElementHandler = start
    parser.EndElementHandler = lambda name: lines.append("end " + spelled(name))
    parser.CharacterDataHandler = lambda text: lines.append("text " + spelled(text))
    parser.CommentHandler = lambda text: lines.append("comment " + spelled(text))
    parser.ProcessingInstructionHandler = lambda name, text: lines.append(
        "instruction " + spelled(name) + " " + spelled(text)
    )
    try:
        parser.Parse(data, True)
    except (pyexpat.ExpatError, ValueError, LookupError):
        return ["refused"]
    return lines


def entry(name, kind, body):
    return "%s %s %d %s" % (spelled(name.rstrip("/")), kind, len(body), hashlib.sha256(body).hexdigest()[:16])


def tar_kind(member):
    if member.issym():
        return "symlink:" + spelled(member.linkname)
    if member.islnk():
        return "hardlink:" + spelled(member.linkname)
    return "dir" if member.isdir() else "file" if member.isreg() else "other"


def zip_kind(info):
    kind = info.external_attr >> 28 if info.create_system == 3 else 0
    return "dir" if info.is_dir() or kind == 4 else "symlink" if kind == 10 else "file"


def read_tar(data):
    lines = []
    try:
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:", errors="surrogateescape") as archive:
            for member in archive:
                body = archive.extractfile(member).read() if member.isreg() else b""
                lines.append(entry(member.name, tar_kind(member), body) + " %d" % member.mtime)
    except (tarfile.TarError, OSError, ValueError):
        lines.append("refused")
    return lines


def read_zip(data):
    lines = []
    try:
        archive = zipfile.ZipFile(io.BytesIO(data))
        names = archive.infolist()
    except (zipfile.BadZipFile, NotImplementedError, OSError, ValueError):
        return ["refused"]
    for info in names:
        # The bytes of the name, whichever of its two encodings the entry says.
        name = info.orig_filename.encode("utf-8" if info.flag_bits & 0x800 else "cp437")
        try:
            lines.append(entry(name.decode("utf-8", "surrogateescape"), zip_kind(info), archive.read(info)))
        except Exception:  # zipfile raises many kinds.
            lines.append("%s unread" % spelled(name.rstrip(b"/")))
    return lines


def without_subset(data):
    """The document without the declarations inside its DOCTYPE, which cosmic refuses; None where they do not end."""
    encoding = {b"\xff\xfe": "utf-16-le", b"\xfe\xff": "utf-16-be"}.get(data[:2], "latin-1")
    try:
        text = data.decode(encoding, "surrogatepass" if encoding != "latin-1" else "strict")
    except UnicodeDecodeError:
        return None
    opening = re.search(r"<!DOCTYPE(?:[^>\['\"]|\"[^\"]*\"|'[^']*')*\[", text)
    if opening is None:
        return data
    piece = re.compile(r"<!--.*?-->|<\?.*?\?>|\"[^\"]*\"|'[^']*'|[^\]<\"']|<(?!!--|\?)", re.S)
    at = opening.end()
    while at < len(text) and text[at] != "]":
        found = piece.match(text, at)
        if found is None:
            return None
        at = found.end()
    if at == len(text):
        return None
    return (text[: opening.end() - 1] + text[at + 1 :]).encode(
        encoding, "surrogatepass" if encoding != "latin-1" else "strict"
    )


def uudecoded(path):
    out, inside = [], False
    for line in path.read_bytes().splitlines(True):
        if line.startswith(b"begin "):
            inside = True
        elif line.strip() == b"end":
            break
        elif inside:
            try:
                out.append(binascii.a2b_uu(line))
            except binascii.Error:
                # Some encoders add a byte or two past the line's count.
                out.append(binascii.a2b_uu(line[: 1 + ((line[0] - 32 & 63) * 4 + 5) // 3]))
    return b"".join(out)


def archives(tests):
    """The tar and zip archives of libarchive's tests, by kind, name and bytes. What compresses a tar is taken off."""
    for path in sorted(tests.glob("*.uu")):
        name = path.name[:-3]
        kind = "zip" if re.search(r"\.(zipx?|jar|xps)$", name) else None
        if re.search(r"\.(tar|pax|tgz|tbz|tar\.gz|tar\.bz2)$", name):
            kind = "tar"
        if kind is None:
            continue
        data = uudecoded(path)
        try:
            if name.endswith(("gz",)):
                data = gzip.decompress(data)
            elif name.endswith(("bz", "bz2")):
                data = bz2.decompress(data)
        except (OSError, EOFError):
            continue
        yield kind, name, data


def main(sets, out):
    cases = []
    root = sets / "xml"
    for path in sorted(root.rglob("*.xml")):
        data = without_subset(path.read_bytes())
        # The suite's own lists are no cases.
        if data is not None and path.name != "xmlconf.xml":
            cases.append(("xml", str(path.relative_to(root)).replace(os.sep, "_"), data))
    cases += archives(sets / "archives")
    read = {"xml": read_xml, "tar": read_tar, "zip": read_zip}
    for kind, name, data in cases:
        (out / (kind + "-" + name)).write_bytes(data)
        (out / (kind + "-" + name + ".lines")).write_text("\n".join(read[kind](data)), encoding="ascii")


main(pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]))
