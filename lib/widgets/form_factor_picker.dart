import "package:flutter/material.dart";
import "package:flutter/services.dart";

import "package:flavd/models/form_factor.dart";

/// Validates an AVD name: required, and limited to letters, numbers,
/// underscores, hyphens and dots.
String? validateAvdName(String? v) {
  if (v == null || v.trim().isEmpty) {
    return "Please enter a device name.";
  }
  if (!RegExp(r"^[A-Za-z0-9_.-]+$").hasMatch(v.trim())) {
    return "Only letters, numbers, underscores, hyphens and dots are allowed.";
  }
  return null;
}

/// Wrap of selectable chips, one per [FormFactor] preset.
class FormFactorGrid extends StatelessWidget {
  const FormFactorGrid({
    super.key,
    required this.selected,
    required this.onSelected,
  });

  final FormFactor selected;
  final ValueChanged<FormFactor> onSelected;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: FormFactor.presets.map((f) {
        final isSelected = selected.name == f.name;
        return ChoiceChip(
          label: Text(f.name),
          selected: isSelected,
          avatar: Icon(_iconForFormFactor(f), size: 18),
          onSelected: (_) => onSelected(f),
        );
      }).toList(),
    );
  }

  IconData _iconForFormFactor(FormFactor f) {
    if (f.isCustom) return Icons.tune;
    if (f.name.contains("Tablet")) return Icons.tablet_android;
    if (f.name.contains("TV")) return Icons.tv;
    if (f.name.contains("Wear")) return Icons.watch;
    if (f.name.contains("Foldable")) return Icons.tablet_android;
    return Icons.smartphone;
  }
}

// ---------------------------------------------------------------------------

/// Width / height / density inputs shown when the custom form factor is
/// selected.
class CustomSizeFields extends StatelessWidget {
  const CustomSizeFields({
    super.key,
    required this.widthController,
    required this.heightController,
    required this.densityController,
  });

  final TextEditingController widthController;
  final TextEditingController heightController;
  final TextEditingController densityController;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: .start,
      children: [
        Text(
          "Custom Display Settings",
          style: Theme.of(context).textTheme.labelLarge,
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: NumberField(
                controller: widthController,
                label: "Width (px)",
                hint: "1080",
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: NumberField(
                controller: heightController,
                label: "Height (px)",
                hint: "1920",
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: NumberField(
                controller: densityController,
                label: "Density (dpi)",
                hint: "420",
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Digits-only text field that requires a positive integer.
class NumberField extends StatelessWidget {
  const NumberField({
    super.key,
    required this.controller,
    required this.label,
    required this.hint,
  });

  final TextEditingController controller;
  final String label;
  final String hint;

  @override
  Widget build(BuildContext context) {
    return TextFormField(
      controller: controller,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        border: const OutlineInputBorder(),
      ),
      keyboardType: TextInputType.number,
      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
      validator: (v) {
        final n = int.tryParse(v ?? "");
        if (n == null || n <= 0) return "Enter a positive integer.";
        return null;
      },
    );
  }
}
