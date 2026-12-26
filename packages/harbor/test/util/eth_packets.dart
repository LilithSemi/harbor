// Packet builders for the Ethernet RX checksum tests.

/// One's complement sum of [b] as big endian halfwords.
int ethOnesSum(List<int> b, [int start = 0]) {
  var s = start;
  for (var i = 0; i < b.length; i += 2) {
    s += (b[i] << 8) | (i + 1 < b.length ? b[i + 1] : 0);
  }
  while (s > 0xffff) {
    s = (s & 0xffff) + (s >> 16);
  }
  return s;
}

int ethChecksum(List<int> b, [int start = 0]) => ~ethOnesSum(b, start) & 0xffff;

List<int> ethBe16(int v) => [v >> 8 & 0xff, v & 0xff];

const ethIp4A = [192, 168, 0, 1];
const ethIp4B = [192, 168, 0, 199];
final ethIp6A = [0x20, 0x01, 0x0d, 0xb8, for (var i = 0; i < 11; i++) i, 1];
final ethIp6B = [
  0x20,
  0x01,
  0x0d,
  0xb8,
  for (var i = 0; i < 11; i++) 0x40 + i,
  2,
];

/// TCP or UDP segment with its checksum over the pseudo header.
List<int> ethL4(
  int proto,
  List<int> src,
  List<int> dst,
  List<int> payload, {
  bool zero = false,
  int fix = 0,
}) {
  final udp = proto == 17;
  final len = (udp ? 8 : 20) + payload.length;
  final seg = udp
      ? [...ethBe16(0x1234), ...ethBe16(53), ...ethBe16(len), 0, 0, ...payload]
      : [
          ...ethBe16(0xc000),
          ...ethBe16(80),
          0x11,
          0x22,
          0x33,
          0x44,
          0,
          0,
          0,
          0,
          0x50,
          0x18,
          ...ethBe16(0x2000),
          0,
          0,
          0,
          0,
          ...payload,
        ];
  if (!zero) {
    final pseudo = [...src, ...dst, 0, proto, ...ethBe16(len)];
    var c = ethChecksum(seg, ethOnesSum(pseudo));
    if (udp && c == 0) c = 0xffff;
    c ^= fix;
    final at = udp ? 6 : 16;
    seg[at] = c >> 8;
    seg[at + 1] = c & 0xff;
  }
  return seg;
}

List<int> ethIpv4(
  int proto,
  List<int> l4, {
  int options = 0,
  int fragment = 0,
  int fix = 0,
  int extraLen = 0,
}) {
  final ihl = 5 + options;
  final h = [
    0x40 | ihl,
    0,
    ...ethBe16(4 * ihl + l4.length + extraLen),
    0x12,
    0x34,
    ...ethBe16(fragment),
    64,
    proto,
    0,
    0,
    ...ethIp4A,
    ...ethIp4B,
    for (var i = 0; i < 4 * options; i++) 1,
  ];
  final c = ethChecksum(h) ^ fix;
  h[10] = c >> 8;
  h[11] = c & 0xff;
  return [...h, ...l4];
}

List<int> ethIpv6(int next, List<int> l4) => [
  0x60,
  0,
  0,
  0,
  ...ethBe16(l4.length),
  next,
  64,
  ...ethIp6A,
  ...ethIp6B,
  ...l4,
];

List<int> ethFrame(int type, List<int> l3, {bool vlan = false}) {
  final f = [
    0x02,
    0,
    0,
    0,
    0,
    0,
    0x02,
    0x11,
    0x22,
    0x33,
    0x44,
    0x55,
    if (vlan) ...[0x81, 0x00, 0x00, 0x05],
    ...ethBe16(type),
    ...l3,
  ];
  // The MAC pads a short frame to 60 bytes.
  return [...f, for (var i = f.length; i < 60; i++) 0];
}

List<int> ethPayload(int n, [int seed = 1]) => [
  for (var i = 0; i < n; i++) (seed * 31 + i * 7) & 0xff,
];
