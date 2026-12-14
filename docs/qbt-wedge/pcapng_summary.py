"""Minimal pcapng reader for pktmon captures: lists packets per interface with IP/UDP/TCP fields."""
import struct
import sys
import collections
import datetime


def read_blocks(path):
    with open(path, 'rb') as f:
        data = f.read()
    off = 0
    endian = '<'
    while off + 12 <= len(data):
        btype, blen = struct.unpack_from(endian + 'II', data, off)
        if btype == 0x0A0D0D0A:
            magic = struct.unpack_from('<I', data, off + 8)[0]
            endian = '<' if magic == 0x1A2B3C4D else '>'
            btype, blen = struct.unpack_from(endian + 'II', data, off)
        body = data[off + 8: off + blen - 4]
        yield btype, body, endian
        off += blen


def parse_options(buf, endian):
    opts = []
    i = 0
    while i + 4 <= len(buf):
        code, length = struct.unpack_from(endian + 'HH', buf, i)
        if code == 0:
            break
        val = buf[i + 4: i + 4 + length]
        opts.append((code, val))
        i += 4 + ((length + 3) & ~3)
    return opts


def packets(path):
    ifaces = []
    for btype, body, endian in read_blocks(path):
        if btype == 1:  # IDB
            linktype, _snap = struct.unpack_from(endian + 'HxxI', body, 0)
            opts = parse_options(body[8:], endian)
            name = next((v.decode('utf-8', 'replace') for c, v in opts if c == 2), '')
            desc = next((v.decode('utf-8', 'replace') for c, v in opts if c == 3), '')
            ifaces.append({'linktype': linktype, 'name': name, 'desc': desc, 'idx': len(ifaces)})
        elif btype == 6:  # EPB
            iface, tsh, tsl, caplen, origlen = struct.unpack_from(endian + 'IIIII', body, 0)
            pkt = body[20: 20 + caplen]
            opts = parse_options(body[20 + ((caplen + 3) & ~3):], endian)
            comment = ' / '.join(v.decode('utf-8', 'replace') for c, v in opts if c == 1)
            flags = next((struct.unpack_from(endian + 'I', v)[0] for c, v in opts if c == 2 and len(v) >= 4), None)
            direction = {1: 'in', 2: 'out'}.get(flags & 3, '?') if flags is not None else '?'
            comment = (direction + ' ' + comment).strip()
            ts = ((tsh << 32) | tsl) / 1e6  # default microseconds
            yield ifaces[iface] if iface < len(ifaces) else {'linktype': -1, 'name': '?', 'desc': ''}, ts, pkt, origlen, comment


def parse_ip(linktype, pkt):
    if linktype == 1 and len(pkt) >= 20 and (pkt[0] >> 4) == 4 and (pkt[0] & 0x0F) >= 5 and \
            struct.unpack_from('>H', pkt, 12)[0] not in (0x0800, 0x86DD, 0x0806, 0x8100):
        linktype = 101  # pktmon labels tunnel (raw IP) packets as Ethernet
    if linktype == 1:  # Ethernet
        if len(pkt) < 14:
            return None
        ethertype = struct.unpack_from('>H', pkt, 12)[0]
        if ethertype != 0x0800:
            return ('non-ipv4', ethertype)
        pkt = pkt[14:]
    elif linktype not in (101, 228):
        return None
    if len(pkt) < 20 or (pkt[0] >> 4) != 4:
        return None
    ihl = (pkt[0] & 0x0F) * 4
    proto = pkt[9]
    src = '.'.join(str(b) for b in pkt[12:16])
    dst = '.'.join(str(b) for b in pkt[16:20])
    sport = dport = None
    if proto in (6, 17) and len(pkt) >= ihl + 4:
        sport, dport = struct.unpack_from('>HH', pkt, ihl)
    return (proto, src, dst, sport, dport)


if __name__ == '__main__':
    path = sys.argv[1]
    mode = sys.argv[2] if len(sys.argv) > 2 else 'summary'
    local = '10.2.0.2'
    ports = {int(p): n for p, n in (x.split('=') for x in sys.argv[3:])} if len(sys.argv) > 3 else {}
    buckets = collections.defaultdict(lambda: collections.Counter())
    per_iface = collections.Counter()
    for iface, ts, pkt, origlen, comment in packets(path):
        ip = parse_ip(iface['linktype'], pkt)
        when = datetime.datetime.fromtimestamp(ts).strftime('%H:%M:%S')
        per_iface[(iface['name'] or iface['desc'], iface['linktype'])] += 1
        if mode == 'list':
            print(when, iface.get('idx'), ip, origlen, comment[:60])
            continue
        if not ip or ip[0] in ('non-ipv4',):
            continue
        proto, src, dst, sport, dport = ip
        if src == local:
            key = ports.get(sport, 'other:%s' % sport)
            buckets[when[:-1] + '0'][key + ' out'] += 1
        elif dst == local:
            key = ports.get(dport, 'other:%s' % dport)
            buckets[when[:-1] + '0'][key + ' in'] += 1
    if mode == 'summary':
        print('interfaces:', dict(per_iface))
        names = sorted({k for b in buckets.values() for k in b if not k.startswith('other')})
        print('time(10s) ' + ' '.join('%14s' % n for n in names) + '  other')
        for t in sorted(buckets):
            b = buckets[t]
            other = sum(v for k, v in b.items() if k.startswith('other'))
            print('%-9s ' % t + ' '.join('%14d' % b.get(n, 0) for n in names) + '  %d' % other)
