"""Classify UDP payloads per local port and 10 s bucket: DHT queries/responses (bencode) vs uTP."""
import sys
import re
import struct
import collections
import datetime

sys.path.insert(0, '.')
import pcapng_summary as ps

path = sys.argv[1]
ports = {int(p): n for p, n in (x.split('=') for x in sys.argv[2:])}
local = '10.2.0.2'
buckets = collections.defaultdict(collections.Counter)
first_last = {}


def classify(payload):
    if payload[:1] == b'd':
        y = re.search(rb'1:y1:([qre])', payload)
        q = re.search(rb'1:q\d+:([a-z_]+)', payload)
        if y:
            kind = {b'q': 'q', b'r': 'r', b'e': 'err'}[y.group(1)]
            if kind == 'q' and q:
                return 'dht-q:' + q.group(1).decode()
            return 'dht-' + kind
        return 'dht?'
    if len(payload) >= 20 and (payload[0] & 0x0F) == 1 and (payload[0] >> 4) <= 4:
        return 'utp'
    return 'other'


for iface, ts, pkt, origlen, comment in ps.packets(path):
    if not ((pkt[0] >> 4) == 4 and len(pkt) >= 28):
        continue
    ihl = (pkt[0] & 0x0F) * 4
    if pkt[9] != 17:
        continue
    src = '.'.join(str(b) for b in pkt[12:16])
    dst = '.'.join(str(b) for b in pkt[16:20])
    sport, dport = struct.unpack_from('>HH', pkt, ihl)
    payload = pkt[ihl + 8:]
    if src == local and sport in ports:
        who, direction = ports[sport], 'out'
    elif dst == local and dport in ports:
        who, direction = ports[dport], 'in'
    else:
        continue
    kind = classify(payload)
    if kind.startswith('dht-q:'):
        kind = 'dht-q'  # fold query types into one column
    t = datetime.datetime.fromtimestamp(ts).strftime('%H:%M:%S')[:-1] + '0'
    buckets[t]['%s %s %s' % (who, direction, kind)] += 1

cols = sorted({k for b in buckets.values() for k in b})
print('time      ' + ' | '.join(cols))
for t in sorted(buckets):
    print(t + '  ' + ' | '.join('%*d' % (len(c), buckets[t].get(c, 0)) for c in cols))
