import "dart:async";
import "dart:convert";
import "dart:io";

import "package:flutter_test/flutter_test.dart";

import "package:flavd/cli/emulator_manager.dart";
import "package:flavd/cli/flavd_cli.dart";
import "package:flavd/cli/mcp_server.dart";
import "package:flavd/models/avd_device.dart";
import "package:flavd/models/form_factor.dart";
import "package:flavd/services/avd_service.dart";

/// Records calls instead of touching the Android SDK.
class _FakeManager extends EmulatorManager {
  _FakeManager() : super(AvdService());

  final calls = <String>[];
  Completer<void>? startGate;

  @override
  Future<List<Map<String, Object?>>> list() async {
    calls.add("list");
    return [
      {
        ...const AvdDevice(
          name: "pixel",
          isRunning: true,
          serial: "emulator-5554",
        ).toJson(),
        "booted": true,
      },
    ];
  }

  @override
  Future<Map<String, Object?>> start(
    String name, {
    bool headless = true,
    bool coldBoot = false,
    bool readOnly = false,
    bool wait = true,
    Duration timeout = const Duration(minutes: 5),
    void Function(String message)? onProgress,
  }) async {
    calls.add("start $name headless=$headless timeout=${timeout.inSeconds}");
    onProgress?.call("booting");
    await startGate?.future;
    return {"name": name, "serial": "emulator-5554", "booted": wait};
  }

  @override
  Future<Map<String, Object?>> stop(String target) async {
    throw AvdException('No running emulator found for "$target".');
  }
}

class _BufferSink implements IOSink {
  final buffer = StringBuffer();

  @override
  Encoding encoding = utf8;

  @override
  void writeln([Object? object = ""]) => buffer.writeln(object);

  @override
  void write(Object? object) => buffer.write(object);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Map<String, Object?> _call(int id, String tool, [Map<String, Object?>? args]) =>
    {
      "jsonrpc": "2.0",
      "id": id,
      "method": "tools/call",
      "params": {"name": tool, "arguments": ?args},
    };

void main() {
  // -------------------------------------------------------------------------
  // FormFactor slugs
  // -------------------------------------------------------------------------
  group("FormFactor slugs", () {
    test("are derived from the preset name", () {
      expect(FormFactor.phone.slug, "phone");
      expect(FormFactor.smallTablet.slug, "small-tablet");
      expect(FormFactor.tv.slug, "tv-1080p");
      expect(FormFactor.wear.slug, "wear-os");
    });

    test("are unique and round-trip through fromSlug", () {
      final slugs = FormFactor.presets.map((f) => f.slug).toSet();
      expect(slugs, hasLength(FormFactor.presets.length));
      for (final preset in FormFactor.presets) {
        expect(FormFactor.fromSlug(preset.slug), same(preset));
      }
      expect(FormFactor.fromSlug("PHONE"), same(FormFactor.phone));
      expect(FormFactor.fromSlug("toaster"), isNull);
    });
  });

  // -------------------------------------------------------------------------
  // EmulatorManager validation (no SDK access needed)
  // -------------------------------------------------------------------------
  group("EmulatorManager.create validation", () {
    final manager = EmulatorManager(AvdService());

    test("rejects names avdmanager cannot handle", () {
      expect(manager.create(name: "my phone"), throwsA(isA<AvdException>()));
    });

    test("rejects unknown form factors", () {
      expect(
        manager.create(name: "ok", formFactor: "toaster"),
        throwsA(
          isA<AvdException>().having(
            (e) => e.message,
            "message",
            contains("small-phone"),
          ),
        ),
      );
    });

    test("options include every preset and the host ABI", () {
      final options = manager.options();
      expect(options["formFactors"], hasLength(FormFactor.presets.length));
      expect(options["defaultAbi"], AvdService.hostAbi);
    });
  });

  // -------------------------------------------------------------------------
  // EmulatorManager.edit validation (rejected before any SDK access)
  // -------------------------------------------------------------------------
  group("EmulatorManager.edit validation", () {
    final manager = EmulatorManager(AvdService());

    test("rejects unknown GPU modes, cameras and orientations", () {
      expect(
        manager.edit("pixel", gpuMode: "toaster"),
        throwsA(
          isA<AvdException>().having(
            (e) => e.message,
            "message",
            allOf(contains("toaster"), contains("swiftshader_indirect")),
          ),
        ),
      );
      expect(
        manager.edit("pixel", frontCamera: "toaster"),
        throwsA(isA<AvdException>()),
      );
      expect(
        manager.edit("pixel", backCamera: "toaster"),
        throwsA(isA<AvdException>()),
      );
      expect(
        manager.edit("pixel", orientation: "diagonal"),
        throwsA(isA<AvdException>()),
      );
    });

    test("rejects unknown form factors", () {
      expect(
        manager.edit("pixel", formFactor: "toaster"),
        throwsA(
          isA<AvdException>().having(
            (e) => e.message,
            "message",
            contains("small-phone"),
          ),
        ),
      );
    });

    test("custom form factor needs explicit dimensions", () {
      expect(
        manager.edit("pixel", formFactor: "custom"),
        throwsA(isA<AvdException>()),
      );
    });
  });

  // -------------------------------------------------------------------------
  // MCP server
  // -------------------------------------------------------------------------
  group("McpServer", () {
    late _FakeManager manager;
    late McpServer server;

    setUp(() {
      manager = _FakeManager();
      server = McpServer(manager);
    });

    test("initialize negotiates the protocol version", () async {
      final response = await server.handle({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": {"protocolVersion": "2025-03-26"},
      });
      final result = response!["result"]! as Map;
      expect(result["protocolVersion"], "2025-03-26");
      expect((result["serverInfo"]! as Map)["name"], "flavd");

      final fallback = await server.handle({
        "jsonrpc": "2.0",
        "id": 2,
        "method": "initialize",
        "params": {"protocolVersion": "1999-01-01"},
      });
      expect(
        (fallback!["result"]! as Map)["protocolVersion"],
        McpServer.supportedProtocolVersions.first,
      );
    });

    test("ignores notifications", () async {
      expect(
        await server.handle({
          "jsonrpc": "2.0",
          "method": "notifications/initialized",
        }),
        isNull,
      );
    });

    test("tools/list advertises every tool with a schema", () async {
      final response = await server.handle({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "tools/list",
      });
      final tools = (response!["result"]! as Map)["tools"]! as List;
      expect(
        tools.map((t) => (t as Map)["name"]),
        containsAll([
          "list_avds",
          "create_avd",
          "edit_avd",
          "start_avd",
          "stop_avd",
        ]),
      );
      for (final tool in tools.cast<Map>()) {
        expect((tool["inputSchema"]! as Map)["type"], "object");
      }
    });

    test("edit_avd requires the AVD name", () async {
      final response = await server.handle({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "tools/list",
      });
      final tools = (response!["result"]! as Map)["tools"]! as List;
      final edit = tools.cast<Map>().singleWhere(
        (t) => t["name"] == "edit_avd",
      );
      expect((edit["inputSchema"]! as Map)["required"], ["name"]);
    });

    test("edit_avd rejects unknown enum values as tool errors", () async {
      final response = await server.handle(
        _call(1, "edit_avd", {"name": "pixel", "gpu_mode": "toaster"}),
      );
      final result = response!["result"]! as Map;
      expect(result["isError"], isTrue);
      expect(
        ((result["content"]! as List).single as Map)["text"],
        contains("toaster"),
      );
    });

    test("list_avds returns structured and text content", () async {
      final response = await server.handle(_call(1, "list_avds"));
      final result = response!["result"]! as Map;
      expect(result["isError"], isFalse);
      final avds = (result["structuredContent"]! as Map)["avds"]! as List;
      expect((avds.single as Map)["serial"], "emulator-5554");
      final text = ((result["content"]! as List).single as Map)["text"];
      expect(jsonDecode(text as String), result["structuredContent"]);
    });

    test("start_avd defaults to headless and reports progress", () async {
      final notifications = <Map<String, Object?>>[];
      final request = _call(1, "start_avd", {
        "name": "pixel",
        "timeout_seconds": 60,
      });
      (request["params"]! as Map)["_meta"] = {"progressToken": "abc"};

      final response = await server.handle(request, notify: notifications.add);
      expect(manager.calls, ["start pixel headless=true timeout=60"]);
      expect(
        (response!["result"]! as Map)["structuredContent"],
        containsPair("serial", "emulator-5554"),
      );
      final params = notifications.single["params"]! as Map;
      expect(params["progressToken"], "abc");
      expect(params["message"], "booting");
    });

    test("tool failures are reported as isError results", () async {
      final response = await server.handle(
        _call(1, "stop_avd", {"target": "ghost"}),
      );
      final result = response!["result"]! as Map;
      expect(result["isError"], isTrue);
      expect(
        ((result["content"]! as List).single as Map)["text"],
        contains("ghost"),
      );
    });

    test("missing and mistyped arguments are tool errors", () async {
      final missing = await server.handle(_call(1, "stop_avd", {}));
      expect((missing!["result"]! as Map)["isError"], isTrue);

      final mistyped = await server.handle(
        _call(2, "start_avd", {"name": "pixel", "headless": 3}),
      );
      expect((mistyped!["result"]! as Map)["isError"], isTrue);
      expect(manager.calls, isEmpty);
    });

    test("unknown tools and methods are protocol errors", () async {
      final tool = await server.handle(_call(1, "format_disk"));
      expect((tool!["error"]! as Map)["code"], -32602);

      final method = await server.handle({
        "jsonrpc": "2.0",
        "id": 2,
        "method": "resources/list",
      });
      expect((method!["error"]! as Map)["code"], -32601);
    });

    test("serve answers requests while a tool call is in flight", () async {
      manager.startGate = Completer<void>();
      final input = StreamController<List<int>>();
      final output = <Map<String, Object?>>[];
      final gotPing = Completer<void>();
      final done = server.serve(input.stream, (line) {
        final message = jsonDecode(line) as Map<String, Object?>;
        output.add(message);
        if (message["id"] == 2) gotPing.complete();
      });

      void send(Object message) =>
          input.add(utf8.encode("${jsonEncode(message)}\n"));
      send(_call(1, "start_avd", {"name": "pixel"}));
      send({"jsonrpc": "2.0", "id": 2, "method": "ping"});
      input.add(utf8.encode("not json\n"));

      await gotPing.future;
      expect(output.where((m) => m["id"] == 1), isEmpty);

      manager.startGate!.complete();
      await input.close();
      await done;

      expect(output.map((m) => m["id"]), containsAll([1, 2]));
      final parseError = output.singleWhere((m) => m.containsKey("error"));
      expect((parseError["error"]! as Map)["code"], -32700);
    });
  });

  // -------------------------------------------------------------------------
  // CLI
  // -------------------------------------------------------------------------
  group("runCli", () {
    late _FakeManager manager;
    late _BufferSink out;
    late _BufferSink err;

    setUp(() {
      manager = _FakeManager();
      out = _BufferSink();
      err = _BufferSink();
    });

    Future<int> run(List<String> args) =>
        runCli(args, manager: manager, out: out, err: err);

    test("start prints the serial and passes options through", () async {
      expect(await run(["start", "pixel", "--timeout", "30"]), 0);
      expect(out.buffer.toString().trim(), "emulator-5554");
      expect(manager.calls, ["start pixel headless=false timeout=30"]);
    });

    test("--json prints machine-readable output", () async {
      expect(await run(["--json", "list"]), 0);
      final avds = jsonDecode(out.buffer.toString()) as List;
      expect((avds.single as Map)["name"], "pixel");
    });

    test("errors exit with 1 and go to stderr", () async {
      expect(await run(["stop", "ghost"]), 1);
      expect(err.buffer.toString(), contains("ghost"));
      expect(out.buffer.toString(), isEmpty);
    });

    test("errors are JSON on stdout with --json", () async {
      expect(await run(["--json", "stop", "ghost"]), 1);
      expect(jsonDecode(out.buffer.toString()), contains("error"));
    });

    test("edit rejects invalid settings before touching the SDK", () async {
      expect(await run(["edit", "pixel", "--gpu", "toaster"]), 1);
      expect(err.buffer.toString(), contains("toaster"));
      expect(manager.calls, isEmpty);
    });

    test("usage errors exit with 64", () async {
      expect(await run(["start"]), 64);
      expect(await run(["edit"]), 64);
      expect(await run(["edit", "pixel", "--ram", "lots"]), 64);
      expect(await run(["start", "pixel", "--timeout", "soon"]), 64);
      expect(await run(["frobnicate"]), 64);
      expect(manager.calls, isEmpty);
    });
  });
}
