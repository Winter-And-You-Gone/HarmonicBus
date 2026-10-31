import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/app_theme.dart';
import '../theme/generated/tokens.g.dart';
import '../theme/metrics.dart';
import '../theme/palette.dart';
import 'hb_control.dart';

/// 一个可选项。[enabled] 为 false 时不可点、键盘导航会跳过。
class HbSelectOption<T> {
  const HbSelectOption({
    required this.value,
    required this.label,
    this.enabled = true,
  });

  final T value;
  final String label;
  final bool enabled;
}

/// ZCode 风格下拉框（像素级复刻）。
///
/// 为什么不用 Material 的 DropdownButton / DropdownMenu / MenuAnchor：
/// 这三者都把"长什么样"写死在渲染管线里，令牌只能改其中一部分——
///
/// * [DropdownButton] 的菜单是 `_DropdownRoute`，宽高、圆角、阴影、行高都由
///   路由自己算，连 hover 都没有；桌面端的语义与 ZCode 完全不同。
/// * [MenuAnchor] 的弹层是一块带 elevation 的 `Material` + `MenuItemButton`，
///   自带最小尺寸、水平内边距、墨水扩散（InkSparkle）、`focusColor` 焦点环、
///   200ms 淡入；ZCode 的 `shadow-md` 是 CSS 两层投影、项高由行高撑开、
///   悬停只有一层 `bg-menu-hover` 平涂、动画是 100ms `zoom-in-95`。
/// * 二者都要求触发器复用 `InputDecorator` 才能"看起来像输入框"，而
///   `InputDecorator` 的 `contentPadding`、suffix 约束、`isDense` 会二次
///   分配内边距，导致 `pl-3 / pr-2` 永远对不上。
///
/// 所以这里改成完全自绘：触发器是普通 `Container`，弹层是 `OverlayEntry` +
/// [CompositedTransformFollower]（跟随触发器移动/滚动，不参与布局），选项
/// 是普通 `Row`，所有数值来自 `ui-contract/tokens.json` 的 `select.*`。
class HbSelect<T> extends StatefulWidget {
  const HbSelect({
    super.key,
    this.fieldKey,
    this.label = '',
    required this.options,
    required this.value,
    required this.onChanged,
    this.enabled = true,
    this.placeholder = '',
  });

  /// 挂在触发器上（测试用它定位与点击）。
  final Key? fieldKey;

  /// 字段标签。非空时显示在框外上方一行。
  final String label;

  final List<HbSelectOption<T>> options;
  final T? value;
  final ValueChanged<T> onChanged;
  final bool enabled;

  /// 没有匹配项时触发器显示的文字。
  final String placeholder;

  @override
  State<HbSelect<T>> createState() => _HbSelectState<T>();
}

class _HbSelectState<T> extends State<HbSelect<T>> with WidgetsBindingObserver {
  /// 触发器与弹层共用的锚点。弹层通过它跟随触发器（滚动/移动都不飘）。
  final LayerLink _link = LayerLink();

  /// 触发器自身的 RenderBox，用来量宽度和判断上/下方向。
  final GlobalKey _triggerKey = GlobalKey();

  /// 触发器持有键盘焦点：所有键都从它进来，弹层本身不可聚焦。
  final FocusNode _focusNode = FocusNode(debugLabel: 'HbSelect');

  final ScrollController _scroll = ScrollController();

  /// 触发器与弹层同属一个 TapRegion 组：点它们之外的地方就关闭。
  final Object _tapGroup = Object();

  OverlayEntry? _entry;
  bool _open = false;
  bool _hovered = false;
  bool _buttonFocused = false;

  /// 高亮项（ZCode 的 `data-highlighted`）：鼠标悬停与键盘选择共用同一个
  /// 状态，所以任何时刻最多只有一行灰底。
  ///
  /// **展开时是 -1（无高亮）**：ZCode 的 item-aligned 面板会盖住触发器，
  /// 若一打开就把选中项点亮，看起来像输入框自己变灰了。选中只由右侧勾表达。
  int _highlight = 0;

  /// 面板相对触发器顶边的位移（item-aligned：负值代表向上盖住触发器）。
  double _panelTopDelta = 0;

  /// 打开时列表要滚到的位置，让选中项落在面板顶端那一行。
  double _initialScroll = 0;

  double _panelMaxHeight = TokSelect.panelMaxHeight;
  double _triggerWidth = 0;

  /// 首字母跳转（ZCode/radix 的 typeahead）：连续输入的字符在 500ms 内累积。
  String _typeBuffer = '';
  Timer? _typeTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _focusNode.addListener(_onFocusChanged);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _focusNode.removeListener(_onFocusChanged);
    _focusNode.dispose();
    _removeEntry();
    _scroll.dispose();
    _typeTimer?.cancel();
    super.dispose();
  }

  /// 窗口尺寸/DPI 变化时弹层不会自动重排（Overlay 位置是插入时算的），
  /// 直接关掉比让它停在错误位置更符合桌面软件的直觉。
  @override
  void didChangeMetrics() {
    if (_open) _close(restoreFocus: false);
  }

  void _onFocusChanged() {
    if (_buttonFocused != _focusNode.hasFocus) {
      setState(() => _buttonFocused = _focusNode.hasFocus);
    }
  }

  // ---------------------------------------------------------------- 数据

  int get _selectedIndex =>
      widget.options.indexWhere((option) => option.value == widget.value);

  HbSelectOption<T>? get _current {
    final index = _selectedIndex;
    return index < 0 ? null : widget.options[index];
  }

  double _itemHeight(HbMetrics metrics) {
    // ZCode 的选项是 min-h-7(28) + py-1(4×2) + text-ui-base/relaxed(14×1.625)，
    // 真正撑开高度的是行高，不是 min-height；这里按同一公式算，别写死 28。
    final text = metrics.selectItemFont * TokSelect.itemLineHeight;
    return math.max(metrics.selectItemMinHeight, text + TokSelect.itemPadY * 2);
  }

  double _itemExtent(HbMetrics metrics) =>
      _itemHeight(metrics) + TokSelect.itemGap;

  /// 面板内容总高 = 每行 extent（含该行的 bottom gap）× 数量 + 上下内边距。
  ///
  /// 注意**不要**再减掉最后一行下面的 gap：现在每一行都带同样的 gap（否则
  /// 最后一行会被 itemExtent 撑高 2px，文字位置与其它行不同），所以内容高度
  /// 就是 count×extent。
  double _contentHeight(HbMetrics metrics) {
    final count = widget.options.length;
    if (count == 0) return 0;
    return count * _itemExtent(metrics) + TokSelect.panelPad * 2;
  }

  // ---------------------------------------------------------------- 展开/收起

  void _toggle() {
    if (_open) {
      _close();
    } else {
      _openPanel();
    }
  }

  void _openPanel() {
    if (_open || !widget.enabled || widget.options.isEmpty) return;

    final box = _triggerKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;

    final overlay = Overlay.of(context, rootOverlay: true);
    final metrics = HbMetrics.of(context);
    final screen = MediaQuery.sizeOf(context);
    final origin = box.localToGlobal(Offset.zero);

    // ZCode 的 SelectContent 默认 position="item-aligned"：面板**盖住触发器**
    // 展开，并且把「当前选中项」正好压在触发器那一行上——选中项前面的选项
    // 因此露在触发器上方，后面的在下方。这和 popper（挂在下方）是两种观感，
    // 参考截图里的样子是前者。
    //
    // 实现：先算内容总高与可视高，再把列表滚到让选中项落在面板顶端，
    // 最后把整个面板上移，使那一行与触发器顶边对齐。
    const border = 1.0;
    const pad = TokSelect.panelPad;
    final contentHeight = _contentHeight(metrics); // 选项 + 上下内边距
    final extent = _itemExtent(metrics);
    final maxOuter = math.max(
      96.0,
      math.min(
        TokSelect.panelMaxHeight,
        screen.height - TokSelect.panelEdgeMargin * 2,
      ),
    );
    // 面板外高 = 内容高 + 2px 描边；超出上限就截断，内部改为滚动。
    final panelOuter = math.min(contentHeight + border * 2, maxOuter);
    // ListView 真正能用的高度（扣掉描边与内边距）。
    final viewport = math.max(0.0, panelOuter - border * 2 - pad * 2);
    // 内容里可滚动的量 = 选项总高 − 视口高。
    final itemsHeight = contentHeight - pad * 2;
    final maxScroll = math.max(0.0, itemsHeight - viewport);

    final selected = _selectedIndex;
    final anchorIndex = selected >= 0 ? selected : 0;
    // 把选中项滚到视口顶端（再夹到合法滚动范围）。
    _initialScroll = (anchorIndex * extent).clamp(0.0, maxScroll);
    // 选中项在面板内部的可视纵坐标（含描边与内边距，滚动之后）。
    final itemTopInside = border + pad + anchorIndex * extent - _initialScroll;

    // 关键：让「选中项的 Text 矩形」与「触发器 Text 矩形」*完全*重合。
    //
    // 要点是**行盒高度必须相同**，而不只是顶边对齐：触发器行盒
    // 14×1.2 = 16.8；选项若用 ZCode 的 `relaxed`(1.625) 就是 22.75——行盒不同，
    // 字形在盒内的基线位置就不同，顶边对齐了墨迹仍会跳 1~2px。所以选项文字
    // 也统一 1.2 行盒（行高由 item 的固定高度控制，视觉节奏不变），两个 Text
    // 矩形才会严格重合。
    //   触发器文字顶边 = (H − bottomOffset − line) / 2
    //   选项文字顶边   = itemTop + (itemHeight − line) / 2   （Row 里居中）
    final line = metrics.fieldFont * 1.2;
    final triggerTextTop =
        (metrics.fieldHeight - metrics.fieldOpticalBottomOffset - line) / 2;
    final itemTextTop = itemTopInside + (_itemHeight(metrics) - line) / 2;
    var panelTop = origin.dy + triggerTextTop - itemTextTop;
    panelTop = panelTop.clamp(
      TokSelect.panelEdgeMargin,
      math.max(
        TokSelect.panelEdgeMargin,
        screen.height - TokSelect.panelEdgeMargin - panelOuter,
      ),
    );
    _panelTopDelta = panelTop - origin.dy;
    _panelMaxHeight = panelOuter;
    _triggerWidth = box.size.width;

    // 展开时把选中项设为高亮（ZCode 实拍：选中行是浅灰块 + 右侧勾）。
    // 因为文字中线已经与触发器对齐，这一块灰底正好落在原来的输入框位置，
    // 视觉上是"输入框变成了列表行"，文字不会动。
    _highlight = selected;

    _entry = OverlayEntry(builder: _buildOverlay);
    overlay.insert(_entry!);
    setState(() => _open = true);
    _focusNode.requestFocus();

    // 控制器的 attaches 发生在首帧，滚到锚点位置必须等这一帧结束。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_open) return;
      if (_scroll.hasClients) {
        _scroll.jumpTo(
          _initialScroll.clamp(0.0, _scroll.position.maxScrollExtent),
        );
      }
    });
  }

  void _close({bool restoreFocus = true}) {
    if (!_open) return;
    _removeEntry();
    _typeBuffer = '';
    _typeTimer?.cancel();
    if (mounted) setState(() => _open = false);
    if (restoreFocus && widget.enabled) _focusNode.requestFocus();
  }

  void _removeEntry() {
    _entry?.remove();
    _entry = null;
  }

  void _commit(HbSelectOption<T> option) {
    if (!option.enabled) return;
    _close();
    if (option.value != widget.value) widget.onChanged(option.value);
  }

  // ---------------------------------------------------------------- 键盘

  /// 高亮变化。弹层是独立的 OverlayEntry 元素树，`setState` 只会重建触发器
  /// 那一棵；不 `markNeedsBuild` 的话，鼠标划过 / 方向键移动都不会重绘面板。
  void _setHighlight(int index) {
    if (_highlight == index) return;
    setState(() => _highlight = index);
    _entry?.markNeedsBuild();
  }

  void _moveHighlight(int delta) {
    final count = widget.options.length;
    if (count == 0) return;
    var index = _highlight;
    for (var step = 0; step < count; step++) {
      index += delta;
      if (index < 0) index = count - 1;
      if (index >= count) index = 0;
      if (widget.options[index].enabled) break;
    }
    _setHighlight(index);
    _ensureVisible(index);
  }

  void _moveToEdge({required bool first}) {
    final count = widget.options.length;
    if (count == 0) return;
    var index = first ? 0 : count - 1;
    while (index >= 0 && index < count && !widget.options[index].enabled) {
      index += first ? 1 : -1;
    }
    if (index < 0 || index >= count) return;
    _setHighlight(index);
    _ensureVisible(index);
  }

  /// 按下可打印字符时按标签前缀找项（radix 的 typeahead）。
  void _typeAhead(String character) {
    if (character.trim().isEmpty) return;
    _typeTimer?.cancel();
    _typeBuffer += character.toLowerCase();
    _typeTimer = Timer(const Duration(milliseconds: 500), () {
      _typeBuffer = '';
    });
    final match = widget.options.indexWhere(
      (option) =>
          option.enabled && option.label.toLowerCase().startsWith(_typeBuffer),
    );
    if (match >= 0) {
      _setHighlight(match);
      _ensureVisible(match);
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;

    if (!_open) {
      // 闭合态：方向键/回车/空格都能把面板拉起来，和 ZCode 一致。
      if (key == LogicalKeyboardKey.arrowDown ||
          key == LogicalKeyboardKey.arrowUp ||
          key == LogicalKeyboardKey.enter ||
          key == LogicalKeyboardKey.space ||
          key == LogicalKeyboardKey.numpadEnter) {
        _openPanel();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    if (key == LogicalKeyboardKey.escape) {
      _close();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      _moveHighlight(1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      _moveHighlight(-1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.home) {
      _moveToEdge(first: true);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.end) {
      _moveToEdge(first: false);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.pageDown) {
      for (var i = 0; i < 5; i++) {
        _moveHighlight(1);
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.pageUp) {
      for (var i = 0; i < 5; i++) {
        _moveHighlight(-1);
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.space) {
      if (_highlight >= 0 && _highlight < widget.options.length) {
        _commit(widget.options[_highlight]);
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.tab) {
      // 让焦点照常移走，但面板要收起来。
      _close(restoreFocus: false);
      return KeyEventResult.ignored;
    }
    if (event.character != null && event.character!.isNotEmpty) {
      _typeAhead(event.character!);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  // ---------------------------------------------------------------- 滚动

  void _ensureVisible(int index) {
    if (!_scroll.hasClients) return;
    final metrics = HbMetrics.of(context);
    final extent = _itemExtent(metrics);
    final viewport = _scroll.position.viewportDimension;
    final top = index * extent;
    final bottom = top + extent;
    final current = _scroll.offset;
    double? target;
    if (top < current) {
      target = top;
    } else if (bottom > current + viewport) {
      target = bottom - viewport;
    }
    if (target == null) return;
    _scroll.jumpTo(target.clamp(0.0, _scroll.position.maxScrollExtent));
  }

  // ---------------------------------------------------------------- 构建

  @override
  Widget build(BuildContext context) {
    final metrics = HbMetrics.of(context);
    final label = widget.label;
    final trigger = _buildTrigger(metrics);
    if (label.isEmpty) return trigger;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 2, bottom: 4),
          child: Text(label, style: metrics.fieldLabelStyle(context)),
        ),
        trigger,
      ],
    );
  }

  Widget _buildTrigger(HbMetrics metrics) {
    final current = _current;
    // 描边状态机与输入框共用同一份实现（hb_control.dart），不在这里重写一遍：
    // 默认 border、悬停/聚焦/展开 border-hover，禁用整体 opacity-50。
    final c = context.palette;
    final borderColor = hbControlBorderColor(
      palette: c,
      enabled: widget.enabled,
      hovered: _hovered,
      active: _open || _buttonFocused,
    );

    final trigger = Semantics(
      button: true,
      enabled: widget.enabled,
      expanded: _open,
      label: widget.label.isEmpty ? null : widget.label,
      value: current?.label,
      child: Focus(
        focusNode: _focusNode,
        canRequestFocus: widget.enabled,
        onKeyEvent: _onKey,
        child: TapRegion(
          groupId: _tapGroup,
          onTapOutside: (_) => _close(restoreFocus: false),
          child: MouseRegion(
            cursor: widget.enabled
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            onEnter: (_) {
              if (widget.enabled) setState(() => _hovered = true);
            },
            onExit: (_) => setState(() => _hovered = false),
            child: GestureDetector(
              // 滚动/移动时 LayerLink 会把弹层一起带走，不需要额外监听。
              key: _triggerKey,
              behavior: HitTestBehavior.opaque,
              onTap: widget.enabled ? _toggle : null,
              child: CompositedTransformTarget(
                link: _link,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 100),
                  curve: Curves.easeOut,
                  height: metrics.fieldHeight,
                  // 与输入框同一条光学补偿：下多 4px，居中后文字上移 2px。
                  padding: EdgeInsets.only(
                    left: TokSelect.triggerPadLeft,
                    right: TokSelect.triggerPadRight,
                    bottom: metrics.fieldOpticalBottomOffset,
                  ),
                  decoration: hbControlDecoration(
                    palette: c,
                    borderColor: borderColor,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          current?.label ?? widget.placeholder,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: metrics.fieldFont,
                            fontWeight: AppTheme.weightRegular,
                            // ZCode 的触发器是 text-ui-base（非 relaxed）。
                            height: 1.2,
                            color: current == null
                                ? c.textTertiary
                                : c.foreground,
                          ),
                        ),
                      ),
                      const SizedBox(width: TokSelect.triggerGap),
                      HbChevron(size: TokSelect.chevronSize),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final keyed = widget.fieldKey == null
        ? trigger
        : KeyedSubtree(key: widget.fieldKey, child: trigger);

    // ZCode 禁用态是整体 opacity-50，不是换一套颜色。
    return widget.enabled
        ? keyed
        : Opacity(
            opacity: TokSwitch.disabledOpacity,
            child: IgnorePointer(child: keyed),
          );
  }

  // ---------------------------------------------------------------- 弹层

  Widget _buildOverlay(BuildContext context) {
    final metrics = HbMetrics.of(context);
    return Stack(
      children: [
        Positioned(
          left: 0,
          top: 0,
          child: CompositedTransformFollower(
            link: _link,
            showWhenUnlinked: false,
            // item-aligned：面板左上角对齐触发器左上角，再整体下移
            // `_panelTopDelta`（通常为负——选中项要压在触发器那一行上）。
            targetAnchor: Alignment.topLeft,
            followerAnchor: Alignment.topLeft,
            offset: Offset(0, _panelTopDelta),
            // 弹层**必须**和触发器同属一个 TapRegion 组，否则它的每一次
            // 指针按下都会被触发器的 onTapOutside 判成"点在外面"：按下先
            // 关闭弹层，抬起就落不到选项上，等于什么都没选中。
            //
            // 这个 bug 只在真实鼠标下暴露——`tester.tap` 的按下与抬起在同一
            // 帧完成，弹层还没来得及被移除，所以单测一直是绿的。真实点击
            // 中间隔了几十毫秒、跨了帧，弹层先消失，选择自然丢了。
            child: TapRegion(
              groupId: _tapGroup,
              child: _HbSelectPanel(
                width: _triggerWidth,
                maxHeight: _panelMaxHeight,
                child: _buildList(metrics),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildList(HbMetrics metrics) {
    final count = widget.options.length;
    final extent = _itemExtent(metrics);
    final itemsHeight = _contentHeight(metrics) - TokSelect.panelPad * 2;
    // _panelMaxHeight 是面板**外高**（含 1px 描边），列表可用高度要再扣掉
    // 描边与内边距，否则内容会比容器高 2px 而溢出。
    final visible = math.max(
      0.0,
      math.min(itemsHeight, _panelMaxHeight - 2 - TokSelect.panelPad * 2),
    );

    // 桌面平台的 MaterialScrollBehavior 会给每个可滚动区域自动套一个
    // Scrollbar（内容放得下时也会画出占满全高的 thumb，看起来像一条灰边）。
    // ZCode 的菜单只有在真的溢出、真的在滚的时候才出现滚动条，所以这里按
    // "是否真的需要滚动"决定要不要装滚动条。
    final scrollable = itemsHeight > visible + 0.5;

    return SizedBox(
      height: visible,
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(context)
            .copyWith(scrollbars: scrollable),
        child: ListView.builder(
          controller: _scroll,
          padding: EdgeInsets.zero,
          itemExtent: extent,
          itemCount: count,
          itemBuilder: (context, index) {
            final option = widget.options[index];
            final selected = index == _selectedIndex;
            // 每一项都保留同样的 bottom gap（包括最后一项）：ListView 的
            // itemExtent 是"行距"，若最后一项不放 gap，它会被撑满整个 extent
            // 而比其它行高 2px，文字居中位置随之不同 → 展开时会跳 1px。
            return Padding(
              padding: const EdgeInsets.only(bottom: TokSelect.itemGap),
              child: HbSelectItemTile(
                label: option.label,
                height: _itemHeight(metrics),
                fontSize: metrics.selectItemFont,
                selected: selected,
                highlighted: index == _highlight,
                enabled: option.enabled,
                onHover: option.enabled ? () => _setHighlight(index) : null,
                onTap: option.enabled ? () => _commit(option) : null,
              ),
            );
          },
        ),
      ),
    );
  }
}

/// 下拉项（公开出来是为了让测试能按类型定位，不依赖私有 widget）。
///
/// 版式照 ZCode `SelectItem`：min-h-7 + px-2 + py-1 + rounded-md，
/// 高亮是整块 `bg-menu-hover`(#f0f0f0) 圆角平涂（无渐变、无描边、无图标底），
/// 选中只是右侧多一个 16px 细勾（`text-foreground-subtle`）。
class HbSelectItemTile extends StatelessWidget {
  const HbSelectItemTile({
    super.key,
    required this.label,
    required this.height,
    required this.selected,
    required this.highlighted,
    required this.enabled,
    this.fontSize = TokSelect.itemFont,
    this.onTap,
    this.onHover,
  });

  final String label;
  final double height;
  final bool selected;
  final bool highlighted;
  final bool enabled;

  /// 触摸平台放大到 15（桌面 14），由调用方从 [HbMetrics] 取。
  final double fontSize;

  final VoidCallback? onTap;
  final VoidCallback? onHover;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => onHover?.call(),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        // 必须是普通 Container：ZCode 的选项底色是 `bg-menu-hover` 的瞬时切换，
        // 没有 transition。用 AnimatedContainer 做 80ms 渐变时，鼠标从 A 移到 B
        // 的那几十毫秒里 A 在淡出、B 在淡入，会看到"上下两行同时发灰"。
        child: Container(
          height: height,
          padding: const EdgeInsets.symmetric(
            horizontal: TokSelect.itemPadX,
            vertical: TokSelect.itemPadY,
          ),
          decoration: BoxDecoration(
            // 高亮（悬停 / 键盘）才有灰底；选中项本身不带底色。
            color: highlighted && enabled ? c.menuHover : Colors.transparent,
            borderRadius: BorderRadius.circular(TokSelect.itemRadius),
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: fontSize,
                    fontWeight: AppTheme.weightRegular,
                    letterSpacing: AppTheme.trackingFor(fontSize),
                    // 与触发器同一个行盒（见 _openPanel 的对齐公式）：
                    // 行盒不同会让字形在盒内的基线位置不同，打开时肉眼可见跳动。
                    height: 1.2,
                    color: enabled ? c.foreground : c.textTertiary,
                  ),
                ),
              ),
              if (selected) ...[
                const SizedBox(width: TokSelect.itemGap),
                HbCheckIcon(size: TokSelect.checkSize, color: c.textSecondary),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// 弹层面板外壳：白底 + 1px 描边 + rounded-lg + CSS `shadow-md` 两层投影。
///
/// 阴影必须自己画：Material 的 elevation 是"半透明黑 + 大模糊"的单层，
/// 和 Tailwind `shadow-md`
/// (`0 4px 6px -1px rgb(0 0 0/.1), 0 2px 4px -2px rgb(0 0 0/.1)`) 的
/// 双层收边效果差得很远——这正是之前"面板看着发灰、边缘糊"的原因。
///
/// **没有开合动画**：ZCode 的 SelectContent 在 item-aligned 模式下
/// `data-[align-trigger=true]:animate-none` —— 面板是瞬间出现的。之前加的
/// 100ms fade+zoom 会让文字在打开瞬间"跳"一下，与"文字位置丝毫不变"冲突。
class _HbSelectPanel extends StatelessWidget {
  const _HbSelectPanel({
    required this.width,
    required this.maxHeight,
    required this.child,
  });

  final double width;
  final double maxHeight;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    return Container(
      width: width,
      constraints: BoxConstraints(maxHeight: maxHeight),
      clipBehavior: Clip.antiAlias,
      padding: const EdgeInsets.all(TokSelect.panelPad),
      decoration: BoxDecoration(
        color: c.menu,
        borderRadius: BorderRadius.circular(TokSelect.panelRadius),
        border: Border.all(color: c.border),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: TokSelect.shadowAlpha),
            offset: Offset(0, TokSelect.shadowOffsetY),
            blurRadius: TokSelect.shadowBlur,
            spreadRadius: TokSelect.shadowSpread,
          ),
          BoxShadow(
            color: Colors.black.withValues(alpha: TokSelect.shadow2Alpha),
            offset: Offset(0, TokSelect.shadow2OffsetY),
            blurRadius: TokSelect.shadow2Blur,
            spreadRadius: TokSelect.shadow2Spread,
          ),
        ],
      ),
      // 弹层在 Overlay 里，没有 Scaffold/Material 祖先。不补一个透明的
      // Material，Text 会退回根部的 DefaultTextStyle（测试里是 Ahem、
      // 实机上是不带 fontFamily 的系统默认），字号字重对但字体族会变。
      // 透明 Material 的 elevation 恒为 0，不会引入阴影。
      child: Material(type: MaterialType.transparency, child: child),
    );
  }
}

/// ZCode 的箭头：lucide `ChevronDown`（24 视口 `m6 9 6 6 6-6`，圆头圆角，
/// 2/24 描边 → 16px 下 1.33px）。展开时**不旋转**，这是源码行为。
class HbChevron extends StatelessWidget {
  const HbChevron({super.key, required this.size, this.color});

  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _ChevronPainter(color: color ?? c.textSecondary),
      ),
    );
  }
}

class _ChevronPainter extends CustomPainter {
  const _ChevronPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.width / 24.0;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = TokSelect.chevronStrokeWidth
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(
      Path()
        ..moveTo(6 * scale, 9 * scale)
        ..lineTo(12 * scale, 15 * scale)
        ..lineTo(18 * scale, 9 * scale),
      paint,
    );
  }

  @override
  bool shouldRepaint(_ChevronPainter old) => old.color != color;
}

/// ZCode 的勾：lucide `Check`（24 视口 `M20 6 9 17l-5-5`，圆头），
/// 16px 下描边 1.33px，颜色 `foreground-subtle`。
class HbCheckIcon extends StatelessWidget {
  const HbCheckIcon({super.key, required this.size, this.color});

  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = context.palette;
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _CheckPainter(color: color ?? c.textSecondary),
      ),
    );
  }
}

class _CheckPainter extends CustomPainter {
  const _CheckPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.width / 24.0;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = TokSelect.checkStrokeWidth
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(
      Path()
        ..moveTo(20 * scale, 6 * scale)
        ..lineTo(9 * scale, 17 * scale)
        ..lineTo(4 * scale, 12 * scale),
      paint,
    );
  }

  @override
  bool shouldRepaint(_CheckPainter old) => old.color != color;
}
