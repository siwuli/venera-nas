import struct, zipfile, pathlib, hashlib, os


def manifest(m):
    typ, header, size, count, styles, flags, start, _ = struct.unpack_from(
        "<HHI5I", m, 8
    )
    assert typ == 1 and flags == 0 and styles == 0 and start == 28 + count * 4
    offsets = []
    chunk = bytearray()
    for i in range(count):
        pos = 8 + start + struct.unpack_from("<I", m, 36 + 4 * i)[0]
        n = struct.unpack_from("<H", m, pos)[0]
        s = m[pos + 2 : pos + 2 + 2 * n].decode("utf16")
        if s == "venera":
            s = "Venera NAS"
        if not s.endswith(".MainActivity"):
            s = s.replace("com.github.wgh136.venera", "com.github.wgh136.vennas")
        offsets.append(len(chunk))
        chunk += struct.pack("<H", len(s)) + s.encode("utf-16le") + bytes(2)
    chunk += bytes((-len(chunk)) % 4)
    new = (
        bytearray(m[:36])
        + struct.pack("<%dI" % count, *offsets)
        + chunk
        + m[8 + size :]
    )
    struct.pack_into("<I", new, 12, start + len(chunk))
    struct.pack_into("<I", new, 4, len(new))
    return new


if (
    hashlib.sha256(pathlib.Path("original.apk").read_bytes()).hexdigest()
    != "af1a2690bc547049fb78f5aa8cc75414dea3a09ab41b06ee002bef200e7a6dfb"
):
    raise ValueError("Expected official ARM64 Venera 1.6.3 APK")
# Upstream ships only the glyphs referenced by its own Dart code. The
# fork's additional actions need the matching Flutter SDK icon font.
fonts = pathlib.Path(os.environ["FLUTTER_ROOT"]) / "bin/cache/artifacts/material_fonts"
material = next(
    p for p in fonts.iterdir() if p.name.lower() == "materialicons-regular.otf"
)
font_asset = "assets/flutter_assets/fonts/MaterialIcons-Regular.otf"
with (
    zipfile.ZipFile("original.apk") as apk,
    zipfile.ZipFile("unsigned.apk", "w", compresslevel=5) as out,
):
    if font_asset not in apk.namelist():
        raise ValueError("Missing Flutter Material icon asset")
    for item in apk.infolist():
        data = apk.read(item)
        if item.filename == font_asset:
            data = material.read_bytes()
        if item.filename == "AndroidManifest.xml":
            data = manifest(data)
        if item.filename.endswith("/libapp.so"):
            data = pathlib.Path("libapp.so").read_bytes()
        out.writestr(item.filename, data, compress_type=item.compress_type)
