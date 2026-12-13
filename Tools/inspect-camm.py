"""Check the actual CAMM Type 2 packets of an unfragmented OwLens MOV."""
import math
import mmap
import struct
import sys


def check(data):
    def u32(offset):
        return struct.unpack_from(">I", data, offset)[0]

    def boxes(start, end):
        while start + 8 <= end:
            size, kind = struct.unpack_from(">I4s", data, start)
            header = 8
            if size == 1:
                size = struct.unpack_from(">Q", data, start + 8)[0]
                header = 16
            elif size == 0:
                size = end - start
            if not header <= size <= end - start:
                raise ValueError("Invalid atom size")
            yield kind, (start + header, start + size)
            start += size

    movie = dict(boxes(0, len(data)))[b'moov']
    for kind, track in boxes(*movie):
        if kind != b'trak':
            continue
        media = dict(boxes(*dict(boxes(*track))[b'mdia']))
        info = dict(boxes(*media[b'minf']))
        table = dict(boxes(*info[b'stbl']))
        desc = table[b'stsd'][0]
        if data[desc + 12:desc + 16] != b'camm':
            continue
        header = media[b'mdhd'][0]
        scale = u32(header + (20 if data[header] == 1 else 12))
        sizes = table[b'stsz'][0]
        size, count = u32(sizes + 4), u32(sizes + 8)
        if not count or size != 16 or not scale:
            raise ValueError("Expected fixed 16-byte gyro packets and valid timescale")
        mapping = table[b'stsc'][0]
        chunks = {u32(i): u32(i + 4) for i in range(mapping + 8, table[b'stsc'][1], 12)}
        key = b'co64' if b'co64' in table else b'stco'
        offsets = table[key][0]
        fmt = '>Q' if key == b'co64' else '>I'
        samples = 0
        per_chunk = 0
        for i in range(u32(offsets + 4)):
            per_chunk = chunks.get(i + 1, per_chunk)
            pos = struct.unpack_from(fmt, data, offsets + 8 + i * struct.calcsize(fmt))[0]
            for j in range(per_chunk):
                zero, typ, x, y, z = struct.unpack_from('<HHfff', data, pos + j * size)
                if zero or typ != 2 or not all(map(math.isfinite, (x, y, z))):
                    raise ValueError("Invalid gyro packet")
                samples += 1
        start, end = table[b'stts']
        runs = list(struct.iter_unpack('>II', data[start + 8:end]))
        if samples != count or sum(n for n, _ in runs) != count:
            raise ValueError("Timing and payload counts disagree")
        duration = sum(n * delta for n, delta in runs) / scale
        print(f"{samples} gyro packets, {duration:.5f} s, max sample duration {max(d for _, d in runs)*1000/scale:.2f} ms")
        return
    raise ValueError("No CAMM track")


for name in sys.argv[1:]:
    print(name)
    with open(name, 'rb') as file, mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ) as movie:
        check(movie)
