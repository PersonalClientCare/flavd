import "dart:async";

import "package:flavd/models/api_level.dart";
import "package:flavd/models/avd_config.dart";
import "package:flavd/models/form_factor.dart";
import "package:flavd/services/avd_service.dart";
import "package:flavd/services/sdk_installer_service.dart";

/// High-level emulator operations shared by the `flavd` CLI and its MCP
/// server.  Every method returns JSON-encodable maps and throws
/// [AvdException] on failure.
///
/// This library (and everything it imports) must stay free of Flutter so it
/// can be compiled into a standalone executable.
class EmulatorManager {
  EmulatorManager(this.service, {SdkInstallerService? sdkInstaller})
    : _sdkInstaller = sdkInstaller ?? SdkInstallerService();

  final AvdService service;
  final SdkInstallerService _sdkInstaller;

  static const tagOptions = [
    "google_apis",
    "google_apis_playstore",
    "default",
    "android-tv",
    "android-wear",
  ];
  static const abiOptions = ["x86_64", "x86", "arm64-v8a", "armeabi-v7a"];

  bool _toolsDetected = false;

  /// Detects the SDK tools once; throws when they are unavailable.
  Future<void> ensureTools() async {
    if (_toolsDetected && service.isAvailable) return;
    _toolsDetected = true;
    if (!await service.detectTools()) {
      throw const AvdException(
        "Android SDK tools (avdmanager/emulator) not found. Set ANDROID_HOME "
        "or run `flavd install-sdk`.",
      );
    }
  }

  /// Downloads the Android SDK command-line tools, emulator and
  /// platform-tools when they are missing.
  Future<Map<String, Object?>> installSdk({
    void Function(String message)? onProgress,
  }) async {
    await _sdkInstaller.installSdk((msg, progress) {
      // Raw sdkmanager output lines arrive with a negative progress.
      onProgress?.call(
        progress < 0 ? msg : "[${(progress * 100).round()}%] $msg",
      );
    });
    _toolsDetected = false;
    await ensureTools();
    return {"sdkRoot": _sdkInstaller.sdkRoot, "installed": true};
  }

  /// Lists all AVDs, including whether running ones have finished booting.
  Future<List<Map<String, Object?>>> list() async {
    await ensureTools();
    final devices = await service.listAvds();
    return [
      for (final d in devices)
        {
          ...d.toJson(),
          "booted":
              d.serial != null && await service.isBootCompleted(d.serial!),
        },
    ];
  }

  /// The values accepted by [create].
  Map<String, Object?> options() => {
    "apiLevels": [
      for (final a in ApiLevel.supported) {"level": a.level, "name": a.name},
    ],
    "formFactors": [for (final f in FormFactor.presets) f.toJson()],
    "tags": tagOptions,
    "abis": abiOptions,
    "defaultAbi": AvdService.hostAbi,
  };

  /// Creates an AVD, installing the system image first when needed.
  ///
  /// [formFactor] is a preset slug (see [options]).  Passing any of
  /// [width]/[height]/[density] without a form factor selects "custom".
  Future<Map<String, Object?>> create({
    required String name,
    int apiLevel = 35,
    String? formFactor,
    int? width,
    int? height,
    int? density,
    String tag = "google_apis",
    String? abi,
    bool overwrite = false,
    void Function(String line)? onLog,
  }) async {
    if (!RegExp(r"^[A-Za-z0-9._-]+$").hasMatch(name)) {
      throw AvdException(
        'Invalid AVD name "$name": use letters, digits, ".", "_" or "-".',
      );
    }
    final custom = width != null || height != null || density != null;
    final preset = FormFactor.fromSlug(
      formFactor ?? (custom ? "custom" : "phone"),
    );
    if (preset == null) {
      throw AvdException(
        'Unknown form factor "$formFactor". Valid values: '
        "${FormFactor.presets.map((f) => f.slug).join(', ')}.",
      );
    }
    await ensureTools();
    final resolvedAbi = abi ?? AvdService.hostAbi;
    await service.createAvd(
      name: name,
      apiLevel: apiLevel,
      formFactor: preset,
      customWidth: width,
      customHeight: height,
      customDensity: density,
      tag: tag,
      abi: resolvedAbi,
      overwrite: overwrite,
      onLog: onLog,
    );
    return {
      "name": name,
      "apiLevel": apiLevel,
      "formFactor": preset.slug,
      "tag": tag,
      "abi": resolvedAbi,
      "created": true,
    };
  }

  /// Shows (no changes given) or edits AVD [name].  Unset arguments keep their
  /// value.  The AVD must be stopped, and its storage can only grow.
  ///
  /// [formFactor] is a preset slug (see [options]); it sets width, height and
  /// density unless those are passed explicitly.  "custom" takes only the
  /// explicit values.
  Future<Map<String, Object?>> edit(
    String name, {
    String? rename,
    String? formFactor,
    int? width,
    int? height,
    int? density,
    int? ramMb,
    int? cpuCores,
    int? storageMb,
    String? gpuMode,
    bool? hardwareKeyboard,
    bool? coldBoot,
    String? frontCamera,
    String? backCamera,
    String? orientation,
    void Function(String line)? onLog,
  }) async {
    FormFactor? preset;
    if (formFactor != null) {
      preset = FormFactor.fromSlug(formFactor);
      if (preset == null) {
        throw AvdException(
          'Unknown form factor "$formFactor". Valid values: '
          "${FormFactor.presets.map((f) => f.slug).join(', ')}.",
        );
      }
      if (preset.isCustom &&
          width == null &&
          height == null &&
          density == null) {
        throw const AvdException(
          '"custom" needs --width, --height and/or --density.',
        );
      }
    }
    if (gpuMode != null && !AvdConfig.gpuModes.contains(gpuMode)) {
      throw AvdException(
        'Unknown GPU mode "$gpuMode". Valid values: '
        "${AvdConfig.gpuModes.join(', ')}.",
      );
    }
    if (frontCamera != null &&
        !AvdConfig.frontCameraOptions.contains(frontCamera)) {
      throw AvdException(
        'Unknown front camera "$frontCamera". Valid values: '
        "${AvdConfig.frontCameraOptions.join(', ')}.",
      );
    }
    if (backCamera != null &&
        !AvdConfig.backCameraOptions.contains(backCamera)) {
      throw AvdException(
        'Unknown back camera "$backCamera". Valid values: '
        "${AvdConfig.backCameraOptions.join(', ')}.",
      );
    }
    if (orientation != null && !AvdConfig.orientations.contains(orientation)) {
      throw AvdException(
        'Unknown orientation "$orientation". Valid values: '
        "${AvdConfig.orientations.join(', ')}.",
      );
    }

    final changed = [
      rename,
      formFactor,
      width,
      height,
      density,
      ramMb,
      cpuCores,
      storageMb,
      gpuMode,
      hardwareKeyboard,
      coldBoot,
      frontCamera,
      backCamera,
      orientation,
    ].any((value) => value != null);

    await ensureTools();
    final current = await service.readAvdConfig(name);
    final source = preset == null || preset.isCustom ? null : preset;
    final renamed = rename != null && rename != name;
    final finalName = rename ?? name;
    var cfg = current;
    if (changed) {
      await service.updateAvd(
        name,
        config: current.copyWith(
          width: width ?? source?.width,
          height: height ?? source?.height,
          density: density ?? source?.density,
          ramMb: ramMb,
          cpuCores: cpuCores,
          storageMb: storageMb,
          gpuMode: gpuMode,
          hardwareKeyboard: hardwareKeyboard,
          coldBoot: coldBoot,
          frontCamera: frontCamera,
          backCamera: backCamera,
          orientation: orientation,
        ),
        newName: renamed ? rename : null,
        onLog: onLog,
      );
      cfg = await service.readAvdConfig(finalName);
    }
    return {
      "name": finalName,
      "renamed": renamed,
      "changed": changed,
      "config": cfg.toJson(),
    };
  }

  /// Starts [name] and, when [wait] is set, blocks until it has booted.
  Future<Map<String, Object?>> start(
    String name, {
    bool headless = true,
    bool coldBoot = false,
    bool readOnly = false,
    bool wait = true,
    Duration timeout = const Duration(minutes: 5),
    void Function(String message)? onProgress,
  }) async {
    await ensureTools();
    final avds = await service.listAvds();
    final avd = avds.where((d) => d.name == name).firstOrNull;
    if (avd == null) {
      throw AvdException(
        'No AVD named "$name". Existing AVDs: '
        "${avds.isEmpty ? '(none)' : avds.map((d) => d.name).join(', ')}.",
      );
    }
    if (avd.isRunning && !readOnly) {
      throw AvdException(
        '"$name" is already running as ${avd.serial}. To run several copies '
        "of one AVD, start every instance (including the first) read-only.",
      );
    }

    onProgress?.call('Starting "$name"${headless ? ' (headless)' : ''}…');
    final serial = await service.startAvd(
      name,
      coldBoot: coldBoot,
      headless: headless,
      readOnly: readOnly,
    );
    if (wait) {
      await service.waitForBoot(
        serial,
        timeout: timeout,
        onProgress: onProgress,
      );
    }
    return {
      "name": name,
      "serial": serial,
      "headless": headless,
      "booted": wait,
      "logFile": service.emulatorLogPath(serial),
    };
  }

  /// Waits for the emulator identified by [target] (AVD name or serial).
  Future<Map<String, Object?>> waitForBoot(
    String target, {
    Duration timeout = const Duration(minutes: 5),
    void Function(String message)? onProgress,
  }) async {
    await ensureTools();
    final serial = await resolveSerial(target);
    await service.waitForBoot(serial, timeout: timeout, onProgress: onProgress);
    return {"serial": serial, "booted": true};
  }

  /// Stops the emulator identified by [target] (AVD name or serial).
  Future<Map<String, Object?>> stop(String target) async {
    await ensureTools();
    final serial = await resolveSerial(target);
    await service.stopEmulator(serial);
    return {"serial": serial, "stopped": true};
  }

  /// Deletes the AVD [name].  Running AVDs must be stopped first.
  Future<Map<String, Object?>> delete(String name) async {
    await ensureTools();
    final running = await service.runningEmulators();
    if (running.containsKey(name)) {
      throw AvdException(
        '"$name" is running as ${running[name]}; stop it before deleting.',
      );
    }
    await service.deleteAvd(name);
    return {"name": name, "deleted": true};
  }

  /// Resolves an AVD name or `emulator-NNNN` serial to a running serial.
  Future<String> resolveSerial(String target) async {
    if (RegExp(r"^emulator-\d+$").hasMatch(target)) return target;
    final serial = (await service.runningEmulators())[target];
    if (serial == null) {
      throw AvdException('No running emulator found for "$target".');
    }
    return serial;
  }
}
