part of '../../../services/pjsip_service.dart';

/// 每轮重新查询本机网络。只连内网也算有网，SIP 节点是否应答由后续线路检测判断。
Future<PhoneDiagnosticItem> _checkDiagnosticNetwork(
  Connectivity connectivity,
) async {
  List<ConnectivityResult>? types;
  try {
    final check = connectivity is WindowsLanConnectivity
        ? connectivity.checkConnectivity(source: '一键诊断')
        : connectivity.checkConnectivity();
    types = (await check.timeout(
      const Duration(seconds: 4),
    )).where((type) => type != ConnectivityResult.none).toSet().toList();
  } catch (_) {
    // 查询失败时保留未知状态，仍允许线路沿自身配置探测 SIP 节点。
  }
  return PhoneDiagnosticItem(
    PhoneDiagnosticKind.network,
    status: types == null
        ? PhoneDiagnosticStatus.warning
        : types.isEmpty
        ? PhoneDiagnosticStatus.failed
        : PhoneDiagnosticStatus.passed,
    networkTypes: types,
  );
}
