import sys, struct
p, val = sys.argv[1], int(sys.argv[2],16)
d = bytearray(open(p,'rb').read())
pe = struct.unpack_from('<I', d, 0x3c)[0]; opt = pe + 24
magic = struct.unpack_from('<H', d, opt)[0]
off = opt + (70 if magic==0x20b else 54)
struct.pack_into('<H', d, off, val)
cks = opt + (64 if magic==0x20b else 32)
struct.pack_into('<I', d, cks, 0)
open(p,'wb').write(d)
print('dllc=0x%x' % val)