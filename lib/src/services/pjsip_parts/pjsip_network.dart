part of '../pjsip_service.dart';

/// 网络变化与 SIP 恢复策略。
///
/// 外部网络监听器只调用 [handleNetworkChanged]，不直接操作 PJSIP FFI。
/// 这里负责防抖、避免并发 IP Change，并根据引擎/账号状态选择正确恢复方式。
extension PjsipNetworkOperations on PjsipService {
  static const Duration _outgoingMediaRecoveryCooldown = Duration(
    milliseconds: 2500,
  );
  static const Duration _automaticRegistrationRecoveryDelay = Duration(
    seconds: 1,
  );
  static const Duration _automaticRegistrationCooldown = Duration(seconds: 10);
  // 参考 MicroSIP 的恢复节奏：网络变化只触发一次延迟处理，不把每一次
  // connectivity 抖动都立刻变成 pjsua_handle_ip_change()。VPN/Wi-Fi
  // 切换时系统可能连续上报多次路由变化，过于频繁地重建 PJSIP transport
  // 反而会让 ICE/STUN socket 一直处在 teardown/rebuild 过程中。
  static const Duration _sipIpChangeMinInterval = Duration(seconds: 8);

  /// 监听应用重新进入前台。
  ///
  /// 桌面系统休眠或应用长期处于后台时，网络类型可能仍然是 Wi-Fi，但原有
  /// SIP transport/REGISTER 已经失效。这里不直接重启线路，只在前台稳定一秒后
  /// 检查希望在线的账号，并对异常账号补发一次 REGISTER。
  void _startAppLifecycleMonitoring() {
    if (_appLifecycleListener != null || _isDisposed) return;
    _appLifecycleListener = AppLifecycleListener(
      onResume: () => unawaited(_handleApplicationResumed()),
    );
  }

  Future<void> _handleApplicationResumed() async {
    if (_isDisposed) return;
    _addLog('[网络诊断] 应用回到前台，重新检查网络和线路注册状态');

    await _checkCurrentNetwork('回到前台');
    if (_isDisposed || !_connectivityMonitorStarted) return;

    if (_uiState.accounts.isEmpty) {
      _resetLineRecoveryStateWithoutAccounts(reason: '应用回到前台');
      return;
    }
    if (!_uiState.isNetworkAvailable) {
      _addLog('[网络诊断] 回到前台时网络仍不可用，跳过线路自动重注册');
      return;
    }
    // 网络类型变化时先让现有 IP Change 流程完成，完成回调会再次安排检查。
    if (_pendingIpChange ||
        _ipChangeInProgress ||
        _uiState.networkState == PjsipNetworkState.waitingForStableNetwork) {
      return;
    }
    _scheduleAutomaticRegistrationRecovery(reason: '应用回到前台');
  }

  /// 启动本机网络首次检测与持续监听。整个 PjsipService 生命周期
  /// 只启动一次；Provider 销毁时由 _cleanup() 取消订阅。
  Future<void> _startConnectivityMonitoring() async {
    if (_connectivityMonitorStarted || _isDisposed) return;
    _connectivityMonitorStarted = true;
    _addLog('[网络诊断] 应用启动，开始监听网络变化并查询当前网络');

    // 先订阅再查询当前状态，避免 checkConnectivity() 执行期间漏掉切换事件。
    _connectivitySubscription = _connectivity.onConnectivityChanged.listen(
      (results) => _onConnectivityResults(results, source: '系统网络变化'),
      onError: (Object error, StackTrace stackTrace) =>
          _onConnectivityError('系统网络变化', error),
    );

    await _checkCurrentNetwork('启动初查');
  }

  Future<void> _checkCurrentNetwork(String source) async {
    final connectivity = _connectivity;
    late final List<ConnectivityResult> results;
    try {
      results = connectivity is WindowsLanConnectivity
          ? await connectivity.checkConnectivity(source: source)
          : await connectivity.checkConnectivity();
    } catch (error) {
      _onConnectivityError(source, error);
      return;
    }
    _onConnectivityResults(results, source: source);
  }

  void _onConnectivityError(String source, Object error) {
    // Windows 适配器在错误发生处记录原始读取或内网补查的具体阶段。
    if (_connectivity is WindowsLanConnectivity) return;
    _recordNetworkDiagnostic('$source，网络检测失败（$error），沿用当前网络状态');
  }

  void _recordNetworkDiagnostic(String detail) {
    if (_isDisposed || !_connectivityMonitorStarted) return;
    final previous = _lastNetworkDiagnostic;
    _lastNetworkDiagnostic = PjsipLog(detail);
    // 相同通知仍刷新摘要的时间，事件列表给状态变化留出空间。
    if (previous?.message != detail) _addLog('[网络诊断] $detail');
  }

  void logAccountDialogNetwork({
    required bool editing,
    required bool available,
  }) {
    final dialog = editing ? '编辑线路' : '添加线路';
    final result = available ? '可用，允许提交' : '不可用，禁用提交';
    _addLog('[网络诊断] $dialog表单打开时网络$result');
  }

  /// 将系统的多网络结果转换成 PJSIP 恢复事件。
  ///
  /// connectivity_plus 7 可能同时返回 Wi-Fi、VPN、Ethernet 等多个类型，所以
  /// 使用 Set 比较并去掉 none。首次检测只同步状态，不触发不必要的 IP Change。
  void _onConnectivityResults(
    List<ConnectivityResult> results, {
    required String source,
  }) {
    if (_isDisposed || !_connectivityMonitorStarted) return;
    final currentTypes = results
        .where((result) => result != ConnectivityResult.none)
        .toSet();
    final previousTypes = _lastConnectivityTypes;
    if (_connectivity is! WindowsLanConnectivity) {
      final types = results.map((type) => type.name).join(',');
      final decision = currentTypes.isEmpty ? '不可用' : '可用';
      _recordNetworkDiagnostic('$source，本机网络类型=[$types]，判定=$decision');
    }

    // checkConnectivity 与 stream 可能几乎同时返回；完全相同的结果直接去重。
    if (previousTypes != null &&
        previousTypes.length == currentTypes.length &&
        previousTypes.containsAll(currentTypes)) {
      return;
    }
    _lastConnectivityTypes = currentTypes;

    final isAvailable = currentTypes.isNotEmpty;
    if (!isAvailable) {
      _addLog('[网络诊断] 离线时禁用添加、启用和重启线路入口，线路设置页同时禁用刷新和重试');
    }
    if (previousTypes == null) {
      _uiState = _uiState.copyWith(
        isNetworkAvailable: isAvailable,
        networkState: isAvailable
            ? PjsipNetworkState.idle
            : PjsipNetworkState.offline,
      );
      if (!isAvailable) _pendingIpChange = true;
      _addLog(
        isAvailable
            ? '🌐 初始网络可用: ${_networkTypeLabel(currentTypes)}'
            : '🌐 初始网络不可用',
      );
      return;
    }

    final previousAvailable = previousTypes.isNotEmpty;
    final interfaceChanged =
        previousAvailable && isAvailable && previousTypes != currentTypes;
    _addLog(
      '🌐 网络类型变化: ${_networkTypeLabel(previousTypes)} -> '
      '${_networkTypeLabel(currentTypes)}',
    );
    handleNetworkChanged(
      isAvailable: isAvailable,
      // 从离线恢复必然需要处理旧 Transport；在线网络类型切换也按 IP 变化处理。
      interfaceChanged: !previousAvailable || interfaceChanged,
    );
  }

  String _networkTypeLabel(Set<ConnectivityResult> types) {
    if (types.isEmpty) return 'none';
    return types.map((type) => type.name).join(',');
  }

  /// 通知 PJSIP 网络状态发生变化。
  ///
  /// [isAvailable] 应表示网络基本可用，而不仅是“存在 Wi-Fi 网卡”。
  /// [interfaceChanged] 表示 IP、默认路由、Wi-Fi/网线或 VPN 发生了变化。
  void handleNetworkChanged({
    required bool isAvailable,
    bool interfaceChanged = true,
    Duration debounce = const Duration(milliseconds: 1200),
  }) {
    _networkChangeTimer?.cancel();
    if (!isAvailable || interfaceChanged) _lineDiagnosticObservations.clear();

    if (!isAvailable) {
      // 离线时不反复 REGISTER，也不销毁 PJSUA；只记录待恢复。网络恢复后
      // 再统一执行 IP Change，可避免网络抖动期间创建多个账号或 Transport。
      _pendingIpChange = _uiState.accounts.isNotEmpty;
      _uiState = _uiState.copyWith(
        isNetworkAvailable: false,
        networkState: PjsipNetworkState.offline,
      );
      _addLog(
        _pendingIpChange
            ? '[网络诊断] 收到离线通知，推迟 SIP 注册恢复'
            : '[网络诊断] 收到离线通知，当前没有线路需要恢复',
      );
      return;
    }

    if (_uiState.accounts.isEmpty) {
      _uiState = _uiState.copyWith(isNetworkAvailable: true);
      _resetLineRecoveryStateWithoutAccounts(reason: '网络变化');
      return;
    }

    _pendingIpChange = _pendingIpChange || interfaceChanged;
    if (interfaceChanged) {
      _startOutgoingMediaRecoveryCooldown('网络变化，等待 ICE/STUN 媒体端口稳定');
    }
    _uiState = _uiState.copyWith(
      isNetworkAvailable: true,
      networkState: PjsipNetworkState.waitingForStableNetwork,
    );

    // 系统切换网络时通常会连续产生多次事件，等待网络稳定后只处理一次。
    _networkChangeTimer = Timer(debounce, _recoverAfterNetworkChange);
  }

  void _recoverAfterNetworkChange() {
    if (!_uiState.isNetworkAvailable) {
      _addLog('[网络诊断] 网络变化后的延时恢复：应用仍判定离线，跳过本次 SIP 恢复');
      return;
    }

    if (!_uiState.isInitialized) {
      // 引擎尚未初始化时无需调用 IP Change。登录流程取得 SIP 凭证后，正常
      // 执行 init + register 就会使用当前最新网络。
      _pendingIpChange = false;
      _uiState = _uiState.copyWith(networkState: PjsipNetworkState.idle);
      _addLog('🌐 网络已恢复；PJSIP 尚未初始化，等待正常登录注册流程');
      return;
    }

    if (_uiState.accounts.isEmpty) {
      // PJSUA 已启动但账号尚未添加，不能调用 acc_set_registration；由登录
      // 流程继续调用 register()。
      _pendingIpChange = false;
      _uiState = _uiState.copyWith(networkState: PjsipNetworkState.idle);
      _addLog('🌐 网络已恢复；SIP 账号尚未创建，等待 register()');
      return;
    }

    if (_ipChangeInProgress) {
      // 上一次 IP Change 尚未完成，保留 pending 标记；完成回调后再处理一次。
      _pendingIpChange = true;
      _addLog('🌐 IP Change 正在处理中，已合并本次网络变化');
      return;
    }

    if (_pendingIpChange) {
      _requestSipIpChange(reason: '网络变化', force: false);
    } else {
      _scheduleAutomaticRegistrationRecovery(reason: '网络恢复');
    }
  }

  bool _canStartSipRecovery(String trigger) {
    if (!_uiState.isInitialized || _uiState.accounts.isEmpty) return false;
    if (!_uiState.isNetworkAvailable) {
      _addLog('[网络诊断] $trigger：应用判定离线，跳过本次 SIP 恢复');
      return false;
    }
    return true;
  }

  /// IP/路由未变化、只是 SIP 服务器短暂不可达时，可调用此方法重新 REGISTER。
  void retrySipRegistration() {
    if (!_canStartSipRecovery('手动重新注册')) return;

    var failed = false;
    var refreshed = 0;
    for (final account in _uiState.accounts.values) {
      if (!account.registrationEnabled ||
          account.registrationActionInProgress) {
        continue;
      }
      if (_bindings.pjsua_acc_is_valid(account.accId) == 0) continue;
      if (account.registrationStatus == 401 ||
          account.registrationStatus == 403) {
        _addLog('⚠️ 跳过认证失败线路的手动重注册: ${account.lineLabel}');
        continue;
      }

      _lineDiagnosticObservations.remove(account.accId);
      final status = _bindings.pjsua_acc_set_registration(account.accId, 1);
      if (status == 0) {
        refreshed++;
        _addLog('🌐 SIP 重新注册请求已发送: ${account.lineLabel}');
      } else {
        failed = true;
        _addLog('❌ SIP 重新注册失败: ${account.lineLabel}, pj_status=$status');
      }
    }

    if (refreshed > 0 && !failed) {
      _uiState = _uiState.copyWith(networkState: PjsipNetworkState.recovering);
    } else if (failed) {
      _uiState = _uiState.copyWith(networkState: PjsipNetworkState.failed);
    }
  }

  /// 安排一次事件驱动的异常线路检查。
  ///
  /// 新事件会覆盖尚未执行的旧事件，不创建周期轮询。每条线路还有独立冷却时间，
  /// 即使前后台和网络事件连续到达，也不会形成 REGISTER 重试循环。
  void _scheduleAutomaticRegistrationRecovery({
    required String reason,
    Duration delay = _automaticRegistrationRecoveryDelay,
  }) {
    if (_isDisposed) return;
    if (_uiState.accounts.isEmpty) {
      _resetLineRecoveryStateWithoutAccounts(reason: reason);
      return;
    }
    _automaticRegistrationRecoveryTimer?.cancel();
    _automaticRegistrationRecoveryTimer = Timer(delay, () {
      _automaticRegistrationRecoveryTimer = null;
      _recoverAbnormalRegistrations(reason);
    });
    _addLog('🌐 已安排线路状态检查: $reason，${delay.inMilliseconds}ms 后执行');
  }

  /// 检查 PJSIP 原生账号状态，并只刷新“希望在线但当前异常”的线路。
  void _recoverAbnormalRegistrations(String reason) {
    if (!_canStartSipRecovery('异常线路检查（$reason）')) return;

    if (_ipChangeInProgress || _pendingIpChange) {
      _addLog('🌐 网络恢复仍在处理中，暂缓线路状态检查: $reason');
      return;
    }

    final now = DateTime.now();
    var failed = false;
    var attempted = 0;
    var alreadyOnline = 0;
    for (final account in _uiState.accounts.values) {
      if (!account.registrationEnabled) {
        _addLog('⏸ 跳过已停用线路的自动重注册: ${account.lineLabel}');
        continue;
      }
      if (_bindings.pjsua_acc_is_valid(account.accId) == 0) {
        _addLog('⚠️ 跳过无效的 PJSIP 线路: ${account.lineLabel}');
        continue;
      }

      var nativeStatus = account.registrationStatus;
      var nativeExpires = account.registrationExpires;
      final infoRead = using((Arena arena) {
        final info = arena<pjsua_acc_info>();
        final status = _bindings.pjsua_acc_get_info(account.accId, info);
        if (status != 0) return false;
        nativeStatus = info.ref.statusAsInt;
        nativeExpires = info.ref.expires;
        return true;
      });
      if (!infoRead) {
        // 原生状态读取失败时不使用可能过期的 Flutter 缓存发起注册。
        // 等下一次前台或网络事件再检查，避免与账号编辑/删除发生竞争。
        _addLog('⚠️ 无法读取线路原生注册状态，本轮跳过: ${account.lineLabel}');
        continue;
      }

      if (nativeStatus == 200 && nativeExpires != 0) {
        alreadyOnline++;
        continue;
      }
      if (nativeStatus == 401 || nativeStatus == 403) {
        _addLog('⚠️ 跳过认证失败线路的自动重注册: ${account.lineLabel}');
        continue;
      }
      if (nativeStatus != null && nativeStatus! >= 100 && nativeStatus! < 200) {
        _addLog('⏳ 原生 REGISTER 正在处理中，本轮跳过: ${account.lineLabel}');
        continue;
      }

      // 正常的手动刷新/重启仍由原流程完成；但如果原生已经给出最终失败状态，
      // 说明 Flutter 的处理中标记可能因休眠丢失回调而滞留，允许本轮自愈。
      final hasDefinitiveFailure = nativeStatus != null && nativeStatus! >= 300;
      if (account.registrationActionInProgress && !hasDefinitiveFailure) {
        _addLog('⏳ 跳过正在处理注册的线路: ${account.lineLabel}');
        continue;
      }

      final lastAttemptAt = _lastAutomaticRegistrationAttemptAt[account.accId];
      if (lastAttemptAt != null &&
          now.difference(lastAttemptAt) < _automaticRegistrationCooldown) {
        _addLog('⏳ 自动重注册仍在冷却中: ${account.lineLabel}');
        continue;
      }

      _lineDiagnosticObservations.remove(account.accId);
      final status = _bindings.pjsua_acc_set_registration(account.accId, 1);
      if (status == 0) {
        attempted++;
        _lastAutomaticRegistrationAttemptAt[account.accId] = now;
        _addLog('🌐 自动重新注册请求已发送: ${account.lineLabel}, trigger=$reason');
      } else {
        failed = true;
        _lastAutomaticRegistrationAttemptAt[account.accId] = now;
        _addLog('❌ 自动重新注册请求失败: ${account.lineLabel}, pj_status=$status');
      }
    }

    // 自动恢复不建立第二套 UI 状态机。最终账号与网络状态统一由
    // on_reg_state 回调更新；这里仅记录同步提交请求是否失败。
    _addLog(
      '🌐 线路状态检查完成: trigger=$reason, '
      'online=$alreadyOnline, refreshed=$attempted, failed=$failed',
    );
  }

  void _cancelAutomaticRegistrationRecovery() {
    _automaticRegistrationRecoveryTimer?.cancel();
    _automaticRegistrationRecoveryTimer = null;
    _lastAutomaticRegistrationAttemptAt.clear();
  }

  /// 没有添加线路时，网络和前后台事件不应该进入 SIP 恢复流程。
  ///
  /// 这里统一取消延时任务并清除 pending 标记，避免页面短暂显示
  /// “线路恢复中”，也避免向没有账号的 PJSIP 引擎发起 IP Change。
  void _resetLineRecoveryStateWithoutAccounts({required String reason}) {
    if (_uiState.accounts.isNotEmpty) return;
    _networkChangeTimer?.cancel();
    _networkChangeTimer = null;
    _automaticRegistrationRecoveryTimer?.cancel();
    _automaticRegistrationRecoveryTimer = null;
    _lastAutomaticRegistrationAttemptAt.clear();
    _pendingIpChange = false;
    _uiState = _uiState.copyWith(
      networkState: _uiState.isNetworkAvailable
          ? PjsipNetworkState.idle
          : PjsipNetworkState.offline,
    );
    _addLog('🌐 跳过线路恢复: $reason，当前未添加线路');
  }

  bool requestSipNetworkRecovery({required String reason}) {
    if (!_canStartSipRecovery('手动网络恢复')) return false;

    _networkChangeTimer?.cancel();
    _startOutgoingMediaRecoveryCooldown('手动网络恢复，等待 ICE/STUN 重建');
    if (_ipChangeInProgress) {
      _pendingIpChange = true;
      _addLog('🌐 SIP 网络恢复已在进行，已合并手动请求: $reason');
      return true;
    }

    _addLog('🌐 手动触发 SIP 网络恢复: $reason');
    _requestSipIpChange(reason: reason, force: true);
    return true;
  }

  bool _requestSipIpChange({required String reason, required bool force}) {
    if (_ipChangeInProgress) {
      _pendingIpChange = true;
      _addLog('🌐 IP Change 正在处理中，已合并请求: $reason');
      return true;
    }

    final lastIpChangeAt = _lastSipIpChangeAt;
    if (!force && lastIpChangeAt != null) {
      final elapsed = DateTime.now().difference(lastIpChangeAt);
      if (elapsed < _sipIpChangeMinInterval) {
        final delay = _sipIpChangeMinInterval - elapsed;
        _pendingIpChange = true;
        _networkChangeTimer?.cancel();
        _networkChangeTimer = Timer(delay, _recoverAfterNetworkChange);
        _addLog(
          '🌐 网络变化过于频繁，延后 ${delay.inMilliseconds}ms 再处理 IP Change: $reason',
        );
        return true;
      }
    }

    _startIpChange(reason);
    return true;
  }

  void _startIpChange(String reason) {
    _lastSipIpChangeAt = DateTime.now();
    _lineDiagnosticObservations.clear();
    _startOutgoingMediaRecoveryCooldown('$reason：等待 ICE/STUN 媒体传输恢复');
    _refreshStunServersForCurrentAccounts('$reason 前');
    _pendingIpChange = false;
    _ipChangeInProgress = true;
    _ipChangeHadError = false;
    _uiState = _uiState.copyWith(networkState: PjsipNetworkState.recovering);

    final status = using((Arena arena) {
      final param = arena<pjsua_ip_change_param>();
      // 必须使用 PJSIP 默认值：默认会重启 Listener，并关闭失效的 TCP/TLS
      // Transport。直接使用全零结构会跳过这些关键恢复步骤。
      _bindings.pjsua_ip_change_param_default(param);
      return _bindings.pjsua_handle_ip_change(param);
    });

    if (status != 0) {
      _ipChangeInProgress = false;
      _uiState = _uiState.copyWith(networkState: PjsipNetworkState.failed);
      _addLog('❌ PJSIP 拒绝 IP Change 请求: pj_status=$status');
      _scheduleAutomaticRegistrationRecovery(reason: 'IP Change 请求失败后的兜底检查');
      return;
    }

    _addLog('🌐 PJSIP 已开始处理 IP/网络变化: $reason');
    _ipChangeTimeoutTimer?.cancel();
    _ipChangeTimeoutTimer = Timer(const Duration(seconds: 30), () {
      if (!_ipChangeInProgress) return;
      _ipChangeInProgress = false;
      _pendingIpChange = true;
      _uiState = _uiState.copyWith(networkState: PjsipNetworkState.failed);
      _addLog('❌ PJSIP IP Change 处理超时，可在网络稳定后重试');
    });
  }

  /// 由 on_ip_change_progress 转发。op/status 均为原生按值参数，不持有指针。
  void _handleIpChangeProgress(int op, int status) {
    if (status != 0) _ipChangeHadError = true;
    _addLog('🌐 IP Change 进度: op=$op, pj_status=$status');

    if (op != pjsua_ip_change_op.PJSUA_IP_CHANGE_OP_COMPLETED.value) return;

    _ipChangeTimeoutTimer?.cancel();
    _ipChangeInProgress = false;
    final succeeded = !_ipChangeHadError && status == 0;
    _uiState = _uiState.copyWith(
      networkState: succeeded
          ? PjsipNetworkState.idle
          : PjsipNetworkState.failed,
    );
    _addLog(succeeded ? '✅ SIP 网络恢复处理完成' : '❌ SIP 网络恢复未完全成功');
    if (succeeded) {
      _startOutgoingMediaRecoveryCooldown('IP Change 已完成，等待 ICE/STUN 稳定');
    }

    // 处理期间如果又发生网络变化，等当前回调完全结束后再启动下一轮。
    if (_pendingIpChange && _uiState.isNetworkAvailable) {
      _networkChangeTimer?.cancel();
      _networkChangeTimer = Timer(
        const Duration(seconds: 2),
        _recoverAfterNetworkChange,
      );
    } else if (_uiState.isNetworkAvailable) {
      _scheduleAutomaticRegistrationRecovery(reason: 'IP Change 完成');
    } else {
      _addLog('[网络诊断] IP Change 完成时应用判定离线，跳过后续 SIP 恢复检查');
    }
  }

  /// 外呼媒体恢复冷却窗口。
  ///
  /// 这个项目必须启用 ICE/STUN：否则 SIP 虽然可能接通，但服务器可能把
  /// RTP/DTLS-SRTP 发到旧端口或错误地址，表现为“接听没声音”。所以这里
  /// 绝不能通过关闭 STUN 来规避 `Failed creating STUN transport`。
  ///
  /// 真正要处理的是网络/IP/VPN 切换后的短暂不稳定期：PJSIP 的 ICE socket、
  /// STUN 映射和 DTLS media transport 需要一点时间完成 teardown/rebuild。
  /// 在这个窗口里继续外呼，容易出现 0 秒断开或媒体 transport 残留。因此
  /// 统一短暂拦截外呼，并给用户明确提示。
  void _startOutgoingMediaRecoveryCooldown(
    String reason, {
    Duration duration = _outgoingMediaRecoveryCooldown,
  }) {
    final until = DateTime.now().add(duration);
    if (_outgoingMediaRecoveryUntil != null &&
        _outgoingMediaRecoveryUntil!.isAfter(until)) {
      return;
    }
    _outgoingMediaRecoveryUntil = until;
    _outgoingMediaRecoveryReason = reason;
    _outgoingMediaRecoveryTimer?.cancel();
    _outgoingMediaRecoveryTimer = Timer(duration, () {
      _outgoingMediaRecoveryTimer = null;
      _outgoingMediaRecoveryUntil = null;
      _outgoingMediaRecoveryReason = null;
    });
    _addLog('🌐 外呼媒体恢复冷却: $reason，${duration.inMilliseconds}ms');
  }

  Duration? _outgoingMediaRecoveryRemaining() {
    final until = _outgoingMediaRecoveryUntil;
    if (until == null) return null;
    final remaining = until.difference(DateTime.now());
    if (remaining <= Duration.zero) {
      _outgoingMediaRecoveryTimer?.cancel();
      _outgoingMediaRecoveryTimer = null;
      _outgoingMediaRecoveryUntil = null;
      _outgoingMediaRecoveryReason = null;
      return null;
    }
    return remaining;
  }

  // 临时绕过外呼策略后保留此方法，便于恢复。
  // ignore: unused_element
  bool _warnIfOutgoingMediaRecoveryActive() {
    final remaining = _outgoingMediaRecoveryRemaining();
    if (remaining == null) return false;
    final seconds = math.max(1, (remaining.inMilliseconds / 1000).ceil());
    final reason = _outgoingMediaRecoveryReason ?? '网络媒体恢复中';
    final message = '网络媒体恢复中，请 ${seconds}s 后再外呼';
    ToastUtil.showWarning(
      AppRuntimeLocalizer.resolve(
        (l) => l.runtimeNetworkRecovering(seconds),
        message,
      ),
    );
    _addLog(
      '⚠️ $message: $reason'
      '${_lastSipIpChangeAt == null ? '' : ', lastIpChange=${_lastSipIpChangeAt!.toIso8601String()}'}',
    );
    return true;
  }
}
