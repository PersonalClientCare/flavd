import "dart:async";
import "dart:convert";
import "dart:ffi" show Abi;
import "dart:io";

import "package:meta/meta.dart";
import "package:path/path.dart" as p;

import "package:flavd/models/adb_device.dart";
import "package:flavd/models/avd_config.dart";
import "package:flavd/models/avd_device.dart";
import "package:flavd/models/form_factor.dart";
import "package:flavd/models/qr_pairing.dart";

/// Wraps the Android command-line tools (`avdmanager`, `emulator`, `sdkmanager`).
///
/// All methods throw [AvdException] on failure.
class AvdService {
  AvdService({this.log});

  static final _avdNamePattern = RegExp(r"^[A-Za-z0-9._-]+$");

  /// Receives diagnostic messages.  The GUI wires this to `debugPrint`; the
  /// CLI writes to stderr so stdout stays machine-readable.
  final void Function(String message)? log;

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
    final running = await runningEmulators();
    return devices
        .map(
          (d) => d.copyWith(
            isRunning: running.containsKey(d.name),
            serial: running[d.name],
          ),
        )
        .toList();
  }

  // ---------------------------------------------------------------------------
  // Start / stop
  // ---------------------------------------------------------------------------

  /// Launches the AVD with [name] in a detached emulator process and returns
  /// its ADB serial (e.g. `emulator-5554`).
  ///
  /// * [headless] runs the emulator without a window, audio or boot
  ///   animation – suitable for CI machines and agents.
  /// * [readOnly] allows several instances of the same AVD to run at once
  ///   (changes made in the emulator are not persisted).  Every instance,
  ///   including the first, must be started read-only.
  ///
  /// The emulator's output is written to [emulatorLogPath].  The method
  /// returns as soon as the emulator process is up; use [waitForBoot] to wait
  /// until Android has finished booting.
  Future<String> startAvd(
    String name, {
    bool coldBoot = false,
    bool headless = false,
    bool readOnly = false,
  }) async {
    _log(
      "[startAvd] called with name=$name, coldBoot=$coldBoot, "
      "headless=$headless, readOnly=$readOnly",
    );
    _requireEmulator();
    final env = _sdkEnv;
    final workDir = p.dirname(emulatorPath!);
    _log("[startAvd] emulatorPath=$emulatorPath");
    _log("[startAvd] ANDROID_SDK_ROOT=${env['ANDROID_SDK_ROOT']}");

    // Pick the console port ourselves so the serial is known up-front, even
    // when several emulators boot concurrently.
    final port = await _findFreeEmulatorPort();
    final serial = "emulator-$port";
    final args = [
      "-avd",
      name,
      "-port",
      "$port",
      "-dns-server",
      "8.8.8.8",
      if (coldBoot) "-no-snapshot-load",
      if (headless) ...["-no-window", "-no-audio", "-no-boot-anim"],
      if (readOnly) "-read-only",
    ];

    final logPath = emulatorLogPath(serial);
    Directory(p.dirname(logPath)).createSync(recursive: true);
    _log("[startAvd] args=${args.join(' ')} log=$logPath");

    if (Platform.isWindows) {
      String quote(String s) => "'${s.replaceAll("'", "''")}'";
      final psCommand =
          "\$env:ANDROID_SDK_ROOT=${quote(env['ANDROID_SDK_ROOT'] ?? '')}; "
          "\$env:ANDROID_HOME=${quote(env['ANDROID_SDK_ROOT'] ?? '')}; "
          "Start-Process -FilePath ${quote(emulatorPath!)} "
          "-ArgumentList ${args.map(quote).join(',')} "
          "-WorkingDirectory ${quote(workDir)} "
          "-RedirectStandardOutput ${quote(logPath)} "
          "-RedirectStandardError ${quote('$logPath.err')} "
          "-WindowStyle Hidden";
      _log("[startAvd] psCommand=$psCommand");
      // Start-Process spawns the emulator as an independent process, so
      // waiting for PowerShell itself does not block on the emulator.
      final result = await Process.run(
        "powershell",
        ["-NoProfile", "-Command", psCommand],
        environment: env,
        workingDirectory: workDir,
      );
      if (result.exitCode != 0) {
        throw AvdException(
          "Failed to launch emulator: ${result.stderr.toString().trim()}",
        );
      }
    } else {
      // Detach the emulator completely (it must outlive the GUI or the CLI
      // invocation that started it) and send its output to a log file.
      final process = await Process.start(
        "/bin/sh",
        [
          "-c",
          r'exec "$0" "$@" > "$FLAVD_EMULATOR_LOG" 2>&1',
          emulatorPath!,
          ...args,
        ],
        environment: {...env, "FLAVD_EMULATOR_LOG": logPath},
        workingDirectory: workDir,
        mode: ProcessStartMode.detached,
      );
      _log("[startAvd] emulator pid=${process.pid}");

      // Watch a short window for immediate failures (missing system image,
      // AVD already running, GPU problems, …).
      for (var i = 0; i < 8; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        if (!_isPidAlive(process.pid) && !await _isPortInUse(port)) {
          final tail = readEmulatorLogTail(serial);
          throw AvdException(
            "Emulator exited immediately."
            "${tail.isNotEmpty ? '\n$tail' : ''}",
          );
        }
      }
    }
    return serial;
  }

  /// Waits until the emulator with [serial] reports `sys.boot_completed=1`.
  ///
  /// Throws [AvdException] when [timeout] elapses or the emulator dies while
  /// booting.
  Future<void> waitForBoot(
    String serial, {
    Duration timeout = const Duration(minutes: 5),
    void Function(String message)? onProgress,
  }) async {
    if (adbPath == null) {
      throw const AvdException("adb not found – cannot wait for boot.");
    }
    final port = _portFromSerial(serial);
    final deadline = DateTime.now().add(timeout);
    var announcedDevice = false;
    var missingChecks = 0;

    while (DateTime.now().isBefore(deadline)) {
      final serials = await _adbSerials();
      if (serials.contains(serial)) {
        missingChecks = 0;
        if (!announcedDevice) {
          onProgress?.call("$serial is visible to adb, waiting for boot…");
          announcedDevice = true;
        }
        if (await isBootCompleted(serial)) {
          onProgress?.call("$serial finished booting.");
          return;
        }
      } else if (port != null && !await _isPortInUse(port)) {
        // Neither adb nor the console port knows about the emulator.  Allow
        // a few checks of grace before concluding that it has died.
        if (++missingChecks >= 5) {
          final tail = readEmulatorLogTail(serial);
          throw AvdException(
            "Emulator $serial is not running."
            "${tail.isNotEmpty ? '\n$tail' : ''}",
          );
        }
      }
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    throw AvdException(
      "Timed out after ${timeout.inSeconds}s waiting for $serial to boot.",
    );
  }

  /// Whether Android on [serial] has finished booting.
  Future<bool> isBootCompleted(String serial) async {
    if (adbPath == null) return false;
    final result = await Process.run(adbPath!, [
      "-s",
      serial,
      "shell",
      "getprop",
      "sys.boot_completed",
    ]);
    return result.exitCode == 0 && result.stdout.toString().trim() == "1";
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
    await stopEmulator("emulator-$port");
  }

  /// Sends a kill signal to the emulator with ADB [serial].
  Future<void> stopEmulator(String serial) async {
    if (adbPath == null) {
      throw const AvdException("adb not found – cannot stop emulator.");
    }
    await _runChecked(adbPath!, ["-s", serial, "emu", "kill"]);
  }

  /// Where the output of the emulator with [serial] is logged.
  String emulatorLogPath(String serial) =>
      p.join(_homeDir, ".flavd", "logs", "$serial.log");

  /// Returns the last [lines] lines of the emulator log for [serial].
  String readEmulatorLogTail(String serial, {int lines = 20}) {
    final file = File(emulatorLogPath(serial));
    if (!file.existsSync()) return "";
    final all = file
        .readAsLinesSync()
        .where((l) => l.trim().isNotEmpty)
        .toList();
    return all.skip(all.length > lines ? all.length - lines : 0).join("\n");
  }

  /// Returns the first even console port in the emulator range (5554–5682)
  /// whose console and ADB ports are both free.
  Future<int> _findFreeEmulatorPort() async {
    final taken = (await _adbSerials())
        .map(_portFromSerial)
        .whereType<int>()
        .toSet();
    for (var port = 5554; port <= 5682; port += 2) {
      if (taken.contains(port)) continue;
      if (await _isPortInUse(port) || await _isPortInUse(port + 1)) continue;
      return port;
    }
    throw const AvdException("No free emulator port available (5554–5682).");
  }

  Future<bool> _isPortInUse(int port) async {
    try {
      final socket = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        port,
      );
      await socket.close();
      return false;
    } on SocketException {
      return true;
    }
  }

  bool _isPidAlive(int pid) {
    // SIGCONT is harmless for a running process; delivery fails once the
    // process is gone.
    return Process.killPid(pid, ProcessSignal.sigcont);
  }

  int? _portFromSerial(String serial) {
    final match = RegExp(r"^emulator-(\d+)$").firstMatch(serial);
    return match == null ? null : int.tryParse(match.group(1)!);
  }

  /// The ABI matching the host CPU, so system images run without slow
  /// cross-architecture emulation.
  static String get hostAbi {
    final abi = Abi.current();
    return abi == Abi.macosArm64 ||
            abi == Abi.linuxArm64 ||
            abi == Abi.windowsArm64
        ? "arm64-v8a"
        : "x86_64";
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
  // Edit
  // ---------------------------------------------------------------------------

  /// Reads the editable settings of AVD [name] from its config.ini.
  ///
  /// Throws [AvdException] when config.ini does not exist.
  Future<AvdConfig> readAvdConfig(String name) async {
    final file = _configFile(name);
    if (!file.existsSync()) {
      throw AvdException("config.ini not found for \"$name\" at ${file.path}.");
    }
    return AvdConfig.fromIni(parseIni(await file.readAsString()));
  }

  /// Applies [config] to AVD [name] and optionally renames it to [newName].
  ///
  /// Only fields that are set in [config] and differ from the current
  /// config.ini are written. The AVD must not be running, the internal storage
  /// can only grow, and [newName] must be a valid, unused AVD name. All checks
  /// run before anything is written.
  Future<void> updateAvd(
    String name, {
    required AvdConfig config,
    String? newName,
    void Function(String line)? onLog,
  }) async {
    _requireAvdManager();

    final existingNames = (await listAvds()).map((d) => d.name).toSet();
    if (!existingNames.contains(name)) {
      throw AvdException('No AVD named "$name".');
    }
    if ((await runningEmulators()).containsKey(name)) {
      throw AvdException('Stop "$name" before editing it.');
    }
    if (newName != null && newName != name) {
      if (!_avdNamePattern.hasMatch(newName)) {
        throw AvdException(
          'Invalid AVD name "$newName". Use only letters, digits, ".", "_" and "-".',
        );
      }
      if (existingNames.contains(newName)) {
        throw AvdException('An AVD named "$newName" already exists.');
      }
    }

    final configFile = _configFile(name);
    if (!configFile.existsSync()) {
      throw AvdException(
        "config.ini not found for \"$name\" at ${configFile.path}.",
      );
    }
    final text = await configFile.readAsString();
    final ini = parseIni(text);
    final current = AvdConfig.fromIni(ini);

    _requirePositive("Width", config.width);
    _requirePositive("Height", config.height);
    _requirePositive("Density", config.density);
    _requirePositive("RAM", config.ramMb);
    _requirePositive("CPU cores", config.cpuCores);
    _requirePositive("Storage", config.storageMb);

    final targetStorage = config.storageMb;
    final currentStorage = current.storageMb;
    if (targetStorage != null &&
        currentStorage != null &&
        targetStorage < currentStorage) {
      throw AvdException(
        "Internal storage can only be increased (currently $currentStorage MB).",
      );
    }

    final updates = <String, String>{};

    final width = config.width;
    final height = config.height;
    final density = config.density;
    final sizeChanged =
        (width != null && width != current.width) ||
        (height != null && height != current.height);
    if (width != null && width != current.width) {
      updates["hw.lcd.width"] = "$width";
    }
    if (height != null && height != current.height) {
      updates["hw.lcd.height"] = "$height";
    }
    if (density != null && density != current.density) {
      updates["hw.lcd.density"] = "$density";
    }
    final effectiveWidth = width ?? current.width;
    final effectiveHeight = height ?? current.height;
    if (sizeChanged && effectiveWidth != null && effectiveHeight != null) {
      updates["skin.name"] = "${effectiveWidth}x$effectiveHeight";
      // A skin directory would override the new resolution, so disable it.
      if (ini.containsKey("skin.path")) {
        updates["skin.path"] = "_no_skin";
      }
    }

    final ram = config.ramMb;
    if (ram != null && ram != current.ramMb) {
      updates["hw.ramSize"] = "$ram";
    }

    final cores = config.cpuCores;
    if (cores != null && cores != current.cpuCores) {
      updates["hw.cpu.ncore"] = "$cores";
    }

    if (targetStorage != null && targetStorage != currentStorage) {
      updates["disk.dataPartition.size"] = "${targetStorage}M";
    }

    final gpuMode = config.gpuMode;
    if (gpuMode != null && gpuMode != current.gpuMode) {
      updates["hw.gpu.mode"] = gpuMode;
      updates["hw.gpu.enabled"] = "yes";
    }

    final keyboard = config.hardwareKeyboard;
    if (keyboard != null && keyboard != current.hardwareKeyboard) {
      updates["hw.keyboard"] = keyboard ? "yes" : "no";
    }

    final coldBoot = config.coldBoot;
    if (coldBoot != null && coldBoot != current.coldBoot) {
      updates["fastboot.forceColdBoot"] = coldBoot ? "yes" : "no";
      updates["fastboot.forceFastBoot"] = coldBoot ? "no" : "yes";
    }

    final frontCamera = config.frontCamera;
    if (frontCamera != null && frontCamera != current.frontCamera) {
      updates["hw.camera.front"] = frontCamera;
    }

    final backCamera = config.backCamera;
    if (backCamera != null && backCamera != current.backCamera) {
      updates["hw.camera.back"] = backCamera;
    }

    final orientation = config.orientation;
    if (orientation != null && orientation != current.orientation) {
      updates["hw.initialOrientation"] = orientation;
    }

    final updated = updateIni(text, updates);
    if (updated != text) {
      await configFile.writeAsString(updated);
      for (final entry in updates.entries) {
        onLog?.call("Set ${entry.key}=${entry.value}");
      }
    }

    if (newName != null && newName != name) {
      await _runChecked(avdManagerPath!, [
        "move",
        "avd",
        "-n",
        name,
        "-r",
        newName,
      ]);
      onLog?.call('Renamed "$name" to "$newName".');
    }
  }

  // ---------------------------------------------------------------------------
  // Create
  // ---------------------------------------------------------------------------

  /// Creates a new AVD.
  ///
  /// If the system image for [apiLevel] with [tag]/[abi] is not installed, this
  /// method will install it first via sdkmanager (writes progress to
  /// [onLog]).  An existing AVD with the same [name] is replaced unless
  /// [overwrite] is `false`, in which case an [AvdException] is thrown.
  Future<void> createAvd({
    required String name,
    required int apiLevel,
    required FormFactor formFactor,
    int? customWidth,
    int? customHeight,
    int? customDensity,
    String tag = "google_apis",
    String abi = "x86_64",
    bool overwrite = true,
    void Function(String line)? onLog,
  }) async {
    _requireAvdManager();

    if (!overwrite && (await listAvds()).any((d) => d.name == name)) {
      throw AvdException('An AVD named "$name" already exists.');
    }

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
    final file = _configFile(avdName);
    if (!file.existsSync()) {
      onLog?.call(
        "Warning: config.ini not found at ${file.path} – skipping form-factor override.",
      );
      return;
    }

    final contents = file.readAsStringSync();
    final updated = updateIni(contents, {
      "hw.lcd.width": "$width",
      "hw.lcd.height": "$height",
      "hw.lcd.density": "$density",
      "skin.name": "${width}x$height",
    });
    if (updated != contents) file.writeAsStringSync(updated);
    onLog?.call("Applied form-factor: ${width}x$height @ ${density}dpi");
  }

  /// The config.ini of AVD [name].
  File _configFile(String name) => File(p.join(_avdDir(name), "config.ini"));

  /// Directory of AVD [name]. Uses the `path=` entry of `<avdHome>/<name>.ini`
  /// when that directory exists, otherwise `<avdHome>/<name>.avd`.
  String _avdDir(String name) {
    final iniFile = File(p.join(_avdHome, "$name.ini"));
    if (iniFile.existsSync()) {
      final path = parseIni(iniFile.readAsStringSync())["path"];
      if (path != null && path.isNotEmpty && Directory(path).existsSync()) {
        return path;
      }
    }
    return p.join(_avdHome, "$name.avd");
  }

  /// The AVD home directory: `$ANDROID_AVD_HOME`, else
  /// `$ANDROID_USER_HOME/avd`, else `~/.android/avd`.
  String get _avdHome {
    final env = Platform.environment;
    final avdHome = env["ANDROID_AVD_HOME"];
    if (avdHome != null && avdHome.isNotEmpty) return avdHome;
    final userHome = env["ANDROID_USER_HOME"];
    if (userHome != null && userHome.isNotEmpty) return p.join(userHome, "avd");
    return p.join(_homeDir, ".android", "avd");
  }

  void _requirePositive(String label, int? value) {
    if (value != null && value <= 0) {
      throw AvdException("$label must be greater than 0.");
    }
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

  /// Lists services discovered over mDNS by `adb mdns services`.
  ///
  /// Returns an empty list when adb is missing or the command fails.
  Future<List<MdnsService>> listMdnsServices() async {
    if (adbPath == null) return [];
    final result = await Process.run(adbPath!, [
      "mdns",
      "services",
    ], environment: _sdkEnv);
    if (result.exitCode != 0) return [];
    return parseMdnsServicesOutput(result.stdout.toString());
  }

  /// Parses the output of `adb mdns services`.
  ///
  /// Each service line is tab-separated: `name<TAB>type<TAB>host:port`.
  @visibleForTesting
  List<MdnsService> parseMdnsServicesOutput(String output) {
    final services = <MdnsService>[];
    for (final raw in output.split("\n")) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith("List of discovered")) continue;

      var fields = line.split("\t");
      if (fields.length < 3) fields = line.split(RegExp(r"\s+"));
      if (fields.length < 3) continue;

      final name = fields[0].trim();
      // Older adb versions append a trailing "." to the service type.
      var type = fields[1].trim();
      if (type.endsWith(".")) type = type.substring(0, type.length - 1);
      final address = fields[2].trim();

      final colon = address.lastIndexOf(":");
      if (colon <= 0) continue;
      final host = address.substring(0, colon);
      final port = int.tryParse(address.substring(colon + 1));
      if (port == null) continue;

      services.add(MdnsService(name: name, type: type, host: host, port: port));
    }
    return services;
  }

  /// Extracts the auto-connect GUID from `adb pair` output, e.g.
  /// `Successfully paired to 192.168.1.42:41234 [guid=adb-R5CR10-xyz]`.
  @visibleForTesting
  String? parsePairGuid(String output) {
    return RegExp(r"guid=([^\]\s]+)").firstMatch(output)?.group(1);
  }

  /// Pairs with a device using Android 11+ wireless debugging.
  ///
  /// [host] is the IP address, [port] is the pairing port shown on the phone,
  /// and [code] is the 6-digit pairing code.  After a successful pairing the
  /// device is connected automatically (see [_ensureConnected]); returns a
  /// human-readable status message.
  Future<String> pairDevice({
    required String host,
    required int port,
    required String code,
    void Function(String message)? onProgress,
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
    return _ensureConnected(
      host: host,
      pairOutput: output,
      onProgress: onProgress,
    );
  }

  /// Waits for the paired device to show up as connected, falling back to an
  /// mDNS connect service. Never throws for a missing connection: pairing has
  /// already succeeded, so the caller gets a hint instead.
  Future<String> _ensureConnected({
    required String host,
    required String pairOutput,
    void Function(String)? onProgress,
  }) async {
    onProgress?.call("Paired. Waiting for the device to connect…");
    final guid = parsePairGuid(pairOutput);

    // adb auto-connects paired devices via mDNS. Poll `adb devices` rather
    // than calling `adb connect` eagerly, which would create a duplicate.
    for (var attempt = 0; attempt < 10; attempt++) {
      if (attempt > 0) await Future<void>.delayed(const Duration(seconds: 1));
      for (final device in await listAdbDevices()) {
        final matches =
            (guid != null && device.serial.startsWith(guid)) ||
            device.serial.startsWith("$host:");
        if (device.state == AdbDeviceState.device && matches) {
          return "Connected to ${device.displayName} (${device.serial})";
        }
      }
    }

    // Not visible as a device yet: look for an mDNS connect service instead.
    final services = await listMdnsServices();
    MdnsService? connectService;
    for (final s in services) {
      if (s.isConnect && (s.name == guid || s.host == host)) {
        connectService = s;
        break;
      }
    }
    if (connectService != null) {
      final s = connectService;
      onProgress?.call("Connecting to ${s.host}:${s.port}…");
      await connectDevice(host: s.host, port: s.port);
      return "Connected to ${s.host}:${s.port}";
    }

    return "Paired successfully, but the device did not connect automatically. "
        "Use \"Connect by address\" with the port shown under Wireless debugging.";
  }

  /// Waits for a phone to scan [session]'s QR code, pairs, and connects it.
  ///
  /// Polls mDNS for the pairing service advertised under the session's
  /// service name until [timeout] elapses. Throws [OperationCancelledException]
  /// when [isCancelled] reports true.
  Future<String> pairDeviceViaQr({
    required QrPairingSession session,
    void Function(String message)? onProgress,
    bool Function()? isCancelled,
    Duration timeout = const Duration(minutes: 2),
  }) async {
    if (adbPath == null) {
      throw const AvdException("adb not found – cannot pair device.");
    }

    final check = await Process.run(adbPath!, [
      "mdns",
      "check",
    ], environment: _sdkEnv);
    final checkOutput = "${check.stdout}\n${check.stderr}".trim();
    final lower = checkOutput.toLowerCase();
    if (check.exitCode != 0 ||
        lower.contains("error") ||
        lower.contains("unavailable")) {
      throw AvdException(
        "ADB mDNS discovery is unavailable – QR pairing needs it. "
        "Use pairing code instead. ($checkOutput)",
      );
    }

    onProgress?.call("Waiting for the phone to scan the QR code…");
    final stopwatch = Stopwatch()..start();
    while (stopwatch.elapsed < timeout) {
      if (isCancelled?.call() == true) {
        throw const OperationCancelledException();
      }

      // Polls run sequentially: the next one starts only after this completes.
      final services = await listMdnsServices();
      MdnsService? pairingService;
      for (final s in services) {
        if (s.isPairing && s.name == session.serviceName) {
          pairingService = s;
          break;
        }
      }

      if (pairingService != null) {
        final s = pairingService;
        onProgress?.call("Pairing with ${s.host}:${s.port}…");
        if (isCancelled?.call() == true) {
          throw const OperationCancelledException();
        }
        return pairDevice(
          host: s.host,
          port: s.port,
          code: session.password,
          onProgress: onProgress,
        );
      }

      await Future<void>.delayed(const Duration(seconds: 1));
    }
    throw const AvdException(
      "Timed out waiting for the phone to scan the QR code.",
    );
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

  /// Maps the AVD name of every running emulator to its ADB serial.
  ///
  /// When several read-only instances of one AVD run, the lowest port wins.
  Future<Map<String, String>> runningEmulators() async {
    final running = <String, String>{};
    final serials = (await _adbSerials()).toList()..sort();
    for (final serial in serials) {
      final port = _portFromSerial(serial);
      if (port == null) continue;
      final name = await _emulatorNameForPort(port);
      if (name != null) running.putIfAbsent(name, () => serial);
    }
    return running;
  }

  /// Serials of all devices currently known to ADB (any state).
  Future<Set<String>> _adbSerials() async {
    if (adbPath == null) return {};
    final result = await Process.run(adbPath!, ["devices"]);
    if (result.exitCode != 0) return {};
    return {
      for (final line in result.stdout.toString().split("\n"))
        if (RegExp(r"^(\S+)\s+\S+").firstMatch(line.trim()) case final m?
            when !line.startsWith("List of devices"))
          m.group(1)!,
    };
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
    final serial = (await runningEmulators())[name];
    return serial == null ? null : _portFromSerial(serial);
  }

  void _log(String message) => log?.call(message);

  String get _homeDir =>
      Platform.environment["HOME"] ??
      Platform.environment["USERPROFILE"] ??
      ".";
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

/// Thrown when a long-running operation is cancelled by the caller.
class OperationCancelledException implements Exception {
  const OperationCancelledException();
}
