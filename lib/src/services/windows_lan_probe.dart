import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart';

/// Windows 网络列表管理器（NLM）可识别 IPv4 或 IPv6 的本地连接，包括隔离局域网。
Future<bool> hasWindowsLanConnection() => Isolate.run(_readLocalConnectivity);

bool _readLocalConnectivity() => using((arena) {
  // COM 初始化、查询和资源释放必须在同一线程执行。
  final hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  if (SUCCEEDED(hr)) {
    arena.onReleaseAll(CoUninitialize);
  } else if (hr != RPC_E_CHANGED_MODE) {
    throw WindowsException(hr);
  }

  final pointer = COMObject.createFromID(
    CLSID_NetworkListManager,
    IID_INetworkListManager,
    allocator: arena,
  );
  final manager = INetworkListManager(pointer)..detach();
  arena.onReleaseAll(manager.release);
  return manager.isConnected == VARIANT_TRUE;
});
