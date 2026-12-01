import "package:flutter_test/flutter_test.dart";

import "package:flavd/models/avd_config.dart";

const _sampleIni = """
avd.ini.encoding=UTF-8
AvdId=Pixel_8
hw.lcd.width=1600
hw.lcd.height=2560
hw.lcd.density=320
hw.ramSize=4096
disk.dataPartition.size=10G
hw.cpu.ncore=4
hw.gpu.enabled=yes
hw.gpu.mode=host
hw.keyboard=yes
fastboot.forceColdBoot=no
fastboot.forceFastBoot=yes
hw.camera.front=none
hw.camera.back=emulated
hw.initialOrientation=portrait
skin.name=1600x2560
skin.path=
""";

void main() {
  group("parseIni", () {
    test("parses key=value lines and trims keys and values", () {
      final ini = parseIni("  a = 1 \nb=two=parts\n\nnoequals\n=novalue\n");
      expect(ini, {"a": "1", "b": "two=parts"});
    });

    test("later duplicate keys win", () {
      expect(parseIni("k=1\nk=2\n"), {"k": "2"});
    });
  });

  group("AvdConfig.fromIni", () {
    test("reads a realistic config.ini", () {
      final config = AvdConfig.fromIni(parseIni(_sampleIni));
      expect(config.width, 1600);
      expect(config.height, 2560);
      expect(config.density, 320);
      expect(config.ramMb, 4096);
      expect(config.storageMb, 10240);
      expect(config.cpuCores, 4);
      expect(config.gpuMode, "host");
      expect(config.hardwareKeyboard, true);
      expect(config.coldBoot, false);
      expect(config.frontCamera, "none");
      expect(config.backCamera, "emulated");
      expect(config.orientation, "portrait");
    });

    test("RAM accepts bare MB and unit suffixes", () {
      expect(AvdConfig.fromIni({"hw.ramSize": "4096"}).ramMb, 4096);
      expect(AvdConfig.fromIni({"hw.ramSize": "2G"}).ramMb, 2048);
      expect(AvdConfig.fromIni({"hw.ramSize": "512M"}).ramMb, 512);
    });

    test("storage bare number is bytes", () {
      expect(
        AvdConfig.fromIni({"disk.dataPartition.size": "6442450944"}).storageMb,
        6144,
      );
      expect(
        AvdConfig.fromIni({"disk.dataPartition.size": "10G"}).storageMb,
        10240,
      );
    });

    test("yes/no and true/false parse to bool, garbage to null", () {
      expect(AvdConfig.fromIni({"hw.keyboard": "yes"}).hardwareKeyboard, true);
      expect(AvdConfig.fromIni({"hw.keyboard": "no"}).hardwareKeyboard, false);
      expect(AvdConfig.fromIni({"hw.keyboard": "true"}).hardwareKeyboard, true);
      expect(
        AvdConfig.fromIni({"hw.keyboard": "false"}).hardwareKeyboard,
        false,
      );
      expect(
        AvdConfig.fromIni({"hw.keyboard": "maybe"}).hardwareKeyboard,
        null,
      );
    });

    test("missing and unparsable values become null", () {
      final config = AvdConfig.fromIni({
        "hw.lcd.width": "wide",
        "hw.cpu.ncore": "",
        "hw.gpu.mode": "  ",
      });
      expect(config, const AvdConfig());
      expect(config.width, null);
      expect(config.cpuCores, null);
      expect(config.gpuMode, null);
    });

    test("unusual string options are kept as they are", () {
      final config = AvdConfig.fromIni({
        "hw.gpu.mode": "swiftshader_indirect",
        "hw.camera.back": "something_new",
      });
      expect(config.gpuMode, "swiftshader_indirect");
      expect(config.backCamera, "something_new");
    });
  });

  group("updateIni", () {
    test("no differing value returns the identical string", () {
      const contents = "a=1\r\nb=2\r\n";
      expect(identical(updateIni(contents, {"a": "1"}), contents), isTrue);
      expect(identical(updateIni(contents, {}), contents), isTrue);
    });

    test("replaces values in place, keeping order and unknown keys", () {
      const contents = "x=keep\nhw.ramSize=2048\ny=also keep\n";
      expect(
        updateIni(contents, {"hw.ramSize": "4096"}),
        "x=keep\nhw.ramSize=4096\ny=also keep\n",
      );
    });

    test("appends missing keys at the end", () {
      expect(updateIni("a=1\n", {"b": "2"}), "a=1\nb=2\n");
    });

    test("appends with a newline when the file does not end with one", () {
      expect(updateIni("a=1", {"b": "2"}), "a=1\nb=2\n");
    });

    test("preserves \\r\\n line endings", () {
      const contents = "a=1\r\nb=2\r\n";
      expect(
        updateIni(contents, {"b": "3", "c": "4"}),
        "a=1\r\nb=3\r\nc=4\r\n",
      );
    });

    test("keys match literally: hw.lcd.width does not touch hw.lcdXwidth", () {
      const contents = "hw.lcdXwidth=1\nhw.lcd.width=2\n";
      expect(
        updateIni(contents, {"hw.lcd.width": "1600"}),
        "hw.lcdXwidth=1\nhw.lcd.width=1600\n",
      );
    });

    test(
      "an unrelated key with the same value prefix is appended, not replaced",
      () {
        const contents = "hw.lcd.width.extra=1\n";
        expect(
          updateIni(contents, {"hw.lcd.width": "1600"}),
          "hw.lcd.width.extra=1\nhw.lcd.width=1600\n",
        );
      },
    );
  });

  group("parseSizeMb", () {
    test("units", () {
      expect(parseSizeMb("10G", bareIsBytes: true), 10240);
      expect(parseSizeMb("800M", bareIsBytes: true), 800);
      expect(parseSizeMb("2048MB", bareIsBytes: true), 2048);
      expect(parseSizeMb("512 MB", bareIsBytes: false), 512);
      expect(parseSizeMb("1T", bareIsBytes: true), 1024 * 1024);
      expect(parseSizeMb("1024K", bareIsBytes: true), 1);
    });

    test("rounds down", () {
      expect(parseSizeMb("1500K", bareIsBytes: true), 1);
      expect(parseSizeMb("1.5G", bareIsBytes: true), 1536);
    });

    test("bare numbers depend on bareIsBytes", () {
      expect(parseSizeMb("4096", bareIsBytes: false), 4096);
      expect(parseSizeMb("6442450944", bareIsBytes: true), 6144);
      expect(parseSizeMb("1048576", bareIsBytes: true), 1);
    });

    test("null, empty and garbage return null", () {
      expect(parseSizeMb(null, bareIsBytes: true), null);
      expect(parseSizeMb("", bareIsBytes: true), null);
      expect(parseSizeMb("   ", bareIsBytes: false), null);
      expect(parseSizeMb("abc", bareIsBytes: false), null);
      expect(parseSizeMb("10X", bareIsBytes: true), null);
      expect(parseSizeMb("G", bareIsBytes: true), null);
      expect(parseSizeMb("-5G", bareIsBytes: true), null);
    });
  });

  group("AvdConfig equality and copyWith", () {
    test("equal fields are equal and hash alike", () {
      const a = AvdConfig(width: 1080, height: 2400, ramMb: 2048);
      const b = AvdConfig(width: 1080, height: 2400, ramMb: 2048);
      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a == const AvdConfig(width: 1080, height: 2400), isFalse);
    });

    test("copyWith replaces only the given fields", () {
      const a = AvdConfig(width: 1080, height: 2400, orientation: "portrait");
      final b = a.copyWith(height: 2560, coldBoot: true);
      expect(b.width, 1080);
      expect(b.height, 2560);
      expect(b.orientation, "portrait");
      expect(b.coldBoot, true);
      expect(a.height, 2400);
      expect(a.coldBoot, null);
    });

    test("toJson uses camelCase names and includes nulls", () {
      const config = AvdConfig(width: 1080, hardwareKeyboard: false);
      final json = config.toJson();
      expect(json.keys, containsAll(["width", "ramMb", "hardwareKeyboard"]));
      expect(json["width"], 1080);
      expect(json["ramMb"], null);
      expect(json["hardwareKeyboard"], false);
      expect(json.length, 12);
    });
  });
}
