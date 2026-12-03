/// 配对管理器：6 位数字配对码（协议 §4.3）。
///
/// 协议角色划分：配对码由 Relay 生成并推送给接收方
/// （`pair_offer`，10 分钟有效，一次有效），客户端不自己出码。
/// 本文件负责客户端一侧的全部配对逻辑：
/// - 接收方：校验用户输入的码格式、判断码是否过期；
/// - 双方：跟踪一次进行中的配对会话（对方设备、发起时间）；
/// - 配对成功后把对方 deviceId 记为信任设备（SettingsService）。
class PairingManager {
  static const codeLength = 6;
  static const codeValidity = Duration(minutes: 10);

  /// 校验用户输入的码格式：恰好 6 位数字。
  static bool isValidCodeFormat(String code) =>
      RegExp(r'^\d{6}$').hasMatch(code.trim());

  /// 配对码是否已过期（按 Relay 推送 pair_offer 的时间判断）。
  static bool isExpired(DateTime offeredAt, {DateTime? now}) =>
      (now ?? DateTime.now()).difference(offeredAt) > codeValidity;

  /// 码还剩多少有效时间（用于 UI 倒计时显示）。
  static Duration remaining(DateTime offeredAt, {DateTime? now}) {
    final left = codeValidity - (now ?? DateTime.now()).difference(offeredAt);
    return left.isNegative ? Duration.zero : left;
  }
}

/// 一次进行中的配对会话（接收方视角）。
class PairingSession {
  final String fromDeviceId;
  final String fromDeviceName;
  final String code;
  final DateTime offeredAt;

  const PairingSession({
    required this.fromDeviceId,
    required this.fromDeviceName,
    required this.code,
    required this.offeredAt,
  });

  bool get expired => PairingManager.isExpired(offeredAt);

  Duration get remaining => PairingManager.remaining(offeredAt);
}
