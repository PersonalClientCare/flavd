import "dart:async";

import "package:flutter/material.dart";
import "package:flutter/services.dart";
import "package:provider/provider.dart";

import "../models/qr_pairing.dart";
import "../providers/device_provider.dart";
import "../services/avd_service.dart";
import "../widgets/qr_painter_widget.dart";

/// Screen for pairing and connecting to a physical Android device over
/// wireless ADB (Android 11+ wireless debugging).
///
/// Pairing offers two modes via a [SegmentedButton]:
///   - **QR Code** (default) – the computer generates random credentials and
///     shows a QR code. The phone scans it, and this screen waits for the
///     phone (via mDNS), then pairs and connects automatically.
///   - **Manual** – type in the IP, pairing port, and 6-digit code. The device
///     connects automatically after pairing.
///
/// A separate "Connect by address" section handles legacy connections
/// (adb tcpip 5555) and reconnecting a previously paired device.
class WirelessAdbScreen extends StatefulWidget {
  const WirelessAdbScreen({super.key});

  @override
  State<WirelessAdbScreen> createState() => _WirelessAdbScreenState();
}

/// The two pairing modes available in the "Pair a device" section.
enum _PairMode { qr, manual }

class _WirelessAdbScreenState extends State<WirelessAdbScreen> {
  // --- Pair mode toggle ---
  _PairMode _pairMode = _PairMode.qr;

  // --- Manual pair form ---
  final _pairFormKey = GlobalKey<FormState>();
  final _pairHostController = TextEditingController();
  final _pairPortController = TextEditingController();
  final _pairCodeController = TextEditingController();
  bool _pairing = false;
  String? _pairStatus;
  String? _pairResult;
  bool _pairSuccess = false;

  // --- QR pair ---
  QrPairingSession? _qrSession;
  bool _qrWaiting = false;
  String? _qrStatus;
  String? _qrResult;
  bool _qrSuccess = false;

  /// Incremented whenever a QR pairing loop should stop being current
  /// (new code requested, switched to manual, or disposed).
  int _qrGeneration = 0;

  // --- Connect form ---
  final _connectFormKey = GlobalKey<FormState>();
  final _connectHostController = TextEditingController();
  final _connectPortController = TextEditingController(text: "5555");
  bool _connecting = false;
  String? _connectResult;
  bool _connectSuccess = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_startQrPairing(context.read<DeviceProvider>()));
    });
  }

  @override
  void dispose() {
    _qrGeneration++;
    _pairHostController.dispose();
    _pairPortController.dispose();
    _pairCodeController.dispose();
    _connectHostController.dispose();
    _connectPortController.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // Manual pair
  // ---------------------------------------------------------------------------

  Future<void> _submitPair(DeviceProvider provider) async {
    if (!_pairFormKey.currentState!.validate()) return;

    setState(() {
      _pairing = true;
      _pairStatus = null;
      _pairResult = null;
    });

    try {
      final result = await provider.pairDevice(
        host: _pairHostController.text.trim(),
        port: int.parse(_pairPortController.text.trim()),
        code: _pairCodeController.text.trim(),
        onProgress: (message) {
          if (mounted) setState(() => _pairStatus = message);
        },
      );
      if (mounted) {
        setState(() {
          _pairResult = result;
          _pairSuccess = true;
        });
      }
    } on AvdException catch (e) {
      if (mounted) {
        setState(() {
          _pairResult = e.message;
          _pairSuccess = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _pairResult = e.toString();
          _pairSuccess = false;
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _pairing = false;
          _pairStatus = null;
        });
      }
    }
  }

  // ---------------------------------------------------------------------------
  // QR pair – generate credentials, wait for the phone to scan, pair and connect
  // ---------------------------------------------------------------------------

  Future<void> _startQrPairing(DeviceProvider provider) async {
    _qrGeneration++;
    final gen = _qrGeneration;
    final session = QrPairingSession.generate();

    setState(() {
      _qrSession = session;
      _qrWaiting = true;
      _qrStatus = null;
      _qrResult = null;
    });

    try {
      final result = await provider.pairDeviceViaQr(
        session: session,
        onProgress: (message) {
          if (mounted && gen == _qrGeneration) {
            setState(() => _qrStatus = message);
          }
        },
        isCancelled: () => !mounted || gen != _qrGeneration,
      );
      if (mounted && gen == _qrGeneration) {
        setState(() {
          _qrResult = result;
          _qrSuccess = true;
        });
      }
    } on OperationCancelledException {
      // Superseded by a newer QR code, switched to manual, or disposed.
    } on AvdException catch (e) {
      if (mounted && gen == _qrGeneration) {
        setState(() {
          _qrResult = e.message;
          _qrSuccess = false;
        });
      }
    } catch (e) {
      if (mounted && gen == _qrGeneration) {
        setState(() {
          _qrResult = e.toString();
          _qrSuccess = false;
        });
      }
    } finally {
      if (mounted && gen == _qrGeneration) {
        setState(() => _qrWaiting = false);
      }
    }
  }

  /// Stops the current QR pairing loop (if any) without starting a new one.
  void _cancelQrPairing() {
    _qrGeneration++;
    if (mounted) setState(() => _qrWaiting = false);
  }

  // ---------------------------------------------------------------------------
  // Connect
  // ---------------------------------------------------------------------------

  Future<void> _submitConnect(DeviceProvider provider) async {
    if (!_connectFormKey.currentState!.validate()) return;

    setState(() {
      _connecting = true;
      _connectResult = null;
    });

    try {
      final result = await provider.connectDevice(
        host: _connectHostController.text.trim(),
        port: int.parse(_connectPortController.text.trim()),
      );
      if (mounted) {
        setState(() {
          _connectResult = result;
          _connectSuccess = true;
        });
      }
    } on AvdException catch (e) {
      if (mounted) {
        setState(() {
          _connectResult = e.message;
          _connectSuccess = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _connectResult = e.toString();
          _connectSuccess = false;
        });
      }
    } finally {
      if (mounted) setState(() => _connecting = false);
    }
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text("Wireless ADB")),
      body: Consumer<DeviceProvider>(
        builder: (context, provider, _) {
          return SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Instructions
                const _InstructionsBanner(),
                const SizedBox(height: 24),

                // ---- Pair a device header ----
                const _SectionHeader(
                  icon: Icons.phonelink_lock,
                  title: "Pair a device",
                ),
                const SizedBox(height: 12),

                // ---- Pairing mode toggle ----
                Center(
                  child: SegmentedButton<_PairMode>(
                    segments: const [
                      ButtonSegment(
                        value: _PairMode.qr,
                        icon: Icon(Icons.qr_code, size: 18),
                        label: Text("QR Code"),
                      ),
                      ButtonSegment(
                        value: _PairMode.manual,
                        icon: Icon(Icons.keyboard, size: 18),
                        label: Text("Manual"),
                      ),
                    ],
                    selected: {_pairMode},
                    onSelectionChanged: (selection) {
                      final mode = selection.first;
                      if (mode == _pairMode) return;
                      setState(() => _pairMode = mode);
                      if (mode == _PairMode.qr) {
                        unawaited(_startQrPairing(provider));
                      } else {
                        _cancelQrPairing();
                      }
                    },
                  ),
                ),
                const SizedBox(height: 16),

                // ---- Pairing content (animated crossfade) ----
                AnimatedCrossFade(
                  duration: const Duration(milliseconds: 250),
                  crossFadeState: _pairMode == _PairMode.qr
                      ? CrossFadeState.showFirst
                      : CrossFadeState.showSecond,
                  firstChild: _buildQrPairSection(context, provider),
                  secondChild: _buildManualPairSection(context, provider),
                ),

                const SizedBox(height: 32),
                const Divider(),
                const SizedBox(height: 24),

                // ---- Connect by address ----
                const _SectionHeader(
                  icon: Icons.wifi,
                  title: "Connect by address",
                ),
                const SizedBox(height: 8),
                Text(
                  "Only needed for legacy connections (adb tcpip 5555) or to "
                  "reconnect a previously paired phone. Use the port shown "
                  "under Wireless debugging.",
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 16),
                _ConnectForm(
                  formKey: _connectFormKey,
                  hostController: _connectHostController,
                  portController: _connectPortController,
                  connecting: _connecting,
                  onSubmit: () => _submitConnect(provider),
                ),
                if (_connectResult != null) ...[
                  const SizedBox(height: 12),
                  _ResultChip(
                    message: _connectResult!,
                    isSuccess: _connectSuccess,
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Manual pair section
  // ---------------------------------------------------------------------------

  Widget _buildManualPairSection(
    BuildContext context,
    DeviceProvider provider,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          "Settings → Developer options → Wireless debugging → Pair device "
          "with pairing code. Enter the IP address, pairing port and 6-digit "
          "code. The device connects automatically after pairing.",
          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 16),
        _PairForm(
          formKey: _pairFormKey,
          hostController: _pairHostController,
          portController: _pairPortController,
          codeController: _pairCodeController,
          pairing: _pairing,
          onSubmit: () => _submitPair(provider),
        ),
        if (_pairing) ...[
          const SizedBox(height: 12),
          _ProgressLine(text: _pairStatus ?? "Pairing…"),
        ],
        if (_pairResult != null) ...[
          const SizedBox(height: 12),
          _ResultChip(message: _pairResult!, isSuccess: _pairSuccess),
        ],
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // QR pair section
  // ---------------------------------------------------------------------------

  Widget _buildQrPairSection(BuildContext context, DeviceProvider provider) {
    final scheme = Theme.of(context).colorScheme;
    final session = _qrSession;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          "On your phone open Settings → Developer options → Wireless "
          "debugging → Pair device with QR code and scan this code. Pairing "
          "and connecting happen automatically.",
          style: Theme.of(
            context,
          ).textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
        ),
        const SizedBox(height: 16),

        // --- QR code display ---
        Center(
          child: session == null
              ? const SizedBox(
                  width: 240,
                  height: 240,
                  child: Center(child: CircularProgressIndicator()),
                )
              : Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: QrPainterWidget(
                    data: session.payload,
                    size: 240,
                    quietZoneModules: 4,
                  ),
                ),
        ),
        const SizedBox(height: 16),

        // --- Waiting status ---
        if (_qrWaiting)
          Center(
            child: _ProgressLine(
              text: _qrStatus ?? "Waiting for your phone to scan…",
            ),
          ),
        if (_qrResult != null) ...[
          const SizedBox(height: 12),
          _ResultChip(message: _qrResult!, isSuccess: _qrSuccess),
        ],
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.centerRight,
          child: OutlinedButton.icon(
            onPressed: () => unawaited(_startQrPairing(provider)),
            icon: const Icon(Icons.refresh),
            label: const Text("New QR code"),
          ),
        ),
      ],
    );
  }
}

// =============================================================================
// Sub-widgets
// =============================================================================

class _InstructionsBanner extends StatelessWidget {
  const _InstructionsBanner();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: scheme.primaryContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.info_outline, color: scheme.onPrimaryContainer),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  "Prerequisites",
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    color: scheme.onPrimaryContainer,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  "1. Developer options and Wireless debugging are enabled on "
                  "your phone (Android 11+).\n"
                  "2. Your phone and this computer are on the same Wi-Fi "
                  "network.\n"
                  "3. For Android 10 and below: connect over USB, run "
                  "'adb tcpip 5555', then use \"Connect by address\" below.",
                  style: TextStyle(
                    color: scheme.onPrimaryContainer,
                    fontSize: 13,
                    height: 1.5,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.icon, required this.title});

  final IconData icon;
  final String title;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 22),
        const SizedBox(width: 8),
        Text(
          title,
          style: Theme.of(
            context,
          ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------

class _ProgressLine extends StatelessWidget {
  const _ProgressLine({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox(
          width: 16,
          height: 16,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
        const SizedBox(width: 10),
        Flexible(
          child: Text(
            text,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------

class _PairForm extends StatelessWidget {
  const _PairForm({
    required this.formKey,
    required this.hostController,
    required this.portController,
    required this.codeController,
    required this.pairing,
    required this.onSubmit,
  });

  final GlobalKey<FormState> formKey;
  final TextEditingController hostController;
  final TextEditingController portController;
  final TextEditingController codeController;
  final bool pairing;
  final VoidCallback onSubmit;

  @override
  Widget build(BuildContext context) {
    return Form(
      key: formKey,
      child: Column(
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 3,
                child: TextFormField(
                  controller: hostController,
                  decoration: const InputDecoration(
                    labelText: "IP Address",
                    hintText: "192.168.1.42",
                    border: OutlineInputBorder(),
                    prefixIcon: Icon(Icons.computer),
                  ),
                  validator: _validateHost,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                flex: 2,
                child: TextFormField(
                  controller: portController,
                  decoration: const InputDecoration(
                    labelText: "Pairing Port",
                    hintText: "37755",
                    border: OutlineInputBorder(),
                    prefixIcon: Icon(Icons.numbers),
                  ),
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  validator: _validatePort,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                flex: 2,
                child: TextFormField(
                  controller: codeController,
                  decoration: const InputDecoration(
                    labelText: "Pairing Code",
                    hintText: "482924",
                    border: OutlineInputBorder(),
                    prefixIcon: Icon(Icons.pin),
                  ),
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  validator: (v) {
                    if (v == null || v.trim().isEmpty) {
                      return "Required";
                    }
                    return null;
                  },
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.icon(
              onPressed: pairing ? null : onSubmit,
              icon: pairing
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.phonelink_lock),
              label: Text(pairing ? "Pairing…" : "Pair"),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------

class _ConnectForm extends StatelessWidget {
  const _ConnectForm({
    required this.formKey,
    required this.hostController,
    required this.portController,
    required this.connecting,
    required this.onSubmit,
  });

  final GlobalKey<FormState> formKey;
  final TextEditingController hostController;
  final TextEditingController portController;
  final bool connecting;
  final VoidCallback onSubmit;

  @override
  Widget build(BuildContext context) {
    return Form(
      key: formKey,
      child: Column(
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 3,
                child: TextFormField(
                  controller: hostController,
                  decoration: const InputDecoration(
                    labelText: "IP Address",
                    hintText: "192.168.1.42",
                    border: OutlineInputBorder(),
                    prefixIcon: Icon(Icons.computer),
                  ),
                  validator: _validateHost,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                flex: 2,
                child: TextFormField(
                  controller: portController,
                  decoration: const InputDecoration(
                    labelText: "Port",
                    hintText: "5555",
                    border: OutlineInputBorder(),
                    prefixIcon: Icon(Icons.numbers),
                  ),
                  keyboardType: TextInputType.number,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  validator: _validatePort,
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.icon(
              onPressed: connecting ? null : onSubmit,
              icon: connecting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.wifi),
              label: Text(connecting ? "Connecting…" : "Connect"),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------

class _ResultChip extends StatelessWidget {
  const _ResultChip({required this.message, required this.isSuccess});

  final String message;
  final bool isSuccess;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final bgColor = isSuccess
        ? scheme.tertiaryContainer
        : scheme.errorContainer;
    final fgColor = isSuccess
        ? scheme.onTertiaryContainer
        : scheme.onErrorContainer;
    final icon = isSuccess ? Icons.check_circle_outline : Icons.error_outline;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          Icon(icon, color: fgColor, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: TextStyle(color: fgColor, fontSize: 13),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Shared validators
// ---------------------------------------------------------------------------

String? _validateHost(String? v) {
  if (v == null || v.trim().isEmpty) return "Required";
  // Basic IPv4 check – also allow hostnames.
  final trimmed = v.trim();
  final ipv4 = RegExp(r"^\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}$");
  final hostname = RegExp(r"^[a-zA-Z0-9._-]+$");
  if (!ipv4.hasMatch(trimmed) && !hostname.hasMatch(trimmed)) {
    return "Enter a valid IP address or hostname";
  }
  return null;
}

String? _validatePort(String? v) {
  if (v == null || v.trim().isEmpty) return "Required";
  final n = int.tryParse(v.trim());
  if (n == null || n < 1 || n > 65535) return "1–65535";
  return null;
}
