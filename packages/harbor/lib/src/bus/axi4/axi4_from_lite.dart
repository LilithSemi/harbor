import 'package:rohd/rohd.dart';

import 'axi4_interface.dart';
import 'axi4_lite_interface.dart';

/// An AXI4 manager port wired to the AXI4-Lite manager port [l]. It sends
/// ID 0, LEN 0, full width SIZE, INCR and WLAST 1. RID, BID and RLAST go
/// nowhere.
Axi4Interface harborAxi4FromLiteMaster(Axi4LiteInterface l) {
  final a = Axi4Interface(
    addressWidth: l.addressWidth,
    dataWidth: l.dataWidth,
    idWidth: 1,
  );
  for (final d in ['AW', 'AR']) {
    a.port('${d}ID') <= Const(0);
    a.port('${d}ADDR') <= l.port('${d}ADDR');
    a.port('${d}LEN') <= Const(0, width: Axi4Interface.lenWidth);
    a.port('${d}SIZE') <=
        Const((l.dataWidth ~/ 8).bitLength - 1, width: Axi4Interface.sizeWidth);
    a.port('${d}BURST') <= Const(1, width: Axi4Interface.burstWidth);
    a.port('${d}LOCK') <= Const(0);
    a.port('${d}CACHE') <= Const(0, width: Axi4Interface.cacheWidth);
    a.port('${d}PROT') <= l.port('${d}PROT');
    a.port('${d}QOS') <= Const(0, width: Axi4Interface.qosWidth);
    a.port('${d}VALID') <= l.port('${d}VALID');
    l.port('${d}READY') <= a.port('${d}READY');
  }
  a.wData <= l.wData;
  a.wStrb <= l.wStrb;
  a.wLast <= Const(1);
  a.wValid <= l.wValid;
  l.wReady <= a.wReady;
  l.bValid <= a.bValid;
  l.bResp <= a.bResp;
  a.bReady <= l.bReady;
  l.rValid <= a.rValid;
  l.rData <= a.rData;
  l.rResp <= a.rResp;
  a.rReady <= l.rReady;
  return a;
}
