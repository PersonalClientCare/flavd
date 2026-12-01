/// Editable hardware settings of an AVD, read from / written to config.ini.
/// A null field means "not set in config.ini" – it is left untouched on save.
class AvdConfig {
  const AvdConfig({
    this.width,
    this.height,
    this.density,
    this.ramMb,
    this.cpuCores,
    this.storageMb,
    this.gpuMode,
    this.hardwareKeyboard,
    this.coldBoot,
    this.frontCamera,
    this.backCamera,
    this.orientation,
  });

  /// hw.lcd.width / hw.lcd.height / hw.lcd.density
  final int? width, height, density;

  /// hw.ramSize (a bare number is MB; "2G" and "512M" are also accepted).
  final int? ramMb;

  /// hw.cpu.ncore
  final int? cpuCores;

  /// disk.dataPartition.size (a bare number is bytes; "10G" and "800M" are
  /// also accepted).
  final int? storageMb;

  /// hw.gpu.mode
  final String? gpuMode;

  /// hw.keyboard (yes/no)
  final bool? hardwareKeyboard;

  /// fastboot.forceColdBoot (yes/no)
  final bool? coldBoot;

  /// hw.camera.front / hw.camera.back
  final String? frontCamera, backCamera;

  /// hw.initialOrientation
  final String? orientation;

  static const gpuModes = ["auto", "host", "swiftshader_indirect", "guest"];
  static const frontCameraOptions = ["none", "emulated", "webcam0"];
  static const backCameraOptions = [
    "none",
    "emulated",
    "virtualscene",
    "webcam0",
  ];
  static const orientations = ["portrait", "landscape"];

  /// Reads the editable settings from parsed config.ini [ini] (see [parseIni]).
  /// Unknown or unparsable values become null. Strings are kept as they are,
  /// even when they are not one of the known options above.
  factory AvdConfig.fromIni(Map<String, String> ini) {
    return AvdConfig(
      width: _parseInt(ini["hw.lcd.width"]),
      height: _parseInt(ini["hw.lcd.height"]),
      density: _parseInt(ini["hw.lcd.density"]),
      ramMb: parseSizeMb(ini["hw.ramSize"], bareIsBytes: false),
      cpuCores: _parseInt(ini["hw.cpu.ncore"]),
      storageMb: parseSizeMb(ini["disk.dataPartition.size"], bareIsBytes: true),
      gpuMode: _nonEmpty(ini["hw.gpu.mode"]),
      hardwareKeyboard: _parseBool(ini["hw.keyboard"]),
      coldBoot: _parseBool(ini["fastboot.forceColdBoot"]),
      frontCamera: _nonEmpty(ini["hw.camera.front"]),
      backCamera: _nonEmpty(ini["hw.camera.back"]),
      orientation: _nonEmpty(ini["hw.initialOrientation"]),
    );
  }

  /// Returns a copy with the given fields replaced. Fields passed as null keep
  /// their current value, so a field cannot be cleared this way.
  AvdConfig copyWith({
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
  }) {
    return AvdConfig(
      width: width ?? this.width,
      height: height ?? this.height,
      density: density ?? this.density,
      ramMb: ramMb ?? this.ramMb,
      cpuCores: cpuCores ?? this.cpuCores,
      storageMb: storageMb ?? this.storageMb,
      gpuMode: gpuMode ?? this.gpuMode,
      hardwareKeyboard: hardwareKeyboard ?? this.hardwareKeyboard,
      coldBoot: coldBoot ?? this.coldBoot,
      frontCamera: frontCamera ?? this.frontCamera,
      backCamera: backCamera ?? this.backCamera,
      orientation: orientation ?? this.orientation,
    );
  }

  /// Serialises every field under its camelCase name, nulls included.
  Map<String, Object?> toJson() => {
    "width": width,
    "height": height,
    "density": density,
    "ramMb": ramMb,
    "cpuCores": cpuCores,
    "storageMb": storageMb,
    "gpuMode": gpuMode,
    "hardwareKeyboard": hardwareKeyboard,
    "coldBoot": coldBoot,
    "frontCamera": frontCamera,
    "backCamera": backCamera,
    "orientation": orientation,
  };

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is AvdConfig &&
            other.width == width &&
            other.height == height &&
            other.density == density &&
            other.ramMb == ramMb &&
            other.cpuCores == cpuCores &&
            other.storageMb == storageMb &&
            other.gpuMode == gpuMode &&
            other.hardwareKeyboard == hardwareKeyboard &&
            other.coldBoot == coldBoot &&
            other.frontCamera == frontCamera &&
            other.backCamera == backCamera &&
            other.orientation == orientation;
  }

  @override
  int get hashCode => Object.hash(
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
  );
}

/// Parses `key=value` lines (as in config.ini). Blank lines and lines without
/// "=" are ignored; keys and values are trimmed. A repeated key keeps its last
/// value.
Map<String, String> parseIni(String contents) {
  final result = <String, String>{};
  for (final raw in contents.split("\n")) {
    final line = raw.trim();
    final eq = line.indexOf("=");
    if (eq < 0) continue;
    final key = line.substring(0, eq).trim();
    if (key.isEmpty) continue;
    result[key] = line.substring(eq + 1).trim();
  }
  return result;
}

/// Returns [contents] with each key in [values] set to its value.
///
/// An existing line for a key is rewritten in place, so line order, unrelated
/// lines and the line ending ("\r\n" or "\n") are kept. Keys that are missing
/// are appended at the end. When no value differs, [contents] is returned
/// unchanged (the identical string).
String updateIni(String contents, Map<String, String> values) {
  if (values.isEmpty) return contents;

  final eol = contents.contains("\r\n") ? "\r\n" : "\n";
  final missing = Map<String, String>.of(values);
  final lines = contents.split("\n");
  var changed = false;

  for (var i = 0; i < lines.length; i++) {
    final raw = lines[i];
    final hasCr = raw.endsWith("\r");
    final line = hasCr ? raw.substring(0, raw.length - 1) : raw;
    final eq = line.indexOf("=");
    if (eq < 0) continue;
    final key = line.substring(0, eq).trim();
    final newValue = values[key];
    if (newValue == null) continue;

    missing.remove(key);
    if (line.substring(eq + 1).trim() == newValue) continue;
    lines[i] = "$key=$newValue${hasCr ? "\r" : ""}";
    changed = true;
  }

  if (!changed && missing.isEmpty) return contents;

  var result = lines.join("\n");
  if (missing.isNotEmpty) {
    if (result.isNotEmpty && !result.endsWith("\n")) result += eol;
    for (final entry in missing.entries) {
      result += "${entry.key}=${entry.value}$eol";
    }
  }
  return result;
}

final _sizePattern = RegExp(
  r"^(\d+(?:\.\d+)?)\s*([kmgt])?\s*(?:i?b)?$",
  caseSensitive: false,
);

/// Parses a size such as "10G", "800M", "2048MB", "512 MB", "1T" or "1024K" to
/// MB, rounded down. A bare number is bytes when [bareIsBytes] is true and MB
/// otherwise. A "B" suffix without a unit always means bytes. Returns null for
/// null, empty or unparsable input.
int? parseSizeMb(String? value, {required bool bareIsBytes}) {
  if (value == null) return null;
  final match = _sizePattern.firstMatch(value.trim());
  if (match == null) return null;

  final amount = double.parse(match.group(1)!);
  final unit = match.group(2)?.toUpperCase();
  final hasSuffix = value.trim().toUpperCase().endsWith("B");

  final double bytes;
  switch (unit) {
    case "K":
      bytes = amount * 1024;
    case "M":
      bytes = amount * 1024 * 1024;
    case "G":
      bytes = amount * 1024 * 1024 * 1024;
    case "T":
      bytes = amount * 1024 * 1024 * 1024 * 1024;
    default:
      if (bareIsBytes || (hasSuffix && unit == null)) {
        bytes = amount;
      } else {
        return amount.floor();
      }
  }
  return (bytes / (1024 * 1024)).floor();
}

int? _parseInt(String? value) {
  if (value == null) return null;
  return int.tryParse(value.trim());
}

bool? _parseBool(String? value) {
  switch (value?.trim().toLowerCase()) {
    case "yes":
    case "true":
      return true;
    case "no":
    case "false":
      return false;
    default:
      return null;
  }
}

String? _nonEmpty(String? value) {
  final trimmed = value?.trim();
  return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
}
