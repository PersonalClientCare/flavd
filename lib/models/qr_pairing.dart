import "dart:math";

/// One host-generated QR pairing session.
class QrPairingSession {
  const QrPairingSession({required this.serviceName, required this.password});

  /// Generates random credentials. Uses [Random.secure] unless [random] is
  /// given.
  factory QrPairingSession.generate([Random? random]) {
    final rng = random ?? Random.secure();
    String pick(String alphabet, int length) => String.fromCharCodes(
      List.generate(
        length,
        (_) => alphabet.codeUnitAt(rng.nextInt(alphabet.length)),
      ),
    );

    return QrPairingSession(
      serviceName: "flavd-${pick(_serviceNameChars, 8)}",
      password: pick(_passwordChars, 12),
    );
  }

  static const _serviceNameChars = "abcdefghijklmnopqrstuvwxyz0123456789";
  static const _passwordChars =
      "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";

  /// The mDNS service name the phone advertises (e.g. "flavd-k3m9x2qa").
  final String serviceName;

  /// The pairing password the phone uses to authenticate the pairing.
  final String password;

  /// Payload Android's "Pair device with QR code" scanner expects.
  String get payload => "WIFI:T:ADB;S:$serviceName;P:$password;;";
}
