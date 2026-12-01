import "package:flutter/material.dart";
import "package:flutter/services.dart";
import "package:provider/provider.dart";

import "package:flavd/models/avd_config.dart";
import "package:flavd/models/avd_device.dart";
import "package:flavd/models/form_factor.dart";
import "package:flavd/providers/device_provider.dart";
import "package:flavd/widgets/form_factor_picker.dart";
import "package:flavd/widgets/log_output_widget.dart";

/// Screen for editing the configuration of an existing Android Virtual Device.
class EditDeviceScreen extends StatefulWidget {
  const EditDeviceScreen({super.key, required this.device});

  final AvdDevice device;

  @override
  State<EditDeviceScreen> createState() => _EditDeviceScreenState();
}

class _EditDeviceScreenState extends State<EditDeviceScreen> {
  final _formKey = GlobalKey<FormState>();

  // Controllers
  late final _nameController = TextEditingController(text: widget.device.name);
  final _widthController = TextEditingController();
  final _heightController = TextEditingController();
  final _densityController = TextEditingController();
  final _ramController = TextEditingController();
  final _cpuController = TextEditingController();
  final _storageController = TextEditingController();

  /// Config as loaded from config.ini; null until loaded (or on load failure).
  AvdConfig? _original;
  bool _loading = true;
  bool _saving = false;

  FormFactor _formFactor = FormFactor.phone;
  String? _gpuMode;
  String? _frontCamera;
  String? _backCamera;
  String? _orientation;

  // Switches: a null loaded value shows as off and is only saved if the user
  // toggles it, so the _xTouched flags track that.
  bool _hardwareKeyboard = false;
  bool _hardwareKeyboardTouched = false;
  bool _coldBoot = false;
  bool _coldBootTouched = false;

  @override
  void initState() {
    super.initState();
    // Load on first frame so the context is available.
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  @override
  void dispose() {
    _nameController.dispose();
    _widthController.dispose();
    _heightController.dispose();
    _densityController.dispose();
    _ramController.dispose();
    _cpuController.dispose();
    _storageController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final provider = context.read<DeviceProvider>();
    final cfg = await provider.loadDeviceConfig(widget.device.name);
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (cfg != null) _applyConfig(cfg);
    });
  }

  /// Fills the form state from a loaded [cfg].
  void _applyConfig(AvdConfig cfg) {
    _original = cfg;
    _formFactor = _matchFormFactor(cfg);
    _widthController.text = cfg.width?.toString() ?? "";
    _heightController.text = cfg.height?.toString() ?? "";
    _densityController.text = cfg.density?.toString() ?? "";
    _ramController.text = cfg.ramMb?.toString() ?? "";
    _cpuController.text = cfg.cpuCores?.toString() ?? "";
    _storageController.text = cfg.storageMb?.toString() ?? "";
    _gpuMode = cfg.gpuMode;
    _hardwareKeyboard = cfg.hardwareKeyboard ?? false;
    _coldBoot = cfg.coldBoot ?? false;
    _frontCamera = cfg.frontCamera;
    _backCamera = cfg.backCamera;
    _orientation = cfg.orientation;
  }

  /// Returns the built-in preset whose size and density match [cfg], or the
  /// custom preset when none matches or the size is incomplete.
  FormFactor _matchFormFactor(AvdConfig cfg) {
    final custom = FormFactor.presets.firstWhere((f) => f.isCustom);
    final width = cfg.width;
    final height = cfg.height;
    final density = cfg.density;
    if (width == null || height == null || density == null) return custom;
    for (final f in FormFactor.presets) {
      if (!f.isCustom &&
          f.width == width &&
          f.height == height &&
          f.density == density) {
        return f;
      }
    }
    return custom;
  }

  @override
  Widget build(BuildContext context) {
    final original = _original;
    return Scaffold(
      appBar: AppBar(title: Text("Edit ${widget.device.name}")),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : original == null
          ? _buildLoadError()
          : _buildForm(original),
    );
  }

  Widget _buildLoadError() {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: .min,
          children: [
            Icon(Icons.error_outline, size: 48, color: theme.colorScheme.error),
            const SizedBox(height: 16),
            Consumer<DeviceProvider>(
              builder: (context, provider, _) => Text(
                provider.error ?? "Could not load the device configuration.",
                textAlign: TextAlign.center,
              ),
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text("Back"),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildForm(AvdConfig original) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final running = widget.device.isRunning;

    return Consumer<DeviceProvider>(
      builder: (context, provider, _) {
        return SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Form(
            key: _formKey,
            child: Column(
              crossAxisAlignment: .start,
              children: [
                // ----- Running banner -----
                if (running) ...[
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.secondaryContainer,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.info_outline,
                          color: scheme.onSecondaryContainer,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            "Stop the emulator before editing it.",
                            style: TextStyle(
                              color: scheme.onSecondaryContainer,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 24),
                ],

                // ----- Device name -----
                const _SectionTitle(title: "Device Name"),
                const SizedBox(height: 8),
                TextFormField(
                  controller: _nameController,
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                  ),
                  validator: validateAvdName,
                ),
                const SizedBox(height: 24),

                // ----- System image (read-only) -----
                const _SectionTitle(title: "System Image"),
                const SizedBox(height: 8),
                Text(_systemImageLabel(), style: theme.textTheme.bodyMedium),
                const SizedBox(height: 4),
                Text(
                  "API level and ABI can't be changed – create a new device instead.",
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 24),

                // ----- Screen -----
                const _SectionTitle(title: "Screen"),
                const SizedBox(height: 8),
                FormFactorGrid(
                  selected: _formFactor,
                  onSelected: (f) => setState(() => _formFactor = f),
                ),
                if (_formFactor.isCustom) ...[
                  const SizedBox(height: 16),
                  CustomSizeFields(
                    widthController: _widthController,
                    heightController: _heightController,
                    densityController: _densityController,
                  ),
                ],
                const SizedBox(height: 24),

                // ----- Performance -----
                const _SectionTitle(title: "Performance"),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: _buildNumberField(
                        controller: _ramController,
                        label: "RAM (MB)",
                        validator: _validateOptionalInt,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: _buildNumberField(
                        controller: _cpuController,
                        label: "CPU cores",
                        validator: _validateOptionalInt,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: _buildNumberField(
                        controller: _storageController,
                        label: "Internal storage (MB)",
                        validator: _validateStorage,
                        helperText: "Can only be increased",
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 24),

                // ----- Graphics & input -----
                const _SectionTitle(title: "Graphics & Input"),
                const SizedBox(height: 8),
                DropdownButtonFormField<String>(
                  initialValue: _gpuMode,
                  decoration: const InputDecoration(
                    labelText: "GPU mode",
                    border: OutlineInputBorder(),
                  ),
                  hint: const Text("Not set"),
                  items: _dropdownItems(AvdConfig.gpuModes, original.gpuMode),
                  onChanged: (v) => setState(() => _gpuMode = v),
                ),
                const SizedBox(height: 4),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text("Hardware keyboard"),
                  value: _hardwareKeyboard,
                  onChanged: (v) => setState(() {
                    _hardwareKeyboard = v;
                    _hardwareKeyboardTouched = true;
                  }),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text("Always cold boot"),
                  subtitle: const Text("Skip quick-boot snapshots"),
                  value: _coldBoot,
                  onChanged: (v) => setState(() {
                    _coldBoot = v;
                    _coldBootTouched = true;
                  }),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: _frontCamera,
                  decoration: const InputDecoration(
                    labelText: "Front camera",
                    border: OutlineInputBorder(),
                  ),
                  hint: const Text("Not set"),
                  items: _dropdownItems(
                    AvdConfig.frontCameraOptions,
                    original.frontCamera,
                  ),
                  onChanged: (v) => setState(() => _frontCamera = v),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: _backCamera,
                  decoration: const InputDecoration(
                    labelText: "Back camera",
                    border: OutlineInputBorder(),
                  ),
                  hint: const Text("Not set"),
                  items: _dropdownItems(
                    AvdConfig.backCameraOptions,
                    original.backCamera,
                  ),
                  onChanged: (v) => setState(() => _backCamera = v),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<String>(
                  initialValue: _orientation,
                  decoration: const InputDecoration(
                    labelText: "Initial orientation",
                    border: OutlineInputBorder(),
                  ),
                  hint: const Text("Not set"),
                  items: _dropdownItems(
                    AvdConfig.orientations,
                    original.orientation,
                  ),
                  onChanged: (v) => setState(() => _orientation = v),
                ),
                const SizedBox(height: 24),

                // ----- Log output -----
                LogOutputWidget(lines: provider.logLines),
                if (provider.logLines.isNotEmpty) const SizedBox(height: 16),

                // ----- Save button -----
                Center(
                  child: SizedBox(
                    width: MediaQuery.sizeOf(context).width * 0.5,
                    child: FilledButton.icon(
                      onPressed: (_saving || running)
                          ? null
                          : () => _save(provider, original),
                      icon: _saving
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.save),
                      label: Text(
                        _saving ? "Saving…" : "Save changes",
                        style: const TextStyle(fontWeight: .bold),
                      ),
                    ),
                  ),
                ),
                if (provider.error != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    provider.error!,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: scheme.error),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  /// Read-only "API · ABI" summary of the system image.
  String _systemImageLabel() {
    final parts = [
      widget.device.basedOn,
      widget.device.tagAbi,
    ].whereType<String>().toList();
    return parts.isEmpty ? "Unknown" : parts.join(" · ");
  }

  /// Dropdown items: the [options] plus [loaded] when it is not one of them,
  /// so unusual values from config.ini are kept rather than replaced.
  List<DropdownMenuItem<String>> _dropdownItems(
    List<String> options,
    String? loaded,
  ) {
    final values = [
      ...options,
      if (loaded != null && !options.contains(loaded)) loaded,
    ];
    return values
        .map((v) => DropdownMenuItem(value: v, child: Text(v)))
        .toList();
  }

  Widget _buildNumberField({
    required TextEditingController controller,
    required String label,
    required FormFieldValidator<String> validator,
    String? helperText,
  }) {
    return TextFormField(
      controller: controller,
      decoration: InputDecoration(
        labelText: label,
        helperText: helperText,
        border: const OutlineInputBorder(),
      ),
      keyboardType: TextInputType.number,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      validator: validator,
    );
  }

  /// Empty is allowed (leaves the value unchanged); otherwise a positive int.
  String? _validateOptionalInt(String? v) {
    if (v == null || v.trim().isEmpty) return null;
    final n = int.tryParse(v.trim());
    if (n == null || n <= 0) return "Enter a positive integer.";
    return null;
  }

  String? _validateStorage(String? v) {
    final error = _validateOptionalInt(v);
    if (error != null) return error;
    final min = _original?.storageMb;
    final n = int.tryParse(v?.trim() ?? "");
    if (min != null && n != null && n < min) {
      return "Can only be increased (min $min MB)";
    }
    return null;
  }

  /// Parses an optional integer field; empty or invalid text gives null.
  int? _parseOptionalInt(String text) => int.tryParse(text.trim());

  Future<void> _save(DeviceProvider provider, AvdConfig original) async {
    if (!_formKey.currentState!.validate()) return;

    final isCustom = _formFactor.isCustom;
    final config = AvdConfig(
      width: isCustom
          ? _parseOptionalInt(_widthController.text)
          : _formFactor.width,
      height: isCustom
          ? _parseOptionalInt(_heightController.text)
          : _formFactor.height,
      density: isCustom
          ? _parseOptionalInt(_densityController.text)
          : _formFactor.density,
      ramMb: _parseOptionalInt(_ramController.text),
      cpuCores: _parseOptionalInt(_cpuController.text),
      storageMb: _parseOptionalInt(_storageController.text),
      gpuMode: _gpuMode,
      hardwareKeyboard:
          (original.hardwareKeyboard != null || _hardwareKeyboardTouched)
          ? _hardwareKeyboard
          : null,
      coldBoot: (original.coldBoot != null || _coldBootTouched)
          ? _coldBoot
          : null,
      frontCamera: _frontCamera,
      backCamera: _backCamera,
      orientation: _orientation,
    );

    final trimmed = _nameController.text.trim();
    final newName = trimmed != widget.device.name ? trimmed : null;

    setState(() => _saving = true);
    final ok = await provider.updateDevice(
      widget.device.name,
      config: config,
      newName: newName,
    );

    if (!mounted) return;
    setState(() => _saving = false);
    if (ok) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text("Device updated.")));
      Navigator.of(context).pop();
    }
  }
}

// ---------------------------------------------------------------------------

class _SectionTitle extends StatelessWidget {
  const _SectionTitle({required this.title});
  final String title;

  @override
  Widget build(BuildContext context) {
    return Text(
      title,
      style: Theme.of(
        context,
      ).textTheme.titleSmall?.copyWith(fontWeight: FontWeight.bold),
    );
  }
}
