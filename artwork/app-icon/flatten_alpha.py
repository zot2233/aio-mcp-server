#!/usr/bin/env python3
"""Composite an Icon Composer macOS rendition over its own solid background.

ictool --export-image bakes the system squircle mask into macOS renditions
(transparent corners). The legacy .icns path must stay full-bleed so the OS
applies its mask exactly once. The document background is a uniform solid,
so alpha-compositing the rendition over that solid reconstructs the unmasked
full-bleed tile pixel-exactly (no re-rendering of the artwork).

Usage: flatten_alpha.py <in.png> <out.png>
"""
import struct
import sys
import zlib


def read_png(path):
    d = open(path, 'rb').read()
    assert d[:8] == b'\x89PNG\r\n\x1a\n', 'not a PNG'
    pos = 8
    idat = b''
    w = h = bd = ct = None
    while pos < len(d):
        ln = struct.unpack('>I', d[pos:pos + 4])[0]
        typ = d[pos + 4:pos + 8]
        data = d[pos + 8:pos + 8 + ln]
        if typ == b'IHDR':
            w, h, bd, ct, _, _, inter = struct.unpack('>IIBBBBB', data)
            assert inter == 0, 'interlaced PNG not supported'
        elif typ == b'IDAT':
            idat += data
        pos += 12 + ln
    assert bd in (8, 16) and ct in (2, 6), f'unsupported depth/color {bd}/{ct}'
    ch = 3 if ct == 2 else 4
    bpp = ch * (bd // 8)
    stride = w * bpp
    raw = zlib.decompress(idat)
    out = bytearray(h * stride)
    prev = bytearray(stride)
    p = 0
    for y in range(h):
        f = raw[p]
        p += 1
        line = bytearray(raw[p:p + stride])
        p += stride
        if f == 1:
            for i in range(bpp, stride):
                line[i] = (line[i] + line[i - bpp]) & 255
        elif f == 2:
            for i in range(stride):
                line[i] = (line[i] + prev[i]) & 255
        elif f == 3:
            for i in range(stride):
                a = line[i - bpp] if i >= bpp else 0
                line[i] = (line[i] + ((a + prev[i]) >> 1)) & 255
        elif f == 4:
            for i in range(stride):
                a = line[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                pp = a + b - c
                pa, pb, pc = abs(pp - a), abs(pp - b), abs(pp - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                line[i] = (line[i] + pr) & 255
        elif f != 0:
            raise ValueError(f'bad filter {f}')
        out[y * stride:(y + 1) * stride] = line
        prev = line
    if bd == 16:
        out = bytearray(out[i] for i in range(0, len(out), 2))
    return w, h, ch, out


def write_png(path, w, h, rgb):
    stride = w * 3
    raw = b''.join(b'\x00' + bytes(rgb[y * stride:(y + 1) * stride]) for y in range(h))

    def chunk(typ, data):
        c = struct.pack('>I', len(data)) + typ + data
        return c + struct.pack('>I', zlib.crc32(typ + data) & 0xffffffff)

    png = b'\x89PNG\r\n\x1a\n'
    png += chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0))
    png += chunk(b'IDAT', zlib.compress(raw, 9))
    png += chunk(b'IEND', b'')
    open(path, 'wb').write(png)


def main():
    src, dst = sys.argv[1], sys.argv[2]
    w, h, ch, buf = read_png(src)
    # background = opaque pixel safely inside the mask on the middle row
    # (the document solid fill). Mask-edge AA pixels and the top specular
    # highlight are not the fill, so sample at 1/16 width, not at the edge.
    bg = None
    x = w // 16
    while x < w:
        i = (h // 2 * w + x) * ch
        if ch == 3 or buf[i + 3] == 255:
            bg = tuple(buf[i:i + 3])
            break
        x += 1
    assert bg is not None, 'no opaque background pixel found'
    out = bytearray(w * h * 3)
    for i in range(w * h):
        s = i * ch
        o = i * 3
        if ch == 4:
            a = buf[s + 3] / 255.0
        else:
            a = 1.0
        if a >= 1.0:
            out[o:o + 3] = buf[s:s + 3]
        else:
            for k in range(3):
                out[o + k] = int(round(buf[s + k] * a + bg[k] * (1 - a)))
    write_png(dst, w, h, out)
    print(f'{dst}: {w}x{h} full-bleed over bg={bg}')


if __name__ == '__main__':
    main()