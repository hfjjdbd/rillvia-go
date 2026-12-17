import 'manifest.dart';
import 'profile_patch.dart';
import 'validation.dart';

final class ExtensionTable {
  final List<String> columns;
  final List<List<String>> rows = [];
  ExtensionTable(Json data)
    : columns = array(
        data['columns'],
        'columns',
      ).map((v) => boundedText(v, 'column', 48)).toList() {
    only(data, 'columns rows');
    final values = array(data['rows'], 'rows');
    check(
      columns.isNotEmpty && columns.length <= 4 && values.length <= 100,
      'table',
    );
    for (final row in values) {
      final cells = array(row, 'row');
      check(cells.length == columns.length, 'row');
      rows.add([
        for (final cell in cells)
          cell == '' ? '' : boundedText(cell, 'cell', 128),
      ]);
    }
  }
}

final class ExtensionCardModel {
  final List<
    ({
      String label,
      String usedText,
      String limitText,
      double ratio,
      String tone,
    })
  >
  bars = [];
  final ExtensionTable? table;
  final String title, badgeTone;
  final String? subtitle, badgeText;
  final List<({String label, String value})> metrics;
  final List<String> actions;

  ExtensionCardModel.fromJson(Json data, ExtensionManifest manifest)
    : table = data.containsKey('table')
          ? ExtensionTable(object(data['table']))
          : null,
      title = boundedText(data['title'], 'title', 80),
      subtitle = data.containsKey('subtitle')
          ? boundedText(data['subtitle'], 'subtitle', 240)
          : null,
      badgeText = data.containsKey('badgeText')
          ? boundedText(data['badgeText'], 'badgeText', 32)
          : null,
      badgeTone = optional(data, 'badgeTone') ?? 'neutral',
      metrics = [],
      actions = [] {
    only(data, 'title subtitle badgeText badgeTone metrics actions table bars');
    final items = array(data['bars'] ?? [], 'bars');
    check(items.length <= 8, 'bars');
    for (final item in items) {
      final b = object(item);
      only(b, 'label usedText limitText ratio tone');
      final ratio = typed<num>(b['ratio'], 'ratio');
      final tone = text(b['tone'], 'tone');
      check(
        ratio >= 0 &&
            ratio <= 1 &&
            {'neutral', 'success', 'warning', 'error'}.contains(tone),
        'bar',
      );
      bars.add((
        label: boundedText(b['label'], 'label', 48),
        usedText: boundedText(b['usedText'], 'usedText', 48),
        limitText: boundedText(b['limitText'], 'limitText', 48),
        ratio: ratio.toDouble(),
        tone: tone,
      ));
    }
    check(
      {'neutral', 'success', 'warning', 'error'}.contains(badgeTone),
      'badgeTone',
    );
    if (data.containsKey('metrics')) {
      final list = array(data['metrics'], 'metrics');
      check(list.length <= 6, 'metrics');
      for (final item in list) {
        final m = object(item);
        only(m, 'label value');
        metrics.add((
          label: boundedText(m['label'], 'label', 48),
          value: boundedText(m['value'], 'value', 96),
        ));
      }
    }
    if (data.containsKey('actions')) {
      for (final item in array(data['actions'], 'actions')) {
        final id = boundedText(item, 'actionId', 128);
        check(
          !actions.contains(id) && manifest.actions.any((a) => a.id == id),
          'actionId',
        );
        actions.add(id);
      }
    }
  }
}
