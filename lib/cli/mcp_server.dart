import "dart:async";
import "dart:convert";

import "package:flavd/cli/emulator_manager.dart";
import "package:flavd/cli/version.dart";
import "package:flavd/models/avd_config.dart";
import "package:flavd/models/form_factor.dart";
import "package:flavd/services/avd_service.dart";

/// A Model Context Protocol server exposing flavd's emulator management as
/// tools, speaking newline-delimited JSON-RPC 2.0 over stdio.
///
/// stdout carries protocol messages only – diagnostics go to [log].
class McpServer {
  McpServer(this.manager, {this.log});

  final EmulatorManager manager;
  final void Function(String message)? log;

  static const supportedProtocolVersions = [
    "2025-11-25",
    "2025-06-18",
    "2025-03-26",
    "2024-11-05",
  ];

  /// Reads requests from [input] and writes responses/notifications via
  /// [send] until [input] closes and all in-flight requests have finished.
  Future<void> serve(
    Stream<List<int>> input,
    void Function(String line) send,
  ) async {
    final pending = <Future<void>>{};
    void sendMessage(Map<String, Object?> message) => send(jsonEncode(message));

    await for (final line
        in input.transform(utf8.decoder).transform(const LineSplitter())) {
      if (line.trim().isEmpty) continue;
      final Object? decoded;
      try {
        decoded = jsonDecode(line);
      } on FormatException catch (e) {
        sendMessage(_error(null, -32700, "Parse error: ${e.message}"));
        continue;
      }
      if (decoded is! Map<String, Object?>) {
        sendMessage(_error(null, -32600, "Invalid request"));
        continue;
      }
      // Handle requests concurrently so a long boot does not block `ping`
      // or other tool calls.
      late final Future<void> future;
      future = handle(decoded, notify: sendMessage)
          .then((response) {
            if (response != null) sendMessage(response);
          })
          .whenComplete(() => pending.remove(future));
      pending.add(future);
    }
    await Future.wait(pending.toList());
  }

  /// Handles one JSON-RPC message.  Returns the response for requests and
  /// `null` for notifications and client responses.
  Future<Map<String, Object?>?> handle(
    Map<String, Object?> message, {
    void Function(Map<String, Object?> notification)? notify,
  }) async {
    final method = message["method"];
    final id = message["id"];
    if (method is! String) return null; // A response from the client.
    if (!message.containsKey("id")) return null; // A notification.

    final params = message["params"] is Map<String, Object?>
        ? message["params"]! as Map<String, Object?>
        : const <String, Object?>{};

    switch (method) {
      case "initialize":
        final requested = params["protocolVersion"];
        return _result(id, {
          "protocolVersion": supportedProtocolVersions.contains(requested)
              ? requested
              : supportedProtocolVersions.first,
          "capabilities": {
            "tools": {"listChanged": false},
          },
          "serverInfo": {"name": "flavd", "version": flavdVersion},
          "instructions":
              "Manage Android emulators (AVDs). Typical flow: list_avds → "
              "create_avd (if needed) → start_avd (headless by default, waits "
              "for boot and returns the adb serial) → use the serial with adb "
              "→ stop_avd. Call list_options for valid API levels and form "
              "factors.",
        });
      case "ping":
        return _result(id, const <String, Object?>{});
      case "tools/list":
        return _result(id, {"tools": tools});
      case "tools/call":
        final name = params["name"];
        if (name is! String || !tools.any((t) => t["name"] == name)) {
          return _error(id, -32602, "Unknown tool: $name");
        }
        final args = params["arguments"] is Map<String, Object?>
            ? params["arguments"]! as Map<String, Object?>
            : const <String, Object?>{};
        final meta = params["_meta"];
        final progressToken = meta is Map ? meta["progressToken"] : null;
        var progress = 0;
        void onProgress(String msg) {
          log?.call(msg);
          if (progressToken == null || notify == null) return;
          notify({
            "jsonrpc": "2.0",
            "method": "notifications/progress",
            "params": {
              "progressToken": progressToken,
              "progress": ++progress,
              "message": msg,
            },
          });
        }

        try {
          final output = await _callTool(name, args, onProgress);
          return _result(id, {
            "content": [
              {
                "type": "text",
                "text": const JsonEncoder.withIndent("  ").convert(output),
              },
            ],
            "structuredContent": output,
            "isError": false,
          });
        } on AvdException catch (e) {
          return _toolError(id, e.message);
        } on ArgumentError catch (e) {
          return _toolError(id, "Invalid arguments: ${e.message}");
        } catch (e) {
          return _toolError(id, e.toString());
        }
      default:
        return _error(id, -32601, "Method not found: $method");
    }
  }

  Future<Map<String, Object?>> _callTool(
    String name,
    Map<String, Object?> args,
    void Function(String) onProgress,
  ) async {
    Duration timeout() =>
        Duration(seconds: _int(args, "timeout_seconds") ?? 300);

    switch (name) {
      case "list_avds":
        return {"avds": await manager.list()};
      case "list_options":
        return manager.options();
      case "create_avd":
        final log = <String>[];
        final result = await manager.create(
          name: _string(args, "name", required: true)!,
          apiLevel: _int(args, "api_level") ?? 35,
          formFactor: _string(args, "form_factor"),
          width: _int(args, "width"),
          height: _int(args, "height"),
          density: _int(args, "density"),
          tag: _string(args, "tag") ?? "google_apis",
          abi: _string(args, "abi"),
          overwrite: _bool(args, "overwrite") ?? false,
          onLog: (line) {
            log.add(line);
            onProgress(line);
          },
        );
        // Keep the response small: sdkmanager can print thousands of lines.
        return {
          ...result,
          "log": log.length > 20 ? log.sublist(log.length - 20) : log,
        };
      case "edit_avd":
        final log = <String>[];
        final result = await manager.edit(
          _string(args, "name", required: true)!,
          rename: _string(args, "rename"),
          formFactor: _string(args, "form_factor"),
          width: _int(args, "width"),
          height: _int(args, "height"),
          density: _int(args, "density"),
          ramMb: _int(args, "ram_mb"),
          cpuCores: _int(args, "cpu_cores"),
          storageMb: _int(args, "storage_mb"),
          gpuMode: _string(args, "gpu_mode"),
          hardwareKeyboard: _bool(args, "hardware_keyboard"),
          coldBoot: _bool(args, "cold_boot"),
          frontCamera: _string(args, "front_camera"),
          backCamera: _string(args, "back_camera"),
          orientation: _string(args, "orientation"),
          onLog: (line) {
            log.add(line);
            onProgress(line);
          },
        );
        return {
          ...result,
          "log": log.length > 20 ? log.sublist(log.length - 20) : log,
        };
      case "start_avd":
        return manager.start(
          _string(args, "name", required: true)!,
          headless: _bool(args, "headless") ?? true,
          coldBoot: _bool(args, "cold_boot") ?? false,
          readOnly: _bool(args, "read_only") ?? false,
          wait: _bool(args, "wait_for_boot") ?? true,
          timeout: timeout(),
          onProgress: onProgress,
        );
      case "wait_for_boot":
        return manager.waitForBoot(
          _string(args, "target", required: true)!,
          timeout: timeout(),
          onProgress: onProgress,
        );
      case "stop_avd":
        return manager.stop(_string(args, "target", required: true)!);
      case "delete_avd":
        return manager.delete(_string(args, "name", required: true)!);
      case "install_sdk":
        return manager.installSdk(onProgress: onProgress);
    }
    throw ArgumentError("Unknown tool $name");
  }

  // ---------------------------------------------------------------------------
  // Tool definitions
  // ---------------------------------------------------------------------------

  static const _timeoutProperty = {
    "type": "integer",
    "minimum": 1,
    "description": "Maximum seconds to wait for boot (default 300).",
  };

  static final _formFactorSlugs = [for (final f in FormFactor.presets) f.slug];

  static final tools = <Map<String, Object?>>[
    {
      "name": "list_avds",
      "title": "List emulators",
      "description":
          "List all Android Virtual Devices with their running state, adb "
          "serial and whether they have finished booting.",
      "inputSchema": {"type": "object", "properties": <String, Object?>{}},
      "annotations": {"readOnlyHint": true, "openWorldHint": false},
    },
    {
      "name": "list_options",
      "title": "List creation options",
      "description":
          "List the API levels, form factors, tags and ABIs accepted by "
          "create_avd, plus the ABI matching this machine.",
      "inputSchema": {"type": "object", "properties": <String, Object?>{}},
      "annotations": {"readOnlyHint": true, "openWorldHint": false},
    },
    {
      "name": "create_avd",
      "title": "Create emulator",
      "description":
          "Create a new AVD. Installs the system image via sdkmanager when it "
          "is missing, which can take several minutes. Fails if the name "
          "exists unless overwrite is true.",
      "inputSchema": {
        "type": "object",
        "properties": {
          "name": {
            "type": "string",
            "description": "AVD name (letters, digits, '.', '_', '-').",
          },
          "api_level": {
            "type": "integer",
            "description": "Android API level (default 35).",
          },
          "form_factor": {
            "type": "string",
            "description":
                "Preset id: phone (default), small-phone, tablet, "
                "small-tablet, foldable, tv-1080p, wear-os, custom.",
          },
          "width": {"type": "integer", "description": "Custom width in px."},
          "height": {"type": "integer", "description": "Custom height in px."},
          "density": {
            "type": "integer",
            "description": "Custom density in dpi.",
          },
          "tag": {
            "type": "string",
            "description":
                "System image tag (default google_apis). E.g. "
                "google_apis_playstore, default.",
          },
          "abi": {
            "type": "string",
            "description": "System image ABI (default: matches this machine).",
          },
          "overwrite": {
            "type": "boolean",
            "description": "Replace an existing AVD with the same name.",
          },
        },
        "required": ["name"],
      },
      "annotations": {
        "readOnlyHint": false,
        "destructiveHint": false,
        "openWorldHint": true,
      },
    },
    {
      "name": "edit_avd",
      "title": "Edit emulator",
      "description":
          "Rename an AVD or change its screen size and density, RAM, CPU "
          "cores, storage, GPU mode, keyboard, cameras, orientation and boot "
          "mode. Only the given settings change. With no changes given, returns "
          "the current settings. The AVD must be stopped, and its storage can "
          "only grow. API level and ABI are fixed.",
      "inputSchema": {
        "type": "object",
        "properties": {
          "name": {"type": "string", "description": "AVD name."},
          "rename": {"type": "string", "description": "New AVD name."},
          "form_factor": {
            "type": "string",
            "enum": _formFactorSlugs,
            "description":
                "Preset that sets width, height and density. Explicit "
                "width, height and density take precedence.",
          },
          "width": {"type": "integer", "description": "Screen width in px."},
          "height": {"type": "integer", "description": "Screen height in px."},
          "density": {
            "type": "integer",
            "description": "Screen density in dpi.",
          },
          "ram_mb": {"type": "integer", "description": "RAM in MB."},
          "cpu_cores": {"type": "integer", "description": "CPU core count."},
          "storage_mb": {
            "type": "integer",
            "description": "Data partition size in MB (can only grow).",
          },
          "gpu_mode": {
            "type": "string",
            "enum": AvdConfig.gpuModes,
            "description": "GPU rendering mode.",
          },
          "hardware_keyboard": {
            "type": "boolean",
            "description": "Enable the hardware keyboard.",
          },
          "cold_boot": {
            "type": "boolean",
            "description": "Start without the quick-boot snapshot by default.",
          },
          "front_camera": {
            "type": "string",
            "enum": AvdConfig.frontCameraOptions,
            "description": "Front camera source.",
          },
          "back_camera": {
            "type": "string",
            "enum": AvdConfig.backCameraOptions,
            "description": "Back camera source.",
          },
          "orientation": {
            "type": "string",
            "enum": AvdConfig.orientations,
            "description": "Default orientation.",
          },
        },
        "required": ["name"],
      },
      "annotations": {
        "readOnlyHint": false,
        "destructiveHint": false,
        "openWorldHint": false,
      },
    },
    {
      "name": "start_avd",
      "title": "Start emulator",
      "description":
          "Start an AVD (headless by default) and wait until Android has "
          "booted. Returns the adb serial (e.g. emulator-5554) to use with "
          "`adb -s`.",
      "inputSchema": {
        "type": "object",
        "properties": {
          "name": {"type": "string", "description": "AVD name."},
          "headless": {
            "type": "boolean",
            "description":
                "Run without a window, audio or boot animation (default "
                "true).",
          },
          "cold_boot": {
            "type": "boolean",
            "description": "Ignore the quick-boot snapshot.",
          },
          "read_only": {
            "type": "boolean",
            "description":
                "Allow multiple simultaneous instances of the same AVD; "
                "every instance, including the first, must be read-only. "
                "Changes are discarded on exit.",
          },
          "wait_for_boot": {
            "type": "boolean",
            "description": "Wait until boot completes (default true).",
          },
          "timeout_seconds": _timeoutProperty,
        },
        "required": ["name"],
      },
      "annotations": {
        "readOnlyHint": false,
        "destructiveHint": false,
        "openWorldHint": false,
      },
    },
    {
      "name": "wait_for_boot",
      "title": "Wait for boot",
      "description": "Wait until a running emulator has finished booting.",
      "inputSchema": {
        "type": "object",
        "properties": {
          "target": {
            "type": "string",
            "description": "AVD name or adb serial (emulator-NNNN).",
          },
          "timeout_seconds": _timeoutProperty,
        },
        "required": ["target"],
      },
      "annotations": {"readOnlyHint": true, "openWorldHint": false},
    },
    {
      "name": "stop_avd",
      "title": "Stop emulator",
      "description": "Shut down a running emulator.",
      "inputSchema": {
        "type": "object",
        "properties": {
          "target": {
            "type": "string",
            "description": "AVD name or adb serial (emulator-NNNN).",
          },
        },
        "required": ["target"],
      },
      "annotations": {
        "readOnlyHint": false,
        "destructiveHint": false,
        "idempotentHint": true,
        "openWorldHint": false,
      },
    },
    {
      "name": "delete_avd",
      "title": "Delete emulator",
      "description":
          "Permanently delete an AVD and its data. It must not be running.",
      "inputSchema": {
        "type": "object",
        "properties": {
          "name": {"type": "string", "description": "AVD name."},
        },
        "required": ["name"],
      },
      "annotations": {
        "readOnlyHint": false,
        "destructiveHint": true,
        "openWorldHint": false,
      },
    },
    {
      "name": "install_sdk",
      "title": "Install Android SDK",
      "description":
          "Download and install the Android SDK command-line tools, emulator "
          "and platform-tools. Only needed when other tools report that the "
          "SDK is missing.",
      "inputSchema": {"type": "object", "properties": <String, Object?>{}},
      "annotations": {
        "readOnlyHint": false,
        "destructiveHint": false,
        "openWorldHint": true,
      },
    },
  ];

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  static String? _string(
    Map<String, Object?> args,
    String key, {
    bool required = false,
  }) {
    final value = args[key];
    if (value == null) {
      if (required) throw ArgumentError('"$key" is required');
      return null;
    }
    if (value is! String || value.isEmpty) {
      throw ArgumentError('"$key" must be a non-empty string');
    }
    return value;
  }

  static int? _int(Map<String, Object?> args, String key) {
    final value = args[key];
    if (value == null) return null;
    if (value is int) return value;
    if (value is double && value == value.roundToDouble()) return value.toInt();
    if (value is String && int.tryParse(value) != null) return int.parse(value);
    throw ArgumentError('"$key" must be an integer');
  }

  static bool? _bool(Map<String, Object?> args, String key) {
    final value = args[key];
    if (value == null || value is bool) return value as bool?;
    if (value == "true") return true;
    if (value == "false") return false;
    throw ArgumentError('"$key" must be a boolean');
  }

  static Map<String, Object?> _result(
    Object? id,
    Map<String, Object?> result,
  ) => {"jsonrpc": "2.0", "id": id, "result": result};

  static Map<String, Object?> _error(Object? id, int code, String message) => {
    "jsonrpc": "2.0",
    "id": id,
    "error": {"code": code, "message": message},
  };

  static Map<String, Object?> _toolError(Object? id, String message) =>
      _result(id, {
        "content": [
          {"type": "text", "text": message},
        ],
        "isError": true,
      });
}
