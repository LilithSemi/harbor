import 'package:rohd/rohd.dart';

import 'eth_frame_fifo.dart' show harborEthRxStatusPad;

/// RX checksum check on the sys clock.
///
/// The check reads the words that the RX DMA takes from the RX frame FIFO.
/// It finds the Ethernet header, one optional VLAN tag (TPID 0x8100 or
/// 0x88A8), an IPv4 or IPv6 header and a TCP or UDP header. With [pad], a
/// word with [harborEthRxStatusPad] in `status` has 2 pad bytes before the
/// frame.
///
/// `ip_status` is for the IPv4 header checksum and `l4_status` is for the
/// TCP or UDP checksum over the pseudo header. Each is [notChecked], [ok]
/// or [bad]:
///
/// - `ip_status` is [notChecked] for a frame with no IPv4 header, a version
///   other than 4, an IHL less than 5 or a header that does not fit in the
///   frame.
/// - `l4_status` is [notChecked] for a frame with no IPv4 or IPv6 header,
///   an IPv4 header that is not [ok], an IPv4 fragment, an IPv6 next header
///   other than TCP or UDP, an IP length longer than the frame, a TCP or
///   UDP header that does not fit, a UDP length that is not the IP payload
///   length, or a UDP checksum of 0 over IPv4. A UDP checksum of 0 over
///   IPv6 is [bad].
///
/// The values change 5 cycles after the last word of each frame. A frame
/// can start in the cycle after the last word of the frame before. `busy`
/// is high from the cycle after a word until the values are ready.
class HarborEthRxCsum extends Module {
  /// True when the frames can have the RX head pad.
  final bool pad;

  /// No check was done.
  static const notChecked = 0;

  /// The checksum is correct.
  static const ok = 1;

  /// The checksum is not correct.
  static const bad = 2;

  Logic get busy => output('busy');
  Logic get ipStatus => output('ip_status');
  Logic get l4Status => output('l4_status');

  HarborEthRxCsum(
    Logic clk,
    Logic reset, {
    required Logic fire,
    required Logic data,
    required Logic bytes,
    required Logic last,
    required Logic status,
    required this.pad,
    super.name = 'eth_rx_csum',
  }) : super(definitionName: 'HarborEthRxCsum${pad ? '_p' : ''}') {
    clk = addInput('clk', clk);
    reset = addInput('reset', reset);
    fire = addInput('fire', fire);
    data = addInput('data', data, width: 32);
    bytes = addInput('bytes', bytes, width: 2);
    last = addInput('last', last);
    status = addInput('status', status, width: 8);
    final busyOut = addOutput('busy');
    final ipOut = addOutput('ip_status', width: 2);
    final l4Out = addOutput('l4_status', width: 2);

    // Halfword indexes from the buffer start. A frame has at most 1520
    // bytes with the pad, so 11 bits are enough.
    const hw = 11;
    const ww = hw - 1;
    Logic c(int v, int w) => Const(v, width: w);
    // The two network order halfwords of a word, byte 0 first.
    List<Logic> halves(Logic d) => [
      [d.getRange(0, 8), d.getRange(8, 16)].concat(),
      [d.getRange(16, 24), d.getRange(24, 32)].concat(),
    ];

    // Stage 1: the word and its index. The Ethernet header is read here.
    final nextW = Logic(name: 'next_w', width: ww);
    final p1v = Logic(name: 'p1_valid');
    final p1d = Logic(name: 'p1_data', width: 32);
    final p1w = Logic(name: 'p1_w', width: ww);
    final p1last = Logic(name: 'p1_last');
    final p1bytes = Logic(name: 'p1_bytes', width: 2);
    final p1pad = Logic(name: 'p1_pad');
    Sequential(clk, reset: reset, [
      p1v < fire,
      If(fire, then: [nextW < mux(last, c(0, ww), nextW + 1)]),
    ]);
    Sequential(clk, [
      p1d < data,
      p1w < nextW,
      p1last < last,
      p1bytes < bytes,
      p1pad < (pad ? status[7] : Const(0)),
    ]);

    final vlan = Logic(name: 'eth_vlan');
    final v4 = Logic(name: 'eth_v4');
    final v6 = Logic(name: 'eth_v6');
    final s3 = Logic(name: 'l3_start', width: hw);
    final p1h = halves(p1d);
    final p1h0 = [p1w, Const(0)].concat().named('p1_h0');
    final etPos = (c(6, hw) + p1pad.zeroExtend(hw)).named('et_pos');
    final vtPos = (c(8, hw) + p1pad.zeroExtend(hw)).named('vt_pos');
    final s3Plain = (c(7, hw) + p1pad.zeroExtend(hw)).named('s3_plain');
    final s3Tag = (c(9, hw) + p1pad.zeroExtend(hw)).named('s3_tag');
    final ethRules = <Conditional>[
      If(p1w.eq(0), then: [vlan < 0, v4 < 0, v6 < 0, s3 < c(0, hw)]),
    ];
    for (var j = 0; j < 2; j++) {
      final h = (p1h0 | c(j, hw)).named('p1_h$j');
      final v = p1h[j];
      final tag = (v.eq(0x8100) | v.eq(0x88A8)).named('p1_tag$j');
      ethRules.addAll([
        If(
          h.eq(etPos),
          then: [
            vlan < tag,
            v4 < ~tag & v.eq(0x0800),
            v6 < ~tag & v.eq(0x86DD),
            s3 < mux(tag, s3Tag, s3Plain),
          ],
        ),
        If(h.eq(vtPos) & vlan, then: [v4 < v.eq(0x0800), v6 < v.eq(0x86DD)]),
      ]);
    }
    Sequential(clk, reset: reset, [If(p1v, then: ethRules)]);

    // Stage 2: the IP and the TCP or UDP header, and the sums.
    final p2v = Logic(name: 'p2_valid');
    final p2d = Logic(name: 'p2_data', width: 32);
    final p2w = Logic(name: 'p2_w', width: ww);
    final p2last = Logic(name: 'p2_last');
    final p2bytes = Logic(name: 'p2_bytes', width: 2);
    Sequential(clk, reset: reset, [p2v < p1v]);
    Sequential(clk, [p2d < p1d, p2w < p1w, p2last < p1last, p2bytes < p1bytes]);

    final verOk = Logic(name: 'ip_ver_ok');
    final ihl = Logic(name: 'ip_ihl', width: 4);
    final l3Len = Logic(name: 'ip_len', width: 16);
    final frag = Logic(name: 'ip_frag');
    final proto = Logic(name: 'ip_proto', width: 8);
    final s4 = Logic(name: 'l4_start', width: hw);
    final udpLen = Logic(name: 'udp_len', width: 16);
    final udpZero = Logic(name: 'udp_zero');
    final ipAcc = Logic(name: 'ip_acc', width: 21);
    final l4Acc = Logic(name: 'l4_acc', width: 27);
    final lastW = Logic(name: 'last_w', width: ww);
    final lastBytes = Logic(name: 'last_bytes', width: 2);
    final l4End = Logic(name: 'l4_end', width: 17);
    final l4LastH = Logic(name: 'l4_last_h', width: 17);
    final l4Odd = Logic(name: 'l4_odd');

    // TCP or UDP length from the IP header.
    final hdrBytes = [ihl, c(0, 2)].concat().zeroExtend(16).named('ip_hdr_len');
    final l4Len = mux(v4, l3Len - hdrBytes, l3Len).named('l4_len');
    final l4Halves = ((l4Len.zeroExtend(17) + 1) >>> 1).named('l4_halves');

    final p2h = halves(p2d);
    final p2h0 = [p2w, Const(0)].concat().named('p2_h0');
    final first = p2w.eq(0).named('p2_first');
    final l3Rules = <Conditional>[
      If(
        first,
        then: [
          verOk < 0,
          ihl < c(0, 4),
          l3Len < c(0, 16),
          frag < 0,
          proto < c(0, 8),
          s4 < c(0, hw),
          udpLen < c(0, 16),
          udpZero < 0,
        ],
      ),
    ];
    final ipAdd = <Logic>[];
    final l4Add = <Logic>[];
    for (var j = 0; j < 2; j++) {
      final h = (p2h0 | c(j, hw)).named('p2_h$j');
      final v = p2h[j];
      final inL3 = ((v4 | v6) & h.gte(s3)).named('in_l3_$j');
      final r = (h - s3).named('l3_rel$j');
      final q = (h - s4).named('l4_rel$j');
      Logic at(int k) => inL3 & r.eq(k);
      Logic within(int lo, int hi) => r.gte(lo) & r.lt(hi);
      l3Rules.addAll([
        If(
          at(0),
          then: [
            verOk < mux(v4, v.getRange(12).eq(4), v.getRange(12).eq(6)),
            ihl < v.getRange(8, 12),
            s4 <
                s3 +
                    mux(
                      v4,
                      [v.getRange(8, 12), Const(0)].concat().zeroExtend(hw),
                      c(20, hw),
                    ),
          ],
        ),
        If(at(1) & v4, then: [l3Len < v]),
        If(at(2) & v6, then: [l3Len < v]),
        If(
          at(3),
          then: [
            If(
              v4,
              then: [frag < v[13] | v.getRange(0, 13).or()],
              orElse: [proto < v.getRange(8, 16)],
            ),
          ],
        ),
        If(at(4) & v4, then: [proto < v.getRange(0, 8)]),
        If(inL3 & q.eq(2), then: [udpLen < v]),
        If(inL3 & q.eq(3), then: [udpZero < v.eq(0)]),
      ]);
      final ipM =
          (v4 &
                  inL3 &
                  (r.lt(10) | r.lt([ihl, Const(0)].concat().zeroExtend(hw))))
              .named('ip_mask$j');
      final addrM = (inL3 & ((v4 & within(6, 10)) | (v6 & within(4, 20))))
          .named('addr_mask$j');
      final hx = h.zeroExtend(17);
      final l4M = (inL3 & h.gte(s4) & hx.lt(l4End)).named('l4_mask$j');
      // The last byte of an odd length is summed with a 0 after it.
      final odd = (l4Odd & hx.eq(l4LastH)).named('l4_odd$j');
      final l4V = mux(
        odd,
        [v.getRange(8, 16), c(0, 8)].concat(),
        v,
      ).named('l4_val$j');
      ipAdd.add(mux(ipM, v, c(0, 16)).zeroExtend(21));
      l4Add.add(mux(addrM, v, mux(l4M, l4V, c(0, 16))).zeroExtend(27));
    }
    Sequential(clk, reset: reset, [
      If(
        p2v,
        then: [
          ...l3Rules,
          ipAcc < mux(first, c(0, 21), ipAcc) + ipAdd[0] + ipAdd[1],
          l4Acc < mux(first, c(0, 27), l4Acc) + l4Add[0] + l4Add[1],
          If(p2last, then: [lastW < p2w, lastBytes < p2bytes]),
        ],
      ),
      // The L4 end is a flop after the IP fields. It is used only from L3
      // halfword 10, which comes at least 4 words after them.
      If.block([
        Iff(p2v & first, [l4End < c(0, 17), l4LastH < c(0, 17), l4Odd < 0]),
        Else([
          l4End < s4.zeroExtend(17) + l4Halves,
          l4LastH < s4.zeroExtend(17) + l4Halves - 1,
          l4Odd < l4Len[0],
        ]),
      ]),
    ]);

    // Stage 3: the checks and the first fold.
    final f1v = Logic(name: 'f1_valid');
    final f2v = Logic(name: 'f2_valid');
    Sequential(clk, reset: reset, [f1v < p2v & p2last, f2v < f1v]);
    // Word 0 of the next frame can reset the stage 1 fields in the cycle
    // after the last word, so stage 3 uses copies made on the last word.
    final v4F = Logic(name: 'last_v4');
    final v6F = Logic(name: 'last_v6');
    final s3F = Logic(name: 'last_l3_start', width: hw);
    Sequential(clk, reset: reset, [
      If(p2v & p2last, then: [v4F < v4, v6F < v6, s3F < s3]),
    ]);
    final l4LenF = mux(v4F, l3Len - hdrBytes, l3Len).named('last_l4_len');

    final frameBytes =
        ([lastW, c(0, 2)].concat().zeroExtend(17) +
                mux(lastBytes.eq(0), c(4, 17), lastBytes.zeroExtend(17)))
            .named('frame_bytes');
    final l3Off = [s3F, Const(0)].concat().zeroExtend(17).named('l3_off');
    final hdr17 = mux(v4F, hdrBytes.zeroExtend(17), c(40, 17)).named('hdr_17');
    final l3Bytes = mux(
      v4F,
      l3Len.zeroExtend(17),
      l3Len.zeroExtend(17) + 40,
    ).named('l3_bytes');
    final hdrFits = frameBytes.gte(l3Off + hdr17).named('hdr_fits');
    final allFits = frameBytes.gte(l3Off + l3Bytes).named('all_fits');
    final ipCheck = (v4F & verOk & ihl.gte(5) & hdrFits).named('ip_check');
    final tcp = proto.eq(6).named('is_tcp');
    final udp = proto.eq(17).named('is_udp');
    final l3Ok =
        ((v4F & ipCheck & l3Len.gte(hdrBytes) & ~frag) |
                (v6F & verOk & hdrFits))
            .named('l3_ok');
    final lenOk =
        ((tcp & l4LenF.gte(20)) | (udp & l4LenF.gte(8) & udpLen.eq(l4LenF)))
            .named('l4_len_ok');
    final l4Check = (l3Ok & allFits & lenOk & ~(v4F & udp & udpZero)).named(
      'l4_check',
    );
    final l4Sum = (l4Acc + proto.zeroExtend(27) + l4LenF.zeroExtend(27)).named(
      'l4_sum',
    );

    final ipFold = Logic(name: 'ip_fold', width: 17);
    final l4Fold = Logic(name: 'l4_fold', width: 17);
    final ipCheckR = Logic(name: 'ip_check_r');
    final l4CheckR = Logic(name: 'l4_check_r');
    final l4BadR = Logic(name: 'l4_force_bad');
    Sequential(clk, [
      If(
        f1v,
        then: [
          ipFold <
              ipAcc.getRange(0, 16).zeroExtend(17) +
                  ipAcc.getRange(16).zeroExtend(17),
          l4Fold <
              l4Sum.getRange(0, 16).zeroExtend(17) +
                  l4Sum.getRange(16).zeroExtend(17),
          ipCheckR < ipCheck,
          l4CheckR < l4Check,
          l4BadR < v6F & udp & udpZero,
        ],
      ),
    ]);

    // Stage 4: the last fold and the result.
    Logic folded(Logic f) =>
        (f.getRange(0, 16) + f[16].zeroExtend(16)).eq(0xFFFF);
    final ipGood = folded(ipFold).named('ip_good');
    final l4Good = folded(l4Fold).named('l4_good');
    final ipR = Logic(name: 'ip_status_r', width: 2);
    final l4R = Logic(name: 'l4_status_r', width: 2);
    Sequential(clk, reset: reset, [
      If(
        f2v,
        then: [
          ipR < mux(ipCheckR, mux(ipGood, c(ok, 2), c(bad, 2)), c(0, 2)),
          l4R <
              mux(
                l4CheckR & (~ipCheckR | ipGood),
                mux(l4Good & ~l4BadR, c(ok, 2), c(bad, 2)),
                c(notChecked, 2),
              ),
        ],
      ),
    ]);
    ipOut <= ipR;
    l4Out <= l4R;
    busyOut <= p1v | p2v | f1v | f2v;
  }
}
