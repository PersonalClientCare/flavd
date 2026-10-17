import "dart:async";
import "dart:convert";
import "dart:io";

import "package:flutter/foundation.dart";
import "package:path/path.dart" as p;

import "package:flavd/models/adb_device.dart";
import "package:flavd/models/avd_device.dart";
import "package:flavd/models/form_factor.dart";

/// Wraps the Android command-line tools (`avdmanager`, `emulator`, `sdkmanager`).
///
/// All methods throw [AvdException] on failure.
class AvdService {
  // Resolved binary paths (null until [detectTools] has been called).
  String? avdManagerPath;
  String? emulatorPath;
  String? sdkManagerPath;
  String? adbPath;

  bool get isAvailable => avdManagerPath != null && emulatorPath != null;

  // ---------------------------------------------------------------------------
  // Tool detection
  // ---------------------------------------------------------------------------

  /// Searches the system for the required command-line tool binaries and stores
  /// their paths.  Returns `true` when at least `avdmanager` and `emulator`
  /// were found.
  Future<bool> detectTools() async {
    avdManagerPath = await _findBinary("avdmanager");
    emulatorPath = await _findBinary("emulator");
    sdkManagerPath = await _findBinary("sdkmanager");
    adbPath = await _findBinary("adb");
    return isAvailable;
  }

  Future<String?> _findBinary(String name) async {
    // 1. Check PATH.
    final which = Platform.isWindows ? "where" : "which";
    final result = await Process.run(which, [name]);
    if (result.exitCode == 0) {
      final out = result.stdout.toString().trim();
      if (out.isNotEmpty) return out.split("\n").first.trim();
    }

    // 2. Check known SDK locations (env var, common roots).
    //    We check all roots and prefer the first one that has system-images
    //    installed (i.e. is "complete"), so the emulator can find its images.
    final roots = <String>[if (_sdkRoot != null) _sdkRoot!, ..._commonSdkRoots];

    // Sort: roots that contain system-images come first.
    final completeRoots = <String>[];
    final incompleteRoots = <String>[];
    for (final root in roots) {
      if (Directory(p.join(root, "system-images")).existsSync()) {
        completeRoots.add(root);
      } else {
        incompleteRoots.add(root);
      }
    }
    final orderedRoots = [...completeRoots, ...incompleteRoots];

    final ext = Platform.isWindows ? ".bat" : "";
    final exeExt = Platform.isWindows ? ".exe" : "";
    for (final root in orderedRoots) {
      final candidates = [
        p.join(root, "cmdline-tools", "latest", "bin", "$name$ext"),
        p.join(root, "cmdline-tools", "bin", "$name$ext"),
        p.join(root, "tools", "bin", "$name$ext"),
        p.join(root, "emulator", "$name$exeExt"),
        p.join(root, "platform-tools", "$name$exeExt"),
      ];
      for (final c in candidates) {
        if (File(c).existsSync()) return c;
      }
    }

    return null;
  }

  // ---------------------------------------------------------------------------
  // List devices
  // ---------------------------------------------------------------------------

  /// Returns all AVDs registered on this machine.
  Future<List<AvdDevice>> listAvds() async {
    _requireAvdManager();
    final result = await Process.run(avdManagerPath!, ["list", "avd", "-c"]);
    // "-c" (compact) prints one name per line — we also run the verbose form
    // for details.
    final detailResult = await Process.run(avdManagerPath!, ["list", "avd"]);
    if (detailResult.exitCode != 0) {
      throw AvdException("avdmanager list avd failed: ${detailResult.stderr}");
    }

    final names = result.exitCode == 0
        ? result.stdout
              .toString()
              .split("\n")
              .map((l) => l.trim())
              .where((l) => l.isNotEmpty)
              .toSet()
        : <String>{};

    final devices = _parseAvdListOutput(detailResult.stdout.toString());

    // Merge with compact list to ensure we don't miss any.
    for (final name in names) {
      if (!devices.any((d) => d.name == name)) {
        devices.add(AvdDevice(name: name));
      }
    }

    // Mark running devices.
    final running = await _runningEmulatorNames();
    return devices
        .map((d) => d.copyWith(isRunning: running.contains(d.name)))
        .toList();
  }

  // ---------------------------------------------------------------------------
  // Start / stop
  // ---------------------------------------------------------------------------

  /// Launches the AVD with [name] in a detached emulator process.
  Future<void> startAvd(String name, {bool coldBoot = false}) async {
    debugPrint("[startAvd] called with name=$name, coldBoot=$coldBoot");
    _requireEmulator();
    debugPrint("[startAvd] emulatorPath=$emulatorPath");
    final env = _sdkEnv;
    final workDir = p.dirname(emulatorPath!);
    debugPrint("[startAvd] ANDROID_SDK_ROOT=${env['ANDROID_SDK_ROOT']}");
    debugPrint("[startAvd] workDir=$workDir");

    try {
      if (Platform.isWindows) {
        final sdkRoot = env["ANDROID_SDK_ROOT"] ?? "";
        final escaped = emulatorPath!.replaceAll("'", "''");
        final coldBootArg = coldBoot ? ",'-no-snapshot-load'" : "";
        final psCommand =
            "\$env:ANDROID_SDK_ROOT='$sdkRoot'; "
            "\$env:ANDROID_HOME='$sdkRoot'; "
            "Start-Process -FilePath '$escaped' "
            "-ArgumentList '-avd','$name','-dns-server','8.8.8.8'$coldBootArg "
            "-WorkingDirectory '$workDir' "
            "-WindowStyle Hidden";
        debugPrint("[startAvd] psCommand=$psCommand");
        // Use Process.run so PowerShell actually finishes executing
        // Start-Process before we return.  Start-Process itself spawns the
        // emulator as an independent process, so it won't block.
        final result = await Process.run(
          "powershell",
          ["-NoProfile", "-Command", psCommand],
          environment: env,
          workingDirectory: workDir,
        );
        debugPrint("[startAvd] PowerShell exited with code ${result.exitCode}");
        if (result.exitCode != 0) {
          debugPrint("[startAvd] stderr: ${result.stderr}");
          throw AvdException(
            "Failed to launch emulator: ${result.stderr.toString().trim()}",
          );
        }
      } else {
        final args = ["-avd", name, "-dns-server", "8.8.8.8"];
        if (coldBoot) args.add("-no-snapshot-load");
        final process = await Process.start(
          emulatorPath!,
          args,
          environment: env,
          workingDirectory: workDir,
        );
        debugPrint("[startAvd] Process.start returned (non-Windows)");

        // Collect stderr for a few seconds so we can detect early failures
        // (e.g. missing system image, GPU problems).  We intentionally do NOT
        // await the full process – the emulator is long-running.
        final stderrBuf = StringBuffer();
        final stderrSub = process.stderr
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen((line) {
              debugPrint("[emulator stderr] $line");
              stderrBuf.writeln(line);
            });

        // Also drain stdout so the pipe buffer never fills up.
        final stdoutSub = process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen((line) {
              debugPrint("[emulator stdout] $line");
            });

        // Wait a short window and check if the process already exited
        // (which means something went wrong immediately).
        final earlyExit = await Future.any<int?>([
          process.exitCode.then<int?>((c) => c),
          Future<int?>.delayed(const Duration(seconds: 4), () => null),
        ]);

        if (earlyExit != null && earlyExit != 0) {
          await stderrSub.cancel();
          await stdoutSub.cancel();
          final msg = stderrBuf.toString().trim();
          throw AvdException(
            "Emulator exited immediately (code $earlyExit)."
            "${msg.isNotEmpty ? '\n$msg' : ''}",
          );
        }

        // The emulator is still running – detach the listeners so the
        // process keeps going in the background.
        unawaited(stderrSub.cancel());
        unawaited(stdoutSub.cancel());
      }
    } catch (e, st) {
      debugPrint("[startAvd] ERROR: $e");
      debugPrint("[startAvd] STACK: $st");
      rethrow;
    }
  }

  /// Sends a kill signal to the running emulator for [name].
  Future<void> stopAvd(String name) async {
    if (adbPath == null) {
      throw const AvdException("adb not found – cannot stop emulator.");
    }
    final port = await _portForEmulator(name);
    if (port == null) {
      throw AvdException('No running emulator found for "$name".');
    }
    await _runChecked(adbPath!, ["-s", "emulator-$port", "emu", "kill"]);
  }

  // ---------------------------------------------------------------------------
  // Delete
  // ---------------------------------------------------------------------------

  /// Permanently deletes the AVD with [name].
  Future<void> deleteAvd(String name) async {
    _requireAvdManager();
    await _runChecked(avdManagerPath!, ["delete", "avd", "-n", name]);
  }

  // ---------------------------------------------------------------------------
  // Create
  // ---------------------------------------------------------------------------

  /// Creates a new AVD.
  ///
  /// If the system image for [apiLevel] with [tag]/[abi] is not installed, this
  /// method will install it first via sdkmanager (writes progress to
  /// [onLog]).
  Future<void> createAvd({
    required String name,
    required int apiLevel,
    required FormFactor formFactor,
    int? customWidth,
    int? customHeight,
    int? customDensity,
    String tag = "google_apis",
    String abi = "x86_64",
    void Function(String line)? onLog,
  }) async {
    _requireAvdManager();

    final pkg = "system-images;android-$apiLevel;$tag;$abi";

    // 1. Ensure the system image is installed.
    if (!await isSystemImageInstalled(apiLevel, tag, abi)) {
      onLog?.call('System image "$pkg" not found – installing…');
      await installSystemImage(
        apiLevel: apiLevel,
        tag: tag,
        abi: abi,
        onLog: onLog,
      );
    }

    // 2. Create the AVD.
    onLog?.call('Creating AVD "$name"…');
    final createResult = await _runWithInput(
      avdManagerPath!,
      ["create", "avd", "--name", name, "--package", pkg, "--force"],
      input:
          "\n", // Accept default when prompted "Do you want to create a custom profile?"
    );
    if (createResult.exitCode != 0) {
      throw AvdException("Failed to create AVD: ${createResult.stderr}");
    }

    // 3. Apply form-factor overrides to config.ini.
    final width = formFactor.isCustom
        ? (customWidth ?? formFactor.width)
        : formFactor.width;
    final height = formFactor.isCustom
        ? (customHeight ?? formFactor.height)
        : formFactor.height;
    final density = formFactor.isCustom
        ? (customDensity ?? formFactor.density)
        : formFactor.density;

    await _applyFormFactor(name, width, height, density, onLog);
    onLog?.call('Done – AVD "$name" created successfully.');
  }

  // ---------------------------------------------------------------------------
  // System-image helpers
  // ---------------------------------------------------------------------------

  /// Returns `true` when the system image package is installed.
  Future<bool> isSystemImageInstalled(
    int apiLevel,
    String tag,
    String abi,
  ) async {
    if (sdkManagerPath == null) return false;
    final result = await Process.run(sdkManagerPath!, [
      "--list_installed",
      "--verbose",
    ]);
    if (result.exitCode != 0) return false;
    final pkg = "system-images;android-$apiLevel;$tag;$abi";
    return result.stdout.toString().contains(pkg);
  }

  /// Downloads and installs the requested system image.
  Future<void> installSystemImage({
    required int apiLevel,
    String tag = "google_apis",
    String abi = "x86_64",
    void Function(String line)? onLog,
  }) async {
    if (sdkManagerPath == null) {
      throw const AvdException(
        "sdkmanager not found – cannot install system image.",
      );
    }
    final pkg = "system-images;android-$apiLevel;$tag;$abi";
    onLog?.call("Installing $pkg …");

    // Accept all licenses first.
    await _runWithInput(sdkManagerPath!, ["--licenses"], input: "y\n" * 20);

    final result = await _runStreamed(
      sdkManagerPath!,
      [pkg],
      onLine: onLog,
      env: _sdkEnv,
    );
    if (result != 0) {
      throw AvdException("sdkmanager failed to install $pkg.");
    }
  }

  // ---------------------------------------------------------------------------
  // Private helpers
  // ---------------------------------------------------------------------------

  void _requireAvdManager() {
    if (avdManagerPath == null) {
      throw const AvdException(
        "avdmanager not found. Please install the Android SDK command-line tools.",
      );
    }
  }

  void _requireEmulator() {
    if (emulatorPath == null) {
      throw const AvdException("emulator not found.");
    }
  }

  String? get _sdkRoot =>
      Platform.environment["ANDROID_HOME"] ??
      Platform.environment["ANDROID_SDK_ROOT"];

  /// Derives the SDK root from the emulator binary path.
  /// `<sdk>/emulator/emulator.exe` → `<sdk>`.
  String? get _sdkRootFromEmulator {
    if (emulatorPath == null) return null;
    // Go up from <sdk>/emulator/emulator[.exe] to <sdk>.
    return p.dirname(p.dirname(emulatorPath!));
  }

  /// Returns the best SDK root by checking which candidate actually contains
  /// a `system-images` directory (i.e. is "complete").  Falls back to the
  /// first available candidate.
  String get _resolvedSdkRoot {
    final candidates = <String>[
      if (_sdkRoot != null) _sdkRoot!,
      if (_sdkRootFromEmulator != null) _sdkRootFromEmulator!,
      ..._commonSdkRoots,
    ];

    // Prefer the first candidate that has system images installed.
    for (final root in candidates) {
      if (Directory(p.join(root, "system-images")).existsSync()) {
        return root;
      }
    }

    // None have system images; fall back to first available.
    return candidates.first;
  }

  /// Well-known SDK locations that Android Studio or manual installs use.
  List<String> get _commonSdkRoots {
    final home =
        Platform.environment["HOME"] ??
        Platform.environment["USERPROFILE"] ??
        ".";
    final roots = <String>[];
    if (Platform.isWindows) {
      roots.add(p.join(home, "Android", "android-sdk"));
      final localAppData = Platform.environment["LOCALAPPDATA"];
      if (localAppData != null) {
        roots.add(p.join(localAppData, "Android", "Sdk"));
      }
      roots.add(p.join(home, "AppData", "Local", "Android", "Sdk"));
    } else if (Platform.isMacOS) {
      roots.add(p.join(home, "Library", "Android", "sdk"));
    } else {
      roots.add(p.join(home, "Android", "Sdk"));
    }
    return roots;
  }

  Map<String, String> get _sdkEnv {
    final env = Map<String, String>.from(Platform.environment);
    final root = _resolvedSdkRoot;
    env["ANDROID_HOME"] = root;
    env["ANDROID_SDK_ROOT"] = root;
    return env;
  }

  Future<ProcessResult> _runChecked(String exe, List<String> args) async {
    final result = await Process.run(exe, args, environment: _sdkEnv);
    if (result.exitCode != 0) {
      throw AvdException('$exe ${args.join(' ')} failed:\n${result.stderr}');
    }
    return result;
  }

  Future<ProcessResult> _runWithInput(
    String exe,
    List<String> args, {
    required String input,
  }) async {
    final process = await Process.start(exe, args, environment: _sdkEnv);
    process.stdin.write(input);
    await process.stdin.close();
    final stdout = await process.stdout
        .transform(systemEncoding.decoder)
        .join();
    final stderr = await process.stderr
        .transform(systemEncoding.decoder)
        .join();
    final code = await process.exitCode;
    return ProcessResult(process.pid, code, stdout, stderr);
  }

  /// Runs [exe] with [args] and streams each output line to [onLine].
  /// Returns exit code.
  Future<int> _runStreamed(
    String exe,
    List<String> args, {
    void Function(String line)? onLine,
    Map<String, String>? env,
  }) async {
    final process = await Process.start(exe, args, environment: env);
    await process.stdin.close();

    final stdoutSub = process.stdout
        .transform(systemEncoding.decoder)
        .transform(const LineSplitter())
        .listen(onLine ?? (_) {});
    final stderrSub = process.stderr
        .transform(systemEncoding.decoder)
        .transform(const LineSplitter())
        .listen(onLine ?? (_) {});

    final code = await process.exitCode;
    await stdoutSub.cancel();
    await stderrSub.cancel();
    return code;
  }

  /// Writes form-factor settings into the AVD's config.ini.
  Future<void> _applyFormFactor(
    String avdName,
    int width,
    int height,
    int density,
    void Function(String)? onLog,
  ) async {
    final home =
        Platform.environment["HOME"] ??
        Platform.environment["USERPROFILE"] ??
        ".";
    final configPath = p.join(
      home,
      ".android",
      "avd",
      "$avdName.avd",
      "config.ini",
    );
    final file = File(configPath);
    if (!file.existsSync()) {
      onLog?.call(
        "Warning: config.ini not found at $configPath – skipping form-factor override.",
      );
      return;
    }

    var contents = file.readAsStringSync();

    void setKey(String key, String value) {
      final pattern = RegExp("^$key=.*", multiLine: true);
      if (pattern.hasMatch(contents)) {
        contents = contents.replaceAll(pattern, "$key=$value");
      } else {
        contents += "\n$key=$value\n";
      }
    }

    setKey("hw.lcd.width", "$width");
    setKey("hw.lcd.height", "$height");
    setKey("hw.lcd.density", "$density");
    setKey("skin.name", "${width}x$height");

    file.writeAsStringSync(contents);
    onLog?.call("Applied form-factor: ${width}x$height @ ${density}dpi");
  }

  /// Returns the path to the AVD's config.ini file, or null if not found.
  String? _configPathForAvd(String avdName) {
    final home =
        Platform.environment["HOME"] ??
        Platform.environment["USERPROFILE"] ??
        ".";
    final configPath = p.join(
      home,
      ".android",
      "avd",
      "$avdName.avd",
      "config.ini",
    );
    final file = File(configPath);
    return file.existsSync() ? configPath : null;
  }

  /// Reads the current camera configuration for the given AVD.
  ///
  /// Returns a map with keys `back` and `front`, each containing the
  /// current camera mode (e.g. "emulated", "webcam0", "none").
  /// Defaults to "emulated" if the key is not found in config.ini.
  Map<String, String> readCameraConfig(String avdName) {
    final configPath = _configPathForAvd(avdName);
    if (configPath == null) {
      return {"back": "emulated", "front": "emulated"};
    }

    final contents = File(configPath).readAsStringSync();

    String extractValue(String key) {
      final pattern = RegExp("^$key=(.*)");
      for (final line in contents.split("\n")) {
        final match = pattern.firstMatch(line.trim());
        if (match != null) return match.group(1)!.trim();
      }
      return "emulated";
    }

    return {
      "back": extractValue("hw.camera.back"),
      "front": extractValue("hw.camera.front"),
    };
  }

  /// Updates the camera configuration for the given AVD.
  ///
  /// [backCamera] and [frontCamera] should be one of:
  /// "emulated", "webcam0", "webcam1", …, or "none".
  Future<void> updateCameraConfig(
    String avdName, {
    required String backCamera,
    required String frontCamera,
  }) async {
    final configPath = _configPathForAvd(avdName);
    if (configPath == null) {
      throw AvdException("config.ini not found for AVD \"$avdName\".");
    }

    final file = File(configPath);
    var contents = file.readAsStringSync();

    void setKey(String key, String value) {
      final pattern = RegExp("^$key=.*", multiLine: true);
      if (pattern.hasMatch(contents)) {
        contents = contents.replaceAll(pattern, "$key=$value");
      } else {
        contents += "\n$key=$value\n";
      }
    }

    setKey("hw.camera.back", backCamera);
    setKey("hw.camera.front", frontCamera);

    file.writeAsStringSync(contents);
  }

  /// Lists webcam devices detected by the emulator.
  ///
  /// Returns a list of device identifiers such as `["webcam0", "webcam1"]`.
  Future<List<String>> listWebcams() async {
    if (emulatorPath == null) return [];

    try {
      final result = await Process.run(emulatorPath!, [
        "-webcam-list",
      ], environment: _sdkEnv);
      final output = result.stdout as String;
      final webcams = <String>[];
      final pattern = RegExp(r"^(webcam\d+)", multiLine: true);
      for (final match in pattern.allMatches(output)) {
        webcams.add(match.group(1)!);
      }
      return webcams;
    } catch (_) {
      return [];
    }
  }

  // ---------------------------------------------------------------------------
  // Parsing avdmanager list avd output
  // ---------------------------------------------------------------------------

  @visibleForTesting
  List<AvdDevice> parseAvdListOutput(String output) =>
      _parseAvdListOutput(output);

  List<AvdDevice> _parseAvdListOutput(String output) {
    final devices = <AvdDevice>[];

    // Each device block starts with "    Name:" and ends at "----..." or EOF.
    final blocks = output.split(RegExp(r"-{2,}"));
    for (final block in blocks) {
      final name = _extractField(block, "Name");
      if (name == null) continue;
      devices.add(
        AvdDevice(
          name: name,
          device: _extractField(block, "Device"),
          path: _extractField(block, "Path"),
          target: _extractField(block, "Target"),
          basedOn: _extractBasedOn(block),
          tagAbi: _extractTagAbi(block),
          sdcard: _extractField(block, "Sdcard"),
        ),
      );
    }
    return devices;
  }

  String? _extractField(String block, String key) {
    final match = RegExp(
      "^\\s*$key:\\s*(.+)",
      multiLine: true,
    ).firstMatch(block);
    return match?.group(1)?.trim();
  }

  String? _extractBasedOn(String block) {
    final match = RegExp(
      r"Based on:\s*([^T]+)",
      multiLine: true,
    ).firstMatch(block);
    return match?.group(1)?.trim();
  }

  String? _extractTagAbi(String block) {
    final match = RegExp(
      r"Tag/ABI:\s*(\S+)",
      multiLine: true,
    ).firstMatch(block);
    return match?.group(1)?.trim();
  }

  // ---------------------------------------------------------------------------
  // Wireless ADB – list / pair / connect / disconnect
  // ---------------------------------------------------------------------------

  /// Returns all physical (non-emulator) devices currently visible to ADB.
  Future<List<AdbDevice>> listAdbDevices() async {
    if (adbPath == null) return [];
    final result = await Process.run(adbPath!, ["devices", "-l"]);
    if (result.exitCode != 0) return [];
    return parseAdbDevicesOutput(result.stdout.toString());
  }

  /// Parses the output of `adb devices -l` and returns only non-emulator
  /// devices (i.e. physical phones – both USB and wireless).
  @visibleForTesting
  List<AdbDevice> parseAdbDevicesOutput(String output) {
    final devices = <AdbDevice>[];
    for (final line in output.split("\n")) {
      final trimmed = line.trim();
      if (trimmed.isEmpty || trimmed.startsWith("List of devices")) continue;

      // Each device line looks like:
      //   192.168.1.42:5555  device product:oriole model:Pixel_6 transport_id:3
      //   RZCW30XXXXX        device product:oriole model:Pixel_6 transport_id:1
      //   emulator-5554      device product:sdk_gphone …
      final match = RegExp(
        r"^(\S+)\s+(device|offline|unauthorized|recovery|unknown)\b(.*)$",
      ).firstMatch(trimmed);
      if (match == null) continue;

      final serial = match.group(1)!;

      // Skip emulators – they are managed via the AVD list.
      if (serial.startsWith("emulator-")) continue;

      final stateStr = match.group(2)!;
      final rest = match.group(3) ?? "";

      String? extract(String key) {
        final m = RegExp("$key:(\\S+)").firstMatch(rest);
        return m?.group(1);
      }

      devices.add(
        AdbDevice(
          serial: serial,
          state: AdbDeviceState.fromString(stateStr),
          model: extract("model"),
          product: extract("product"),
          transportId: extract("transport_id"),
        ),
      );
    }
    return devices;
  }

  /// Pairs with a device using Android 11+ wireless debugging.
  ///
  /// [host] is the IP address, [port] is the pairing port shown on the phone,
  /// and [code] is the 6-digit pairing code.  Returns the raw ADB output.
  Future<String> pairDevice({
    required String host,
    required int port,
    required String code,
  }) async {
    if (adbPath == null) {
      throw const AvdException("adb not found – cannot pair device.");
    }
    final process = await Process.start(adbPath!, [
      "pair",
      "$host:$port",
    ], environment: _sdkEnv);

    // ADB prompts "Enter pairing code: " on stdout – write the code to stdin.
    process.stdin.writeln(code);
    await process.stdin.close();

    final stdout = await process.stdout.transform(utf8.decoder).join();
    final stderr = await process.stderr.transform(utf8.decoder).join();
    final exitCode = await process.exitCode;

    final output = "$stdout\n$stderr".trim();

    if (exitCode != 0 || output.toLowerCase().contains("failed")) {
      throw AvdException(
        "Pairing failed: ${output.isNotEmpty ? output : 'unknown error'}",
      );
    }
    return output;
  }

  /// Connects to a device over TCP/IP wireless ADB.
  ///
  /// [host] is the IP address and [port] is the ADB connect port (typically
  /// the port shown under "Wireless debugging" after pairing, or 5555 for
  /// legacy `adb tcpip` connections).  Returns the raw ADB output.
  Future<String> connectDevice({
    required String host,
    required int port,
  }) async {
    if (adbPath == null) {
      throw const AvdException("adb not found – cannot connect device.");
    }
    final result = await Process.run(adbPath!, [
      "connect",
      "$host:$port",
    ], environment: _sdkEnv);
    final output = "${result.stdout}\n${result.stderr}".trim();

    if (result.exitCode != 0 ||
        output.toLowerCase().contains("failed") ||
        output.toLowerCase().contains("cannot")) {
      throw AvdException(
        "Connection failed: ${output.isNotEmpty ? output : 'unknown error'}",
      );
    }
    return output;
  }

  /// Disconnects a wireless ADB device identified by [serial]
  /// (e.g. "192.168.1.42:5555").
  Future<void> disconnectDevice(String serial) async {
    if (adbPath == null) {
      throw const AvdException("adb not found – cannot disconnect device.");
    }
    await _runChecked(adbPath!, ["disconnect", serial]);
  }

  // ---------------------------------------------------------------------------
  // Running emulator detection
  // ---------------------------------------------------------------------------

  Future<Set<String>> _runningEmulatorNames() async {
    if (adbPath == null) return {};
    final result = await Process.run(adbPath!, ["devices", "-l"]);
    if (result.exitCode != 0) return {};
    final names = <String>{};
    for (final line in result.stdout.toString().split("\n")) {
      final match = RegExp(r"^emulator-(\d+)\s").firstMatch(line);
      if (match == null) continue;
      final port = int.tryParse(match.group(1)!);
      if (port == null) continue;
      final name = await _emulatorNameForPort(port);
      if (name != null) names.add(name);
    }
    return names;
  }

  Future<String?> _emulatorNameForPort(int port) async {
    if (adbPath == null) return null;
    final result = await Process.run(adbPath!, [
      "-s",
      "emulator-$port",
      "emu",
      "avd",
      "name",
    ]);
    if (result.exitCode != 0) return null;
    final lines = result.stdout
        .toString()
        .split("\n")
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty)
        .toList();
    return lines.isNotEmpty ? lines.first : null;
  }

  Future<int?> _portForEmulator(String name) async {
    if (adbPath == null) return null;
    final result = await Process.run(adbPath!, ["devices", "-l"]);
    if (result.exitCode != 0) return null;
    for (final line in result.stdout.toString().split("\n")) {
      final match = RegExp(r"^emulator-(\d+)\s").firstMatch(line);
      if (match == null) continue;
      final port = int.tryParse(match.group(1)!);
      if (port == null) continue;
      final n = await _emulatorNameForPort(port);
      if (n == name) return port;
    }
    return null;
  }
}

// ---------------------------------------------------------------------------
// Exception type
// ---------------------------------------------------------------------------

class AvdException implements Exception {
  const AvdException(this.message);
  final String message;
  @override
  String toString() => "AvdException: $message";
}
