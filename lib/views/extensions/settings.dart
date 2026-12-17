part of 'extensions.dart';

class ExtensionSettingsPage extends StatefulWidget {
  final ExtensionManifest manifest;
  final Map<String, dynamic> initial;
  const ExtensionSettingsPage(this.manifest, this.initial, {super.key});
  @override
  State<ExtensionSettingsPage> createState() => _ExtensionSettingsPageState();
}

class _ExtensionSettingsPageState extends State<ExtensionSettingsPage> {
  Map<String, dynamic> _defaults() => {
    for (final f in widget.manifest.settings)
      if (f.defaultValue != null)
        f.key: f.defaultValue
      else if (f.required && f.type == 'boolean')
        f.key: false,
  };

  late Map<String, dynamic> draft = {..._defaults(), ...widget.initial};
  final _inputs = <String, TextEditingController>{};
  final _visible = <String>{};
  final _errors = <String, String>{};
  String? error;

  @override
  void dispose() {
    for (final input in _inputs.values) {
      input.dispose();
    }
    super.dispose();
  }

  TextEditingController _input(ExtensionSettingField f) => _inputs.putIfAbsent(
    f.key,
    () => TextEditingController(
      text: f.type == 'string_list' ? '' : draft[f.key]?.toString(),
    ),
  );

  void _reset() => setState(() {
    draft = _defaults();
    for (final f in widget.manifest.settings) {
      _inputs[f.key]?.text = f.type == 'string_list'
          ? ''
          : draft[f.key]?.toString() ?? '';
    }
    _errors.clear();
    _visible.clear();
    error = null;
  });

  void _validate(ExtensionSettingField f) {
    _errors.remove(f.key);
    if (!draft.containsKey(f.key) && !f.required) return;
    try {
      f.validate(draft[f.key]);
    } on FormatException {
      _errors[f.key] = switch (f.type) {
        'number' => '请输入有效数字（${f.min ?? "不限"} 至 ${f.max ?? "不限"}）',
        'select' || 'multi_select' => '请选择选项',
        'string_list' => '请至少添加一项',
        _ => '请输入有效内容',
      };
    }
  }

  void _update(ExtensionSettingField f, Object? value) => setState(() {
    draft[f.key] = value;
    error = null;
    _validate(f);
  });

  void _add(ExtensionSettingField f) {
    final input = _input(f);
    final text = input.text.trim();
    if (text.isEmpty) return;
    _update(f, [...?draft[f.key] as List?, text]);
    input.clear();
  }

  void _save() {
    for (final f in widget.manifest.settings) {
      if (f.type == 'string_list' && _inputs.containsKey(f.key)) _add(f);
      _validate(f);
    }
    if (_errors.isNotEmpty) {
      final first = widget.manifest.settings.firstWhere(
        (f) => _errors.containsKey(f.key),
      );
      setState(() => error = '${first.label} · ${_errors[first.key]}');
      return;
    }
    try {
      final values = widget.manifest.resolveWithDefaults(draft);
      Navigator.of(context).pop(values);
    } on FormatException catch (e) {
      setState(() => error = e.message);
    }
  }

  Widget _textField(ExtensionSettingField f) {
    final scheme = Theme.of(context).colorScheme;
    final number = f.type == 'number';
    final hidden = f.secret && !_visible.contains(f.key);
    final lines = f.multiline ? 3 : 1;
    const border = AppInputBorder(borderRadius: AppRadius.sm);
    return TextField(
      key: ValueKey('input-${f.key}'),
      controller: _input(f),
      style: AppTextStyle.subheadline.of(context),
      minLines: lines,
      maxLines: lines,
      obscureText: hidden,
      autocorrect: false,
      enableSuggestions: !f.secret,
      enableIMEPersonalizedLearning: !f.secret,
      keyboardType: number
          ? const TextInputType.numberWithOptions(signed: true, decimal: true)
          : f.multiline
          ? TextInputType.multiline
          : TextInputType.text,
      decoration: InputDecoration(
        hintText: f.placeholder,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 11,
          vertical: 10,
        ),
        filled: true,
        fillColor: scheme.surfaceContainerLowest,
        border: border,
        enabledBorder: border.copyWith(
          borderSide: BorderSide(color: scheme.outlineVariant),
        ),
        errorText: _errors[f.key],
        suffixIconConstraints: const BoxConstraints.tightFor(
          width: 36,
          height: 34,
        ),
        suffixIcon: f.secret
            ? _button(
                hidden ? '显示内容' : '隐藏内容',
                hidden ? AppGlyphs.eye : AppGlyphs.eyeOff,
                () => setState(() {
                  if (!_visible.remove(f.key)) _visible.add(f.key);
                }),
              )
            : null,
      ),
      onChanged: (text) => _update(f, number ? num.tryParse(text) : text),
    );
  }

  Widget _tags(ExtensionSettingField f, List<String> values) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 4, 4, 4),
      decoration: ShapeDecoration(
        shape: AppShape.sm.copyWith(
          side: BorderSide(color: scheme.outlineVariant),
        ),
        color: scheme.surfaceContainerLowest,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6,
        children: [
          if (values.isNotEmpty)
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final (i, text) in values.indexed)
                  Chip(
                    label: text,
                    onDeleted: () => _update(f, [...values]..removeAt(i)),
                  ),
              ],
            ),
          Row(
            key: ValueKey('add-${f.key}'),
            children: [
              Expanded(
                child: TextField(
                  key: ValueKey('input-${f.key}'),
                  controller: _input(f),
                  style: AppTextStyle.subheadline.of(context),
                  autocorrect: false,
                  decoration: InputDecoration.collapsed(
                    hintText: f.placeholder ?? '输入后按回车添加',
                  ),
                  onEditingComplete: () {},
                  onSubmitted: (_) => _add(f),
                ),
              ),
              _button('添加${f.label}', AppGlyphs.addCircle, () => _add(f)),
            ],
          ),
        ],
      ),
    );
  }

  Widget _control(ExtensionSettingField f) {
    final scheme = Theme.of(context).colorScheme;
    final value = draft[f.key];
    final values = value is List ? List<String>.from(value) : <String>[];
    switch (f.type) {
      case 'select':
        return PopupAnchor(
          targetBuilder: (open) => PressSurface(
            onPressed: open,
            fill: scheme.surfaceContainerLowest,
            shape: AppShape.sm,
            side: BorderSide(color: scheme.outlineVariant),
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    value as String? ?? f.placeholder ?? '请选择',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTextStyle.subheadline
                        .of(context)
                        .copyWith(
                          color: value == null
                              ? scheme.onSurfaceVariant
                              : scheme.onSurface,
                        ),
                  ),
                ),
                GlyphIcon(
                  AppGlyphs.chevronDown,
                  size: 16,
                  color: scheme.onSurfaceVariant,
                ),
              ],
            ),
          ),
          popupBuilder: (_) => PopupMenu(
            items: [
              for (final option in f.options)
                PopupMenuItem(
                  label: option,
                  checked: value == option,
                  onPressed: () => _update(f, option),
                ),
            ],
          ),
        );
      case 'multi_select':
        return Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final option in f.options)
              _FilterChip(
                label: option,
                selected: values.contains(option),
                onSelected: (selected) => _update(f, [
                  ...values.where((v) => v != option),
                  if (selected) option,
                ]),
              ),
          ],
        );
      case 'string_list':
        return _tags(f, values);
      default:
        return _textField(f);
    }
  }

  Widget _field(ExtensionSettingField f) {
    final scheme = Theme.of(context).colorScheme;
    final title = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 3,
      children: [
        Text(
          f.label,
          style: AppTextStyle.subheadline.of(context, emphasized: true),
        ),
        if (f.description case final description?)
          Text(
            description,
            style: AppTextStyle.footnote
                .of(context)
                .copyWith(color: scheme.onSurfaceVariant),
          ),
      ],
    );
    if (f.type == 'boolean') {
      return Row(
        spacing: 10,
        children: [
          Expanded(child: title),
          Switch(
            value: draft[f.key] == true,
            semanticLabel: f.label,
            onChanged: (v) => _update(f, v),
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6,
      children: [
        title,
        _control(f),
        if (f.type != 'string' && f.type != 'number' && _errors[f.key] != null)
          Text(
            _errors[f.key]!,
            style: AppTextStyle.footnote
                .of(context)
                .copyWith(color: scheme.error),
          ),
      ],
    );
  }

  Iterable<Widget> _fields() sync* {
    String? previous;
    for (final (i, f) in widget.manifest.settings.indexed) {
      if (f.section != null && f.section != previous) {
        yield Padding(
          padding: EdgeInsets.only(top: i == 0 ? 0 : 20, bottom: 8),
          child: Text(
            f.section!,
            style: AppTextStyle.footnote
                .of(context, emphasized: true)
                .copyWith(color: Theme.of(context).colorScheme.primary),
          ),
        );
      } else if (i > 0) {
        yield const SizedBox(height: 14);
      }
      yield _field(f);
      previous = f.section;
    }
  }

  @override
  Widget build(BuildContext context) => _Panel(
    title: '${widget.manifest.name} · 设置',
    footer: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Divider(height: 1),
        if (error != null)
          Text(
            error!,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: context.colorScheme.error),
          ),
        Padding(
          padding: figureCardPadding,
          child: Row(
            children: [
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    onPressed: _reset,
                    child: const Text('重置默认'),
                  ),
                ),
              ),
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('取消'),
              ),
              FilledButton(onPressed: _save, child: const Text('保存')),
            ],
          ),
        ),
      ],
    ),
    child: ListView(
      padding: figureCardPadding,
      children: [
        if (widget.manifest.settings.isEmpty) const Text('此扩展没有设置项'),
        ..._fields(),
      ],
    ),
  );
}

/// 用 Prism 的按压、焦点和选中语义，勾号让选择状态不依赖颜色。
class _FilterChip extends StatelessWidget {
  final String label;
  final bool selected;
  final ValueChanged<bool> onSelected;

  const _FilterChip({
    required this.label,
    required this.selected,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final foreground = selected ? scheme.onPrimaryContainer : scheme.onSurface;
    return PressSurface(
      selected: selected,
      onPressed: () => onSelected(!selected),
      shape: AppShape.sm,
      side: selected
          ? BorderSide.none
          : BorderSide(color: scheme.outlineVariant),
      fill: selected ? scheme.primaryContainer : scheme.surfaceContainerLowest,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4,
        children: [
          if (selected) GlyphIcon(AppGlyphs.check, size: 15, color: foreground),
          Flexible(
            child: Text(
              label,
              style: AppTextStyle.footnote
                  .of(context)
                  .copyWith(color: foreground),
            ),
          ),
        ],
      ),
    );
  }
}
