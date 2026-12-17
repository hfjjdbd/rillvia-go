# 汐径 Go · M2 扩展页对照表

## 先看样板
- 列表卡片看 `lib/views/profiles/profiles.dart` 的 `_ProfilesGrid` 和 `ProfileItem`，沿用 Card 层级、响应式列宽和状态标记。
- 分区看 `lib/views/tools.dart` 的 `ToolsView`，沿用 `sheetScrollController`、`generateSection`、`ListItem.open`。
- 表单看 `lib/views/config/general.dart` 的 `GeneralView` 和 `DelayTestTimeoutItem`，对照开关、选项和输入校验。

## 组件与主题
- 从 `plugins/prism_ui/lib/prism_ui.dart` 查导出，卡片和列表行见同目录 `card.dart`、`list_row.dart`，间距见 `metrics.dart`。
- `context.dart` 的 `context.colorScheme` 对应 `Theme.of(context).colorScheme`，主题定义见 `theme_data.dart`、`color_scheme.dart`。
- 正文用 `onSurface`，辅助文字用 `onSurfaceVariant`，强调色用 `primary`，状态底色参考 `_GroupsCountChip`。
- 行与图标复用 `lib/ui/list_item.dart`、`lib/ui/icons/`，页面容器参考 `lib/ui/scaffold/`。
- 复用 `lib/widgets/config_item.dart` 中的 ConfigToggleItem、ConfigOptionsItem、ConfigTextItem，扩展设置用独立状态。

## 导航验收
- 在 `lib/enum/enum.dart` 的 PageLabel 中于 tools 前加 extensions，补齐本地化标签。
- 在 `lib/views/navigation.dart` 将「扩展」NavigationItem 插在 `PageLabel.tools` 正上方，沿用 desktop 和 mobile 两种模式。
- 在 `lib/providers/state/navigation.dart` 核对 navigationItemsState、currentNavigationItemsState 的宽度过滤及 shownPageLabelOf 回退，检查日志开关两种状态。

## 盲审硬约束
1. 优先复用已有组件，先对照同类页面再增加封装。
2. 禁止硬编码 `Color(0x...)`，禁止随意指定圆角和阴影。
3. 同尺寸截取明暗双模式，与样板逐项对照间距、文字层级、状态色和交互反馈。
