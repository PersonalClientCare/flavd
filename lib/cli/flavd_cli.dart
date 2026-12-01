import "dart:async";
import "dart:convert";
import "dart:io";

import "package:args/args.dart";
import "package:args/command_runner.dart";

import "package:flavd/cli/emulator_manager.dart";
import "package:flavd/cli/mcp_server.dart";
import "package:flavd/cli/version.dart";
import "package:flavd/models/avd_config.dart";
import "package:flavd/services/avd_service.dart";

/// Runs the `flavd` command line and returns the process exit code.
///
/// Results go to stdout (as JSON with `--json`); progress and diagnostics go
/// to stderr so stdout can be piped into other tools.
Future<int> runCli(
  List<String> arguments, {
  EmulatorManager? manager,
  IOSink? out,
  IOSink? err,
}) async {
  final stdoutSink = out ?? stdout;
  final stderrSink = err ?? stderr;
  final runner = _FlavdRunner(stdoutSink, stderrSink, manager);
  try {
    if (arguments.contains("--version")) {
      stdoutSink.writeln(flavdVersion);
      return 0;
    }
    return await runner.run(arguments) ?? 0;
  } on UsageException catch (e) {
    stderrSink
      ..writeln(e.message)
      ..writeln()
      ..writeln(e.usage);
    return 64;
  } on AvdException catch (e) {
    if (runner.json) {
      stdoutSink.writeln(jsonEncode({"error": e.message}));
    } else {
      stderrSink.writeln("Error: ${e.message}");
    }
    return 1;
  }
}

class _FlavdRunner extends CommandRunner<int> {
  _FlavdRunner(this.out, this.err, EmulatorManager? manager)
    : super(
        "flavd",
        "Create, start and manage Android emulators from the command line.",
      ) {
    argParser
      ..addFlag(
        "json",
        negatable: false,
        help: "Print results as JSON on stdout.",
      )
      ..addFlag(
        "verbose",
        abbr: "v",
        negatable: false,
        help: "Print diagnostic output to stderr.",
      )
      ..addFlag("version", negatable: false, help: "Print the version.");
    _manager = manager;
    for (final command in <Command<int>>[
      _ListCommand(),
      _OptionsCommand(),
      _CreateCommand(),
      _EditCommand(),
      _StartCommand(),
      _WaitCommand(),
      _StopCommand(),
      _DeleteCommand(),
      _InstallSdkCommand(),
      _McpCommand(),
    ]) {
      addCommand(command);
    }
  }

  final IOSink out;
  final IOSink err;
  EmulatorManager? _manager;
  bool json = false;
  bool verbose = false;

  EmulatorManager get manager => _manager ??= EmulatorManager(
    AvdService(log: (m) => verbose ? err.writeln(m) : null),
  );

  @override
  String get invocation => "flavd <command> [arguments]";

  @override
  Future<int?> runCommand(ArgResults topLevelResults) {
    json = topLevelResults.flag("json");
    verbose = topLevelResults.flag("verbose");
    return super.runCommand(topLevelResults);
  }
}

/// Base class giving commands access to output helpers.
abstract class _FlavdCommand extends Command<int> {
  _FlavdRunner get flavd => runner! as _FlavdRunner;
  EmulatorManager get manager => flavd.manager;

  /// Prints [result] as JSON, or [human] when `--json` is not set.
  int emit(Object? result, String human) {
    if (flavd.json) {
      flavd.out.writeln(const JsonEncoder.withIndent("  ").convert(result));
    } else if (human.isNotEmpty) {
      flavd.out.writeln(human);
    }
    return 0;
  }

  void progress(String message) => flavd.err.writeln(message);

  String positional(String what) {
    final rest = argResults!.rest;
    if (rest.length != 1) usageException("Expected exactly one $what.");
    return rest.single;
  }

  int? intOption(String name) {
    final raw = argResults!.option(name);
    if (raw == null) return null;
    final value = int.tryParse(raw);
    if (value == null) {
      usageException('--$name must be an integer, got "$raw".');
    }
    return value;
  }

  void addTimeoutOption() => argParser.addOption(
    "timeout",
    help: "Seconds to wait for boot.",
    defaultsTo: "300",
  );

  Duration get timeout => Duration(seconds: intOption("timeout")!);
}

class _ListCommand extends _FlavdCommand {
  @override
  final name = "list";
  @override
  final description = "List AVDs and their running state.";

  @override
  Future<int> run() async {
    final avds = await manager.list();
    if (avds.isEmpty) return emit(avds, "No AVDs found.");
    final lines = [
      for (final avd in avds)
        [
          avd["name"],
          if (avd["serial"] != null)
            "${avd["serial"]} (${avd["booted"] == true ? "booted" : "booting"})"
          else
            "stopped",
          if (avd["basedOn"] != null) avd["basedOn"],
          if (avd["tagAbi"] != null) avd["tagAbi"],
        ].join("\t"),
    ];
    return emit(avds, lines.join("\n"));
  }
}

class _OptionsCommand extends _FlavdCommand {
  @override
  final name = "options";
  @override
  final description = "Show API levels, form factors, tags and ABIs.";

  @override
  Future<int> run() async {
    final options = manager.options();
    final buf = StringBuffer("API levels:\n");
    for (final a in options["apiLevels"]! as List) {
      buf.writeln("  ${a["level"]}\t${a["name"]}");
    }
    buf.writeln("Form factors:");
    for (final f in options["formFactors"]! as List) {
      buf.writeln(
        "  ${f["id"]}\t${f["width"]}x${f["height"]} @ ${f["density"]}dpi",
      );
    }
    buf
      ..writeln("Tags: ${(options["tags"]! as List).join(", ")}")
      ..write(
        "ABIs: ${(options["abis"]! as List).join(", ")} "
        "(default: ${options["defaultAbi"]})",
      );
    return emit(options, buf.toString());
  }
}

class _CreateCommand extends _FlavdCommand {
  _CreateCommand() {
    argParser
      ..addOption("api", help: "Android API level.", defaultsTo: "35")
      ..addOption(
        "form-factor",
        abbr: "f",
        help: "Form factor preset (see `flavd options`). Defaults to phone.",
      )
      ..addOption("width", help: "Custom screen width in px.")
      ..addOption("height", help: "Custom screen height in px.")
      ..addOption("density", help: "Custom screen density in dpi.")
      ..addOption("tag", help: "System image tag.", defaultsTo: "google_apis")
      ..addOption(
        "abi",
        help: "System image ABI.",
        defaultsTo: AvdService.hostAbi,
      )
      ..addFlag(
        "force",
        negatable: false,
        help: "Replace an existing AVD with the same name.",
      );
  }

  @override
  final name = "create";
  @override
  final description =
      "Create an AVD, installing its system image when necessary.";
  @override
  String get invocation => "flavd create <name> [options]";

  @override
  Future<int> run() async {
    final result = await manager.create(
      name: positional("AVD name"),
      apiLevel: intOption("api")!,
      formFactor: argResults!.option("form-factor"),
      width: intOption("width"),
      height: intOption("height"),
      density: intOption("density"),
      tag: argResults!.option("tag")!,
      abi: argResults!.option("abi"),
      overwrite: argResults!.flag("force"),
      onLog: progress,
    );
    return emit(result, "");
  }
}

class _EditCommand extends _FlavdCommand {
  _EditCommand() {
    argParser
      ..addOption("rename", help: "New AVD name.")
      ..addOption(
        "form-factor",
        abbr: "f",
        help: "Form factor preset; sets width, height and density.",
      )
      ..addOption("width", help: "Screen width in px.")
      ..addOption("height", help: "Screen height in px.")
      ..addOption("density", help: "Screen density in dpi.")
      ..addOption("ram", help: "RAM in MB.")
      ..addOption("cores", help: "Number of CPU cores.")
      ..addOption("storage", help: "Data partition size in MB (can only grow).")
      ..addOption("gpu", help: "GPU mode: ${AvdConfig.gpuModes.join(", ")}.")
      ..addFlag("keyboard", help: "Enable or disable the hardware keyboard.")
      ..addFlag("cold-boot", help: "Enable or disable cold boot.")
      ..addOption(
        "front-camera",
        help: "Front camera: ${AvdConfig.frontCameraOptions.join(", ")}.",
      )
      ..addOption(
        "back-camera",
        help: "Back camera: ${AvdConfig.backCameraOptions.join(", ")}.",
      )
      ..addOption(
        "orientation",
        help: "Default orientation: ${AvdConfig.orientations.join(", ")}.",
      );
  }

  @override
  final name = "edit";
  @override
  final description =
      "Show or change an AVD's name, screen and hardware settings.";
  @override
  String get invocation => "flavd edit <name> [options]";

  /// A negatable flag's value, or null when it was not passed.
  bool? _flagIfParsed(String flag) =>
      argResults!.wasParsed(flag) ? argResults!.flag(flag) : null;

  @override
  Future<int> run() async {
    final result = await manager.edit(
      positional("AVD name"),
      rename: argResults!.option("rename"),
      formFactor: argResults!.option("form-factor"),
      width: intOption("width"),
      height: intOption("height"),
      density: intOption("density"),
      ramMb: intOption("ram"),
      cpuCores: intOption("cores"),
      storageMb: intOption("storage"),
      gpuMode: argResults!.option("gpu"),
      hardwareKeyboard: _flagIfParsed("keyboard"),
      coldBoot: _flagIfParsed("cold-boot"),
      frontCamera: argResults!.option("front-camera"),
      backCamera: argResults!.option("back-camera"),
      orientation: argResults!.option("orientation"),
      onLog: progress,
    );
    final settings = {
      for (final entry in (result["config"]! as Map<String, Object?>).entries)
        if (entry.value != null) entry.key: entry.value,
    };
    final keyWidth = settings.keys.fold<int>(
      0,
      (width, key) => key.length > width ? key.length : width,
    );
    final buf = StringBuffer();
    if (result["renamed"] == true) buf.writeln("Renamed to ${result["name"]}.");
    for (final entry in settings.entries) {
      buf.writeln("${"${entry.key}:".padRight(keyWidth + 1)} ${entry.value}");
    }
    return emit(result, buf.toString().trimRight());
  }
}

class _StartCommand extends _FlavdCommand {
  _StartCommand() {
    argParser
      ..addFlag(
        "headless",
        negatable: false,
        help: "Run without a window, audio or boot animation.",
      )
      ..addFlag(
        "cold-boot",
        negatable: false,
        help: "Ignore the quick-boot snapshot.",
      )
      ..addFlag(
        "read-only",
        negatable: false,
        help:
            "Allow several instances of the same AVD (every instance must "
            "use this flag); changes are discarded.",
      )
      ..addFlag(
        "wait",
        defaultsTo: true,
        help: "Wait until Android has finished booting.",
      );
    addTimeoutOption();
  }

  @override
  final name = "start";
  @override
  final description = "Start an AVD and print its adb serial.";
  @override
  String get invocation => "flavd start <name> [options]";

  @override
  Future<int> run() async {
    final result = await manager.start(
      positional("AVD name"),
      headless: argResults!.flag("headless"),
      coldBoot: argResults!.flag("cold-boot"),
      readOnly: argResults!.flag("read-only"),
      wait: argResults!.flag("wait"),
      timeout: timeout,
      onProgress: progress,
    );
    return emit(result, result["serial"]! as String);
  }
}

class _WaitCommand extends _FlavdCommand {
  _WaitCommand() {
    addTimeoutOption();
  }

  @override
  final name = "wait";
  @override
  final description = "Wait until a running emulator has finished booting.";
  @override
  String get invocation => "flavd wait <name|serial> [options]";

  @override
  Future<int> run() async {
    final result = await manager.waitForBoot(
      positional("AVD name or serial"),
      timeout: timeout,
      onProgress: progress,
    );
    return emit(result, result["serial"]! as String);
  }
}

class _StopCommand extends _FlavdCommand {
  @override
  final name = "stop";
  @override
  final description = "Stop a running emulator.";
  @override
  String get invocation => "flavd stop <name|serial>";

  @override
  Future<int> run() async {
    final result = await manager.stop(positional("AVD name or serial"));
    return emit(result, "Stopped ${result["serial"]}.");
  }
}

class _DeleteCommand extends _FlavdCommand {
  @override
  final name = "delete";
  @override
  final description = "Permanently delete an AVD.";
  @override
  String get invocation => "flavd delete <name>";

  @override
  Future<int> run() async {
    final result = await manager.delete(positional("AVD name"));
    return emit(result, 'Deleted "${result["name"]}".');
  }
}

class _InstallSdkCommand extends _FlavdCommand {
  @override
  final name = "install-sdk";
  @override
  final description =
      "Download the Android SDK command-line tools, emulator and "
      "platform-tools.";

  @override
  Future<int> run() async {
    final result = await manager.installSdk(onProgress: progress);
    return emit(result, "Android SDK installed in ${result["sdkRoot"]}.");
  }
}

class _McpCommand extends _FlavdCommand {
  @override
  final name = "mcp";
  @override
  final description =
      "Run a Model Context Protocol server on stdio so agents can manage "
      "emulators.";

  @override
  Future<int> run() async {
    final server = McpServer(manager, log: flavd.err.writeln);
    await server.serve(stdin, flavd.out.writeln);
    return 0;
  }
}
