import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../format.dart';

/// A contiguous run of items belonging to the same local calendar day.
class DateSection<T> {
  const DateSection({required this.date, required this.items});

  final DateTime date;
  final List<T> items;
}

/// Groups items into consecutive calendar-day sections while preserving order.
List<DateSection<T>> groupByLocalDate<T>(
  List<T> items,
  int Function(T item) timestampMs,
) {
  if (items.isEmpty) return const [];
  final sections = <DateSection<T>>[];
  DateTime? currentDay;
  var currentItems = <T>[];
  for (final item in items) {
    final day = localCalendarDay(timestampMs(item));
    if (currentDay != null && day != currentDay) {
      sections.add(DateSection<T>(date: currentDay, items: currentItems));
      currentItems = <T>[];
    }
    currentDay = day;
    currentItems.add(item);
  }
  if (currentDay != null && currentItems.isNotEmpty) {
    sections.add(DateSection<T>(date: currentDay, items: currentItems));
  }
  return sections;
}

enum _DateScrubberMode { idle, scrolling, dragging }

class _ScrubberState {
  const _ScrubberState({
    required this.activeIndex,
    required this.mode,
    this.dragFraction,
  });

  final int activeIndex;
  final _DateScrubberMode mode;
  final double? dragFraction;

  @override
  bool operator ==(Object other) =>
      other is _ScrubberState &&
      other.activeIndex == activeIndex &&
      other.mode == mode &&
      other.dragFraction == dragFraction;

  @override
  int get hashCode => Object.hash(activeIndex, mode, dragFraction);
}

sealed class _ListEntry<T> {
  const _ListEntry();
}

final class _HeaderEntry<T> extends _ListEntry<T> {
  const _HeaderEntry();
}

final class _EmptyEntry<T> extends _ListEntry<T> {
  const _EmptyEntry();
}

final class _DateHeaderEntry<T> extends _ListEntry<T> {
  const _DateHeaderEntry(this.sectionIndex);

  final int sectionIndex;
}

final class _ItemEntry<T> extends _ListEntry<T> {
  const _ItemEntry({
    required this.sectionIndex,
    required this.item,
    required this.globalIndex,
  });

  final int sectionIndex;
  final T item;
  final int globalIndex;
}

/// Lazy scrollable list grouped by date with a dynamic right-edge date scrubber.
///
/// - Idle: subtle vertical rail on the right edge with tick markers and an
///   active node tracking the focused date.
/// - Scrolling: highlights the rail and displays a pill to the left of the
///   rail showing the focused content's date.
/// - Dragging / tapping on the rail: shows an expanded date callout and
///   converges cleanly onto the target date section without rebuilding list
///   cards during scrubbing.
class DateNavigatorView<T> extends StatefulWidget {
  const DateNavigatorView({
    super.key,
    required this.items,
    required this.timestampOf,
    required this.itemBuilder,
    required this.onRefresh,
    required this.itemNoun,
    this.header,
    this.emptyState,
    this.controller,
  });

  final List<T> items;
  final int Function(T item) timestampOf;
  final Widget Function(BuildContext context, T item, int globalIndex)
  itemBuilder;
  final Future<void> Function() onRefresh;
  final String itemNoun;
  final Widget? header;
  final Widget? emptyState;
  final ScrollController? controller;

  @override
  State<DateNavigatorView<T>> createState() => _DateNavigatorViewState<T>();
}

class _DateNavigatorViewState<T> extends State<DateNavigatorView<T>> {
  static const double _railWidth = 38;
  static const double _railRight = 2;
  static const double _trackPad = 14;
  static const double _focusLineY = 96;
  static const double _scrollAlignOffset = 12;
  static const int _maxConvergeAttempts = 8;
  static const Duration _scrollSettleDelay = Duration(milliseconds: 1100);
  static const Duration _dragSettleDelay = Duration(milliseconds: 800);

  late final ScrollController _scrollController;
  late final bool _ownsController;
  final GlobalKey _viewportKey = GlobalKey();
  final ValueNotifier<_ScrubberState> _scrubber = ValueNotifier(
    const _ScrubberState(activeIndex: 0, mode: _DateScrubberMode.idle),
  );

  List<DateSection<T>> _sections = const [];
  List<GlobalKey> _sectionKeys = const [];
  List<int> _cumulativeItemsBefore = const [];
  List<_ListEntry<T>> _entries = const [];
  final Map<int, double> _measuredOffsets = {};

  bool _programmaticScroll = false;
  Timer? _idleTimer;

  // Coalesced convergence state for stable jumping across long variable-height lists.
  int _jumpGeneration = 0;
  int? _pendingJumpTarget;
  bool _jumpScheduled = false;
  bool _focusUpdateScheduled = false;
  bool _pendingMarkScrolling = false;

  @override
  void initState() {
    super.initState();
    _ownsController = widget.controller == null;
    _scrollController = widget.controller ?? ScrollController();
    _rebuildSections();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _updateFocusFromViewport();
    });
  }

  @override
  void didUpdateWidget(covariant DateNavigatorView<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.items, widget.items) ||
        oldWidget.items.length != widget.items.length ||
        (oldWidget.header == null) != (widget.header == null) ||
        (oldWidget.emptyState == null) != (widget.emptyState == null)) {
      _rebuildSections();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _updateFocusFromViewport();
      });
    }
  }

  @override
  void dispose() {
    _idleTimer?.cancel();
    _jumpGeneration += 1;
    _scrubber.dispose();
    if (_ownsController) {
      _scrollController.dispose();
    }
    super.dispose();
  }

  void _rebuildSections() {
    _sections = groupByLocalDate(widget.items, widget.timestampOf);
    _sectionKeys = List<GlobalKey>.generate(
      _sections.length,
      (_) => GlobalKey(),
    );
    _measuredOffsets.clear();
    _jumpGeneration += 1;
    _pendingJumpTarget = null;
    _jumpScheduled = false;

    final cumulative = List<int>.filled(_sections.length, 0);
    var running = 0;
    for (var i = 0; i < _sections.length; i++) {
      cumulative[i] = running;
      running += _sections[i].items.length;
    }
    _cumulativeItemsBefore = cumulative;

    final entries = <_ListEntry<T>>[];
    if (widget.header != null) {
      entries.add(const _HeaderEntry());
    }
    if (_sections.isEmpty) {
      if (widget.emptyState != null) {
        entries.add(const _EmptyEntry());
      }
    } else {
      var globalIndex = 0;
      for (var s = 0; s < _sections.length; s++) {
        entries.add(_DateHeaderEntry<T>(s));
        for (final item in _sections[s].items) {
          entries.add(
            _ItemEntry<T>(
              sectionIndex: s,
              item: item,
              globalIndex: globalIndex,
            ),
          );
          globalIndex += 1;
        }
      }
    }
    _entries = entries;

    final current = _scrubber.value;
    final clampedIndex = _sections.isEmpty
        ? 0
        : current.activeIndex.clamp(0, _sections.length - 1);
    if (clampedIndex != current.activeIndex) {
      _scrubber.value = _ScrubberState(
        activeIndex: clampedIndex,
        mode: current.mode,
        dragFraction: current.dragFraction,
      );
    }
  }

  void _scheduleIdle(Duration delay) {
    _idleTimer?.cancel();
    _idleTimer = Timer(delay, () {
      if (!mounted) return;
      final current = _scrubber.value;
      if (current.mode != _DateScrubberMode.dragging) {
        _scrubber.value = _ScrubberState(
          activeIndex: current.activeIndex,
          mode: _DateScrubberMode.idle,
        );
      }
    });
  }

  bool _handleScrollNotification(ScrollNotification notification) {
    if (notification.depth != 0 || _sections.isEmpty) return false;
    final current = _scrubber.value;
    if (_programmaticScroll || current.mode == _DateScrubberMode.dragging) {
      return false;
    }
    if (notification is ScrollStartNotification ||
        notification is ScrollUpdateNotification) {
      _pendingMarkScrolling = true;
      _scheduleFocusUpdate();
      _scheduleIdle(_scrollSettleDelay);
    } else if (notification is ScrollEndNotification) {
      _scheduleFocusUpdate();
      _scheduleIdle(_scrollSettleDelay);
    }
    return false;
  }

  void _scheduleFocusUpdate() {
    if (_focusUpdateScheduled) return;
    _focusUpdateScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _focusUpdateScheduled = false;
      final markScrolling = _pendingMarkScrolling;
      _pendingMarkScrolling = false;
      if (!mounted) return;
      _updateFocusFromViewport(markScrolling: markScrolling);
    });
  }

  void _updateFocusFromViewport({bool markScrolling = false}) {
    if (_sections.isEmpty || !_scrollController.hasClients) return;
    final current = _scrubber.value;
    if (current.mode == _DateScrubberMode.dragging) return;
    final newIndex = _computeFocusedIndex() ?? current.activeIndex;
    final nextMode = markScrolling ? _DateScrubberMode.scrolling : current.mode;
    if (newIndex != current.activeIndex || nextMode != current.mode) {
      _scrubber.value = _ScrubberState(activeIndex: newIndex, mode: nextMode);
    }
  }

  int? _computeFocusedIndex() {
    if (_sections.isEmpty || !_scrollController.hasClients) return null;
    final viewportBox =
        _viewportKey.currentContext?.findRenderObject() as RenderBox?;
    if (viewportBox == null || !viewportBox.attached || !viewportBox.hasSize) {
      return null;
    }

    final viewportTop = viewportBox.localToGlobal(Offset.zero).dy;
    final offset = _scrollController.offset;
    final maxExtent = _scrollController.position.maxScrollExtent;

    int? lastAboveFocus;
    int? firstVisibleIndex;
    double? firstVisibleDy;

    for (var i = 0; i < _sectionKeys.length; i++) {
      final ctx = _sectionKeys[i].currentContext;
      if (ctx == null) continue;
      final box = ctx.findRenderObject() as RenderBox?;
      if (box == null || !box.attached || !box.hasSize) continue;
      final dy = box.localToGlobal(Offset.zero).dy - viewportTop;
      _measuredOffsets[i] = (offset + dy - _scrollAlignOffset).clamp(
        0.0,
        maxExtent,
      );
      if (firstVisibleIndex == null) {
        firstVisibleIndex = i;
        firstVisibleDy = dy;
      }
      if (dy <= _focusLineY) {
        lastAboveFocus = i;
      }
    }

    if (offset <= 1.0) return 0;
    if (lastAboveFocus != null) return lastAboveFocus;
    if (firstVisibleIndex != null &&
        firstVisibleDy != null &&
        firstVisibleDy > _focusLineY &&
        firstVisibleIndex > 0) {
      return firstVisibleIndex - 1;
    }

    int? measuredFallback;
    for (final entry in _measuredOffsets.entries) {
      if (entry.value <= offset + _focusLineY) {
        if (measuredFallback == null || entry.key > measuredFallback) {
          measuredFallback = entry.key;
        }
      }
    }
    if (measuredFallback != null) return measuredFallback;
    if (maxExtent > 0 && offset >= maxExtent - 1.0) {
      return _sections.length - 1;
    }
    return firstVisibleIndex;
  }

  void _scrubToPosition(
    double localDy,
    double railHeight, {
    required bool forceJump,
  }) {
    if (_sections.isEmpty) return;
    final usableHeight = (railHeight - _trackPad * 2).clamp(
      1.0,
      double.infinity,
    );
    final fraction = ((localDy - _trackPad) / usableHeight).clamp(0.0, 1.0);
    final targetIndex = _sections.length == 1
        ? 0
        : (fraction * (_sections.length - 1)).round().clamp(
            0,
            _sections.length - 1,
          );

    final previous = _scrubber.value;
    final indexChanged = targetIndex != previous.activeIndex;
    _idleTimer?.cancel();
    _scrubber.value = _ScrubberState(
      activeIndex: targetIndex,
      mode: _DateScrubberMode.dragging,
      dragFraction: fraction,
    );

    if (indexChanged) {
      HapticFeedback.selectionClick();
    }
    if (indexChanged || forceJump) {
      _requestJumpToSection(targetIndex);
    }
  }

  void _endScrub() {
    final current = _scrubber.value;
    if (current.mode != _DateScrubberMode.dragging) return;
    _scrubber.value = _ScrubberState(
      activeIndex: current.activeIndex,
      mode: _DateScrubberMode.scrolling,
    );
    _scheduleIdle(_dragSettleDelay);
  }

  /// Coalesces rapid drag updates to at most one jump per frame, then
  /// converges onto the exact section header offset even in long variable-height
  /// lists.
  void _requestJumpToSection(int targetIndex) {
    _pendingJumpTarget = targetIndex;
    _jumpGeneration += 1;
    final generation = _jumpGeneration;
    if (_jumpScheduled) return;
    _jumpScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _jumpScheduled = false;
      if (!mounted) return;
      final target = _pendingJumpTarget;
      if (target == null) return;
      _convergeToSection(
        target,
        generation: _jumpGeneration == generation
            ? generation
            : _jumpGeneration,
        attempt: 0,
        lowBound: 0.0,
        highBound: null,
      );
    });
  }

  void _convergeToSection(
    int targetIndex, {
    required int generation,
    required int attempt,
    required double lowBound,
    required double? highBound,
  }) {
    if (!mounted ||
        generation != _jumpGeneration ||
        !_scrollController.hasClients ||
        targetIndex < 0 ||
        targetIndex >= _sections.length) {
      return;
    }

    final maxExtent = _scrollController.position.maxScrollExtent;
    if (maxExtent <= 0) return;

    // Fast path: first date is always at the top.
    if (targetIndex == 0) {
      final exact = _exactSectionOffset(0, maxExtent) ?? 0.0;
      _performJump(exact);
      return;
    }

    // If the target section header is currently laid out, jump directly to its
    // exact position and stop.
    final exact = _exactSectionOffset(targetIndex, maxExtent);
    if (exact != null) {
      if ((exact - _scrollController.offset).abs() > 2.0) {
        _performJump(exact);
        // One verification pass in case jumping shifted variable-height extent.
        if (attempt < _maxConvergeAttempts) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || generation != _jumpGeneration) return;
            final verified = _exactSectionOffset(
              targetIndex,
              _scrollController.position.maxScrollExtent,
            );
            if (verified != null &&
                (verified - _scrollController.offset).abs() > 2.0) {
              _performJump(verified);
            }
          });
        }
      }
      return;
    }

    if (attempt >= _maxConvergeAttempts) return;

    // Determine where we currently are relative to targetIndex using mounted
    // section headers so we bracket the target monotonically without overshoot.
    final currentOffset = _scrollController.offset;
    var nextLow = lowBound.clamp(0.0, maxExtent);
    double? nextHigh = highBound?.clamp(0.0, maxExtent);
    if (nextHigh != null && nextHigh < nextLow) nextHigh = null;

    int? minMounted;
    int? maxMounted;
    for (var i = 0; i < _sectionKeys.length; i++) {
      if (_sectionKeys[i].currentContext != null) {
        minMounted ??= i;
        maxMounted = i;
      }
    }

    double nextOffset;
    if (attempt == 0) {
      // Initial jump: prefer cached offset if available, else proportional
      // estimate by cumulative item count (or end of list for last section).
      if (targetIndex == _sections.length - 1) {
        nextOffset = maxExtent;
      } else if (_measuredOffsets.containsKey(targetIndex)) {
        nextOffset = _measuredOffsets[targetIndex]!.clamp(0.0, maxExtent);
      } else {
        final totalItems = widget.items.length;
        final fraction = totalItems <= 1
            ? 0.0
            : _cumulativeItemsBefore[targetIndex] / totalItems;
        nextOffset = (fraction * maxExtent).clamp(0.0, maxExtent);
      }
    } else if (minMounted != null && targetIndex < minMounted) {
      // Target is above the current viewport: currentOffset is a true upper bound.
      nextHigh = currentOffset.clamp(0.0, maxExtent);
      nextOffset = (nextLow + nextHigh) / 2.0;
    } else if (maxMounted != null && targetIndex > maxMounted) {
      // Target is below the current viewport: currentOffset is a true lower bound.
      nextLow = currentOffset.clamp(0.0, maxExtent);
      final effectiveHigh = nextHigh ?? maxExtent;
      nextOffset = targetIndex == _sections.length - 1 && nextHigh == null
          ? maxExtent
          : (nextLow + effectiveHigh) / 2.0;
    } else {
      // No section headers mounted (inside a single tall section); step toward
      // the proportional target.
      final totalItems = widget.items.length;
      final fraction = totalItems <= 1
          ? 0.0
          : _cumulativeItemsBefore[targetIndex] / totalItems;
      nextOffset = (fraction * maxExtent).clamp(0.0, maxExtent);
    }

    // Avoid stalling if the bracket collapsed.
    if ((nextOffset - currentOffset).abs() < 1.0) {
      return;
    }
    _performJump(nextOffset);

    WidgetsBinding.instance.addPostFrameCallback((_) {
      _convergeToSection(
        targetIndex,
        generation: generation,
        attempt: attempt + 1,
        lowBound: nextLow,
        highBound: nextHigh,
      );
    });
  }

  double? _exactSectionOffset(int index, double maxExtent) {
    final viewportBox =
        _viewportKey.currentContext?.findRenderObject() as RenderBox?;
    final sectionBox =
        _sectionKeys[index].currentContext?.findRenderObject() as RenderBox?;
    if (viewportBox == null ||
        !viewportBox.attached ||
        !viewportBox.hasSize ||
        sectionBox == null ||
        !sectionBox.attached ||
        !sectionBox.hasSize) {
      return null;
    }
    final viewportTop = viewportBox.localToGlobal(Offset.zero).dy;
    final dy = sectionBox.localToGlobal(Offset.zero).dy - viewportTop;
    final target = (_scrollController.offset + dy - _scrollAlignOffset).clamp(
      0.0,
      maxExtent,
    );
    _measuredOffsets[index] = target;
    return target;
  }

  void _performJump(double offset) {
    _programmaticScroll = true;
    try {
      _scrollController.jumpTo(offset);
    } finally {
      _programmaticScroll = false;
    }
  }

  List<int> _sampledTickIndices() {
    final count = _sections.length;
    if (count <= 16) {
      return List<int>.generate(count, (i) => i);
    }
    const maxTicks = 16;
    final indices = <int>{0, count - 1};
    for (var step = 1; step < maxTicks - 1; step++) {
      indices.add(((step / (maxTicks - 1)) * (count - 1)).round());
    }
    return indices.toList()..sort();
  }

  @override
  Widget build(BuildContext context) {
    final hasSections = _sections.isNotEmpty;
    return Stack(
      key: _viewportKey,
      children: [
        RefreshIndicator(
          onRefresh: widget.onRefresh,
          child: NotificationListener<ScrollNotification>(
            onNotification: _handleScrollNotification,
            child: Scrollbar(
              controller: _scrollController,
              thumbVisibility: true,
              interactive: true,
              thickness: hasSections ? 0 : null,
              child: ListView.builder(
                controller: _scrollController,
                physics: const AlwaysScrollableScrollPhysics(),
                padding: EdgeInsets.fromLTRB(16, 16, hasSections ? 44 : 16, 24),
                itemCount: _entries.length,
                itemBuilder: (context, index) => switch (_entries[index]) {
                  _HeaderEntry() => widget.header!,
                  _EmptyEntry() => widget.emptyState!,
                  _DateHeaderEntry(:final sectionIndex) => _DateSectionHeader(
                    key: _sectionKeys[sectionIndex],
                    sectionIndex: sectionIndex,
                    date: _sections[sectionIndex].date,
                    count: _sections[sectionIndex].items.length,
                    scrubber: _scrubber,
                    topSpacing: sectionIndex == 0 ? 4 : 16,
                  ),
                  _ItemEntry(:final item, :final globalIndex) =>
                    widget.itemBuilder(context, item, globalIndex),
                },
              ),
            ),
          ),
        ),
        if (hasSections)
          Positioned(
            left: 16,
            top: 12,
            bottom: 12,
            right: _railRight,
            child: LayoutBuilder(
              builder: (context, constraints) => ValueListenableBuilder(
                valueListenable: _scrubber,
                builder: (context, state, _) =>
                    _buildRailOverlay(context, constraints.maxHeight, state),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildRailOverlay(
    BuildContext context,
    double railHeight,
    _ScrubberState state,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final usableHeight = (railHeight - _trackPad * 2).clamp(
      1.0,
      double.infinity,
    );
    final isDragging = state.mode == _DateScrubberMode.dragging;
    final isScrolling = state.mode == _DateScrubberMode.scrolling;
    final isActive = isDragging || isScrolling;
    final activeIndex = state.activeIndex.clamp(0, _sections.length - 1);
    final activeFraction = _sections.length <= 1
        ? 0.0
        : (isDragging && state.dragFraction != null)
        ? state.dragFraction!.clamp(0.0, 1.0)
        : (activeIndex / (_sections.length - 1)).clamp(0.0, 1.0);
    final thumbY = _trackPad + (activeFraction * usableHeight);
    final activeSection = _sections[activeIndex];
    final tickIndices = _sampledTickIndices();

    final double thumbSize = isDragging ? 18 : (isScrolling ? 14 : 10);
    final double trackWidth = isDragging ? 4 : (isScrolling ? 3 : 2);
    final Color trackColor = isDragging
        ? scheme.primary.withValues(alpha: 0.7)
        : isScrolling
        ? scheme.primary.withValues(alpha: 0.4)
        : scheme.outlineVariant.withValues(alpha: 0.45);

    const double calloutHeight = 46;
    final double calloutTop = (thumbY - calloutHeight / 2).clamp(
      4.0,
      (railHeight - calloutHeight - 4.0).clamp(4.0, double.infinity),
    );

    return Stack(
      clipBehavior: Clip.none,
      children: [
        // Interactive vertical scrubber rail on the right edge.
        Positioned(
          right: 0,
          top: 0,
          bottom: 0,
          width: _railWidth,
          child: Semantics(
            label: 'Date navigator',
            value: formatCalloutDate(activeSection.date),
            child: GestureDetector(
              key: const Key('date_scrubber_rail'),
              behavior: HitTestBehavior.opaque,
              onTapDown: (details) => _scrubToPosition(
                details.localPosition.dy,
                railHeight,
                forceJump: true,
              ),
              onTapUp: (_) => _endScrub(),
              onTapCancel: _endScrub,
              onVerticalDragStart: (details) => _scrubToPosition(
                details.localPosition.dy,
                railHeight,
                forceJump: true,
              ),
              onVerticalDragUpdate: (details) => _scrubToPosition(
                details.localPosition.dy,
                railHeight,
                forceJump: false,
              ),
              onVerticalDragEnd: (_) => _endScrub(),
              onVerticalDragCancel: _endScrub,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  // Track line
                  Positioned(
                    top: _trackPad,
                    bottom: _trackPad,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 160),
                      width: trackWidth,
                      decoration: BoxDecoration(
                        color: trackColor,
                        borderRadius: BorderRadius.circular(trackWidth),
                      ),
                    ),
                  ),
                  // Date tick dots along the track
                  for (final tickIndex in tickIndices)
                    Positioned(
                      top:
                          _trackPad +
                          (_sections.length <= 1
                              ? 0.0
                              : (tickIndex / (_sections.length - 1)) *
                                    usableHeight) -
                          2.5,
                      child: Container(
                        width: 5,
                        height: 5,
                        decoration: BoxDecoration(
                          color: tickIndex == activeIndex
                              ? scheme.primary
                              : isActive
                              ? scheme.primary.withValues(alpha: 0.55)
                              : scheme.outlineVariant.withValues(alpha: 0.8),
                          shape: BoxShape.circle,
                        ),
                      ),
                    ),
                  // Active thumb indicator
                  AnimatedPositioned(
                    duration: isDragging
                        ? Duration.zero
                        : const Duration(milliseconds: 150),
                    curve: Curves.easeOutCubic,
                    top: thumbY - thumbSize / 2,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 150),
                      width: thumbSize,
                      height: thumbSize,
                      decoration: BoxDecoration(
                        color: scheme.primary,
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: isActive
                              ? scheme.primaryContainer
                              : Theme.of(context).scaffoldBackgroundColor,
                          width: isActive ? 2.5 : 2,
                        ),
                        boxShadow: isActive
                            ? [
                                BoxShadow(
                                  color: scheme.primary.withValues(alpha: 0.4),
                                  blurRadius: isDragging ? 10 : 6,
                                  spreadRadius: isDragging ? 2 : 1,
                                ),
                              ]
                            : null,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        // Floating date highlight pill (scrolling) or expanded callout (dragging),
        // positioned to the left of the right-edge rail.
        AnimatedPositioned(
          duration: isDragging
              ? Duration.zero
              : const Duration(milliseconds: 150),
          curve: Curves.easeOutCubic,
          right: _railWidth + 8,
          top: calloutTop,
          child: IgnorePointer(
            child: AnimatedOpacity(
              duration: const Duration(milliseconds: 160),
              opacity: isActive ? 1.0 : 0.0,
              child: _DateCalloutPill(
                key: const Key('date_scrubber_callout'),
                date: activeSection.date,
                count: activeSection.items.length,
                itemNoun: widget.itemNoun,
                expanded: isDragging,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _DateCalloutPill extends StatelessWidget {
  const _DateCalloutPill({
    super.key,
    required this.date,
    required this.count,
    required this.itemNoun,
    required this.expanded,
  });

  final DateTime date;
  final int count;
  final String itemNoun;
  final bool expanded;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final label = expanded ? formatCalloutDate(date) : formatShortDate(date);
    return Material(
      color: Colors.transparent,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: EdgeInsets.symmetric(
          horizontal: expanded ? 14 : 10,
          vertical: expanded ? 8 : 6,
        ),
        decoration: BoxDecoration(
          color: expanded ? scheme.primary : scheme.primaryContainer,
          borderRadius: BorderRadius.circular(expanded ? 14 : 10),
          border: Border.all(
            color: expanded
                ? scheme.onPrimary.withValues(alpha: 0.2)
                : scheme.primary.withValues(alpha: 0.45),
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.35),
              blurRadius: expanded ? 12 : 6,
              offset: const Offset(0, 3),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Text(
              label,
              style: Theme.of(context).textTheme.labelLarge?.copyWith(
                fontWeight: FontWeight.w700,
                color: expanded ? scheme.onPrimary : scheme.onPrimaryContainer,
              ),
            ),
            if (expanded)
              Text(
                '$count $itemNoun${count == 1 ? '' : 's'}',
                style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: scheme.onPrimary.withValues(alpha: 0.85),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _DateSectionHeader extends StatelessWidget {
  const _DateSectionHeader({
    super.key,
    required this.sectionIndex,
    required this.date,
    required this.count,
    required this.scrubber,
    required this.topSpacing,
  });

  final int sectionIndex;
  final DateTime date;
  final int count;
  final ValueNotifier<_ScrubberState> scrubber;
  final double topSpacing;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final heading = formatDateHeading(date);
    final short = formatShortDate(date);
    final showSecondary = heading != short;
    return ValueListenableBuilder<_ScrubberState>(
      valueListenable: scrubber,
      builder: (context, state, _) {
        final active =
            state.activeIndex == sectionIndex &&
            state.mode != _DateScrubberMode.idle;
        return Padding(
          padding: EdgeInsets.only(top: topSpacing, bottom: 8),
          child: Row(
            children: [
              AnimatedDefaultTextStyle(
                duration: const Duration(milliseconds: 160),
                style:
                    Theme.of(context).textTheme.labelLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.2,
                      color: active ? scheme.primary : scheme.onSurface,
                    ) ??
                    const TextStyle(),
                child: Text(heading),
              ),
              if (showSecondary) ...[
                const SizedBox(width: 6),
                Text(
                  short,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(width: 10),
              Expanded(
                child: Divider(
                  height: 1,
                  color: active
                      ? scheme.primary.withValues(alpha: 0.45)
                      : scheme.outlineVariant.withValues(alpha: 0.45),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: active
                      ? scheme.primaryContainer
                      : scheme.surfaceContainerHighest.withValues(alpha: 0.65),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  '$count',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: active
                        ? scheme.onPrimaryContainer
                        : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
