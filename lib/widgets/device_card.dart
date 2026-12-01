import "package:flutter/material.dart";

import "package:flavd/models/avd_device.dart";

/// Card widget representing a single AVD in the device list.
class DeviceCard extends StatelessWidget {
  const DeviceCard({
    super.key,
    required this.device,
    required this.onStart,
    required this.onColdBoot,
    required this.onStartHeadless,
    required this.onStop,
    required this.onEdit,
    required this.onDelete,
    this.onEditCamera,
  });

  final AvdDevice device;
  final VoidCallback onStart;
  final VoidCallback onColdBoot;
  final VoidCallback onStartHeadless;
  final VoidCallback onStop;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final VoidCallback? onEditCamera;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Card(
      elevation: 1,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            // Status indicator + icon.
            _StatusIndicator(isRunning: device.isRunning),
            const SizedBox(width: 14),

            // Device info.
            Expanded(
              child: Column(
                crossAxisAlignment: .start,
                children: [
                  Text(
                    device.name,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                    overflow: .ellipsis,
                  ),
                  const SizedBox(height: 2),
                  _buildSubtitle(context),
                ],
              ),
            ),

            // Actions.
            Row(
              mainAxisSize: .min,
              children: [
                if (device.isRunning)
                  _ActionButton(
                    icon: Icons.stop_circle_outlined,
                    tooltip: "Stop emulator",
                    color: colorScheme.error,
                    onPressed: onStop,
                  )
                else
                  _StartMenuButton(
                    color: colorScheme.primary,
                    onStart: onStart,
                    onColdBoot: onColdBoot,
                    onStartHeadless: onStartHeadless,
                  ),
                const SizedBox(width: 4),
                if (onEditCamera != null)
                  _ActionButton(
                    icon: Icons.camera_alt_outlined,
                    tooltip: "Edit cameras",
                    color: colorScheme.onSurfaceVariant,
                    onPressed: onEditCamera!,
                  ),
                const SizedBox(width: 4),
                _ActionButton(
                  icon: Icons.edit_outlined,
                  tooltip: device.isRunning
                      ? "Stop the emulator to edit"
                      : "Edit AVD",
                  color: colorScheme.onSurfaceVariant,
                  onPressed: device.isRunning ? null : onEdit,
                ),
                const SizedBox(width: 4),
                _ActionButton(
                  icon: Icons.delete_outline,
                  tooltip: "Delete AVD",
                  color: colorScheme.onSurfaceVariant,
                  onPressed: onDelete,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSubtitle(BuildContext context) {
    final parts = <String>[];
    if (device.basedOn != null) parts.add(device.basedOn!);
    if (device.tagAbi != null) parts.add(device.tagAbi!);
    if (parts.isEmpty && device.target != null) parts.add(device.target!);

    if (parts.isEmpty) {
      return const SizedBox.shrink();
    }

    return Text(
      parts.join("  ·  "),
      style: Theme.of(context).textTheme.bodySmall?.copyWith(
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
      overflow: .ellipsis,
    );
  }
}

// ---------------------------------------------------------------------------

class _StatusIndicator extends StatelessWidget {
  const _StatusIndicator({required this.isRunning});

  final bool isRunning;

  @override
  Widget build(BuildContext context) {
    final color = isRunning
        ? const Color(0xFF4CAF50) // green
        : Theme.of(context).colorScheme.outlineVariant;

    return Stack(
      alignment: Alignment.center,
      children: [
        Icon(
          isRunning ? Icons.smartphone : Icons.smartphone_outlined,
          size: 36,
          color: color,
        ),
        if (isRunning)
          Positioned(
            right: 0,
            bottom: 0,
            child: Container(
              width: 10,
              height: 10,
              decoration: BoxDecoration(
                color: const Color(0xFF4CAF50),
                shape: .circle,
                border: Border.all(
                  color: Theme.of(context).colorScheme.surface,
                  width: 1.5,
                ),
              ),
            ),
          ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------

class _ActionButton extends StatelessWidget {
  const _ActionButton({
    required this.icon,
    required this.tooltip,
    required this.color,
    required this.onPressed,
  });

  final IconData icon;
  final String tooltip;
  final Color color;

  /// Null disables the button.
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      icon: Icon(icon, color: color),
      tooltip: tooltip,
      onPressed: onPressed,
    );
  }
}

// ---------------------------------------------------------------------------

enum _StartOption { start, coldBoot, headless }

class _StartMenuButton extends StatelessWidget {
  const _StartMenuButton({
    required this.color,
    required this.onStart,
    required this.onColdBoot,
    required this.onStartHeadless,
  });

  final Color color;
  final VoidCallback onStart;
  final VoidCallback onColdBoot;
  final VoidCallback onStartHeadless;

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<_StartOption>(
      icon: Icon(Icons.play_circle_outline, color: color),
      tooltip: "Start emulator",
      onSelected: (option) {
        switch (option) {
          case _StartOption.start:
            onStart();
          case _StartOption.coldBoot:
            onColdBoot();
          case _StartOption.headless:
            onStartHeadless();
        }
      },
      itemBuilder: (_) => const [
        PopupMenuItem(
          value: _StartOption.start,
          child: ListTile(
            leading: Icon(Icons.play_arrow),
            title: Text("Start"),
            dense: true,
            contentPadding: EdgeInsets.zero,
          ),
        ),
        PopupMenuItem(
          value: _StartOption.coldBoot,
          child: ListTile(
            leading: Icon(Icons.restart_alt),
            title: Text("Cold Boot"),
            dense: true,
            contentPadding: EdgeInsets.zero,
          ),
        ),
        PopupMenuItem(
          value: _StartOption.headless,
          child: ListTile(
            leading: Icon(Icons.visibility_off_outlined),
            title: Text("Start Headless"),
            dense: true,
            contentPadding: EdgeInsets.zero,
          ),
        ),
      ],
    );
  }
}
