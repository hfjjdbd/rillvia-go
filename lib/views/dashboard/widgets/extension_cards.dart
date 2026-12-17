import 'package:fl_clash/extensions/manifest.dart';
import 'package:fl_clash/providers/extensions.dart';
import 'package:fl_clash/views/extensions/extensions.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'card.dart';

class ExtensionCards extends ConsumerWidget {
  final double gap;
  final EdgeInsetsGeometry? padding;
  const ExtensionCards({super.key, required this.gap, this.padding});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final controller = ref.watch(extensionsProvider).value;
    if (controller == null || controller.paused) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        if (controller.cards.isEmpty) return const SizedBox.shrink();
        final cards = <Widget>[];
        try {
          for (final e in controller.installer.registry.activeExtensions) {
            final m = e.manifest;
            final model = controller.cards[m.id];
            if (model == null ||
                !e.grantedPermissions.contains(
                  ExtensionPermission.uiDashboardCard,
                )) {
              continue;
            }
            cards.add(
              DashboardCard(
                child: ExtensionStatus(model, m, controller, dashboard: true),
              ),
            );
          }
        } catch (_) {
          return const SizedBox.shrink();
        }
        if (cards.isEmpty) return const SizedBox.shrink();
        return Padding(
          padding: padding ?? EdgeInsets.only(top: gap),
          child: LayoutBuilder(
            builder: (context, box) {
              final columns = box.maxWidth >= 640 && cards.length > 1 ? 2 : 1;
              final width = (box.maxWidth - gap * (columns - 1)) / columns;
              return Wrap(
                spacing: gap,
                runSpacing: gap,
                children: [
                  for (final card in cards) SizedBox(width: width, child: card),
                ],
              );
            },
          ),
        );
      },
    );
  }
}
