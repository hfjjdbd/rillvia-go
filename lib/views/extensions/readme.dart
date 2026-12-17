part of 'extensions.dart';

class _Readme extends StatefulWidget {
  final _Item item;
  final ExtensionInstaller installer;
  const _Readme(this.item, this.installer, {super.key});
  @override
  State<_Readme> createState() => _ReadmeState();
}

class _ReadmeState extends State<_Readme> {
  late final contents = _load();

  Future<String> _load() async {
    final item = widget.item;
    final url = item.offer?.readmeUrl;
    if (url != null) return utf8.decode(await widget.installer.fetchAsset(url));
    if (item.offer != null) return '';
    final m = item.local?.manifest;
    if (m == null || m.readme == null) {
      return '';
    }
    return utf8.decode(widget.installer.readAsset(m));
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<String>(
    future: contents,
    builder: (context, snapshot) {
      if (snapshot.hasError) {
        return const SliverToBoxAdapter(child: Text('README 读取失败，请检查来源或文件大小。'));
      }
      if (!snapshot.hasData) {
        return const SliverToBoxAdapter(child: LinearProgressIndicator());
      }
      final text = snapshot.requireData.trim();
      if (text.isEmpty) {
        return const SliverToBoxAdapter(child: Text('此扩展未提供 README'));
      }
      return _Markdown(text);
    },
  );
}

class _Guide extends StatelessWidget {
  const _Guide();
  @override
  Widget build(BuildContext context) => const _Panel(
    title: '扩展开发指南',
    child: CustomScrollView(
      slivers: [
        SliverPadding(
          padding: figureCardPadding,
          sliver: _Markdown(r'''
## 最小扩展包

将以下文件放在同一个目录。压缩为 ZIP 时保留相对路径。

```
manifest.json
dist/index.js
README.md
```

### manifest.json

```json
{
  "id": "org.example.demo",
  "name": "示例",
  "version": "1.0.0",
  "apiVersion": "1",
  "entry": "dist/index.js",
  "description": "在概览显示问候",
  "permissions": ["ui:dashboard_card"]
}
```

### dist/index.js

```js
function onRenderCard(ctx) {
  return { title: "你好", metrics: [] };
}
```

## 权限与接入

- `ui:dashboard_card` 允许 onRenderCard 返回卡片数据。
- `profile:read_meta` 提供脱敏的配置摘要。
- `profile:patch` 允许 onProfileBuild 返回规则、组或 DNS 补丁。
- `storage:kv` 提供扩展独立存储。
- `core:probe_egress` 允许在 onAction 中请求出口查询。
- `core:probe_services` 仅允许检查 13 项固定服务模板。
- `core:probe_ip_quality` 允许按实测出口去重查询六个 HTTPS 来源。

按需声明 settings 和 actions。README 与 PNG 或 SVG 图标分别限 256 KiB，路径使用正斜线。

## 安装与分发

1. 通过安装入口导入目录，核对授权后查看状态与日志。
2. 将 ZIP 作为 GitHub Release 附件发布，可通过仓库或附件地址安装。
3. 在 HTTPS JSON 索引中填写标识、作者、版本、权限、仓库、下载地址及 ZIP 的 SHA-256。可用 readmeUrl 和 iconUrl 补充介绍和图标。
'''),
        ),
      ],
    ),
  );
}

typedef _Block = ({String text, int level});
Iterable<_Block> _blocks(String input) sync* {
  StringBuffer? code;
  final heading = RegExp(r'^(#{1,3})\s+');
  final bullet = RegExp(r'^[-*+]\s+');
  for (final raw in const LineSplitter().convert(input)) {
    final line = raw.trim();
    if (line.startsWith('```')) {
      if (code == null) {
        code = StringBuffer();
      } else {
        yield (text: code.toString().trimRight(), level: -1);
        code = null;
      }
    } else if (code != null) {
      code.writeln(raw);
    } else if (line.isNotEmpty) {
      final title = heading.firstMatch(line);
      if (title != null) {
        yield (text: line.substring(title.end), level: title[1]!.length);
      } else if (line == '---' || line == '***' || line == '___') {
        yield (text: '', level: -2);
      } else {
        yield (text: line.replaceFirst(bullet, '• '), level: 0);
      }
    }
  }
  if (code != null) yield (text: code.toString(), level: -1);
}

// 仅解析文本、代码和用户主动点击的 HTTPS 链接。不加载 HTML 或 Markdown 图片。
class _Markdown extends StatefulWidget {
  final String source;
  const _Markdown(this.source);
  @override
  State<_Markdown> createState() => _MarkdownState();
}

class _MarkdownState extends State<_Markdown> {
  late final blocks = _blocks(widget.source).toList();
  static final inline = RegExp(
    r'`([^`]+)`|\[([^\[\]]{1,256})\]\((https://[^\s()]{1,2048})\)',
  );
  Widget _line(BuildContext context, _Block block) {
    final text = block.text;
    final scheme = context.colorScheme;
    final style = switch (block.level) {
      1 => AppTextStyle.title2,
      2 => AppTextStyle.title3,
      3 => AppTextStyle.headline,
      _ => AppTextStyle.subheadline,
    }.of(context, emphasized: block.level > 0);
    final mono = AppTextStyle.footnote
        .of(context)
        .copyWith(
          fontFamily: Platform.isWindows ? 'Consolas' : 'monospace',
          backgroundColor: scheme.surfaceContainerHighest,
        );
    if (block.level == -2) return const Divider();
    if (block.level == -1) {
      return Container(
        padding: figureCardPadding,
        decoration: ShapeDecoration(
          shape: AppShape.sm,
          color: scheme.surfaceContainerHighest,
        ),
        child: Text(text, style: mono),
      );
    }
    final spans = <InlineSpan>[];
    var start = 0;
    for (final match in inline.allMatches(text)) {
      if (match.start > start) {
        spans.add(TextSpan(text: text.substring(start, match.start)));
      }
      if (match[1] != null) {
        spans.add(TextSpan(text: match[1], style: mono));
      } else {
        try {
          final uri = webUrl(match[3]);
          spans.add(
            WidgetSpan(
              alignment: PlaceholderAlignment.middle,
              child: HoverTooltip(
                message: uri.toString(),
                child: TextButton(
                  onPressed: () => _open(context, uri),
                  child: Text(match[2]!),
                ),
              ),
            ),
          );
        } on FormatException {
          spans.add(TextSpan(text: match[0]));
        }
      }
      start = match.end;
    }
    if (spans.isEmpty) return Text(text, style: style);
    spans.add(TextSpan(text: text.substring(start)));
    return Text.rich(TextSpan(children: spans), style: style);
  }

  @override
  Widget build(BuildContext context) => SliverPrismList(
    itemCount: blocks.length,
    itemBuilder: (context, index) {
      final block = blocks[index];
      return Padding(
        padding: EdgeInsets.only(
          top: block.level > 0 ? infoSectionContentGap : 0,
          bottom: infoSectionContentGap,
        ),
        child: _line(context, block),
      );
    },
  );
}
