#!/usr/bin/env python3
"""向 Mach-O 主二进制追加 LC_LOAD_DYLIB（写入 load command 后的空闲 padding）"""
import struct, sys, shutil

def align8(n): return (n + 7) & ~7

def inject(path, dylib_path, dry=False):
    with open(path, 'r+b') as f:
        hdr = f.read(32)
        magic, cputype, cpusub, filetype, ncmds, sizeofcmds, flags, _ = struct.unpack('<IiiIIIII', hdr)
        assert magic == 0xfeedfacf, hex(magic)
        loadcmds = f.read(sizeofcmds)
        # 计算即将写入的位置
        end = 32 + sizeofcmds
        # 找 __TEXT.__text 的 fileoff 作为上界
        limit = None
        off = 0
        for _ in range(ncmds):
            cmd, cmdsize = struct.unpack('<II', loadcmds[off:off+8])
            if cmd == 0x19:
                segname = loadcmds[off+8:off+24].rstrip(b'\0').decode()
                if segname == '__TEXT':
                    nsects = struct.unpack('<I', loadcmds[off+64:off+68])[0]
                    s = off + 72
                    # 第一个 section 的 fileoff
                    soff = struct.unpack('<I', loadcmds[s+48:s+52])[0]
                    limit = soff
            off += cmdsize
        name = dylib_path.encode() + b'\0'
        cmdsize = align8(24 + len(name))
        if limit is not None and end + cmdsize > limit:
            raise SystemExit(f'no room: end={end:#x} need={cmdsize} limit={limit:#x}')
        # 目标区域必须全是 0（load commands 之后的 padding），否则说明会踩到真实数据
        f.seek(end); pad = f.read(cmdsize)
        if pad.count(0) != cmdsize:
            raise SystemExit(f'padding not zero at {end:#x}, refuse to write')
        cmd = struct.pack('<IIIIII', 0xC, cmdsize, 24, 0, 0, 0) + name.ljust(cmdsize - 24, b'\0')
        print(f'ncmds={ncmds} sizeofcmds={sizeofcmds:#x} end={end:#x} room_until={limit:#x} add={cmdsize}')
        if dry: return
        f.seek(end); f.write(cmd)
        f.seek(16); f.write(struct.pack('<I', ncmds + 1))
        f.seek(20); f.write(struct.pack('<I', sizeofcmds + cmdsize))
    print('injected', path, '->', dylib_path)

if __name__ == '__main__':
    inject(sys.argv[1], sys.argv[2], dry=('--dry' in sys.argv))
