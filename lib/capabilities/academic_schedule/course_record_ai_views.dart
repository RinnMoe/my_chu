import 'dart:async';

import 'package:flutter/material.dart';

import 'classroom_recording_repository.dart';

/// Fixed local formatting for platform AI timestamps, which are whole seconds.
String _formatAiTime(int seconds) {
  final safe = seconds < 0 ? 0 : seconds;
  final minutes = safe ~/ 60;
  final remaining = safe % 60;
  return '${minutes.toString().padLeft(2, '0')}:${remaining.toString().padLeft(2, '0')}';
}

typedef CourseRecordImageProvider = ImageProvider Function(String url);

/// Slides are public school media assets; they never carry the campus session.
ImageProvider defaultCourseRecordImageProvider(String url) =>
    ResizeImage(NetworkImage(url), width: 1280);

class CourseRecordPptView extends StatefulWidget {
  const CourseRecordPptView({
    super.key,
    required this.slides,
    required this.imageProvider,
    this.onFocusSeconds,
    this.initialIndex = 0,
    this.onPageChanged,
  });

  final List<ClassroomPptSlide> slides;
  final int initialIndex;
  final ValueChanged<int>? onPageChanged;
  final CourseRecordImageProvider imageProvider;
  final ValueChanged<int>? onFocusSeconds;

  @override
  State<CourseRecordPptView> createState() => _CourseRecordPptViewState();
}

class _CourseRecordPptViewState extends State<CourseRecordPptView> {
  late int _index =
      widget.slides.isEmpty
          ? 0
          : widget.initialIndex.clamp(0, widget.slides.length - 1);
  late final PageController _controller = PageController(initialPage: _index);
  final ScrollController _thumbController = ScrollController();

  ClassroomPptSlide get _slide =>
      widget.slides[_index.clamp(0, widget.slides.length - 1)];

  @override
  void didUpdateWidget(covariant CourseRecordPptView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.slides, widget.slides)) {
      _index =
          widget.slides.isEmpty ? 0 : _index.clamp(0, widget.slides.length - 1);
      if (_controller.hasClients) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_controller.hasClients) return;
          _controller.jumpToPage(_index);
        });
      }
    }
  }

  @override
  void dispose() {
    _thumbController.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _scrollThumbTo(int index) {
    if (!_thumbController.hasClients) return;
    final max = _thumbController.position.maxScrollExtent;
    if (max <= 0) return;
    final target = (index * 108.0 - 108.0).clamp(0.0, max);
    unawaited(
      _thumbController.animateTo(
        target,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      ),
    );
  }

  void _goTo(int index) {
    if (index < 0 || index >= widget.slides.length) return;
    _scrollThumbTo(index);
    _controller.animateToPage(
      index,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeOut,
    );
  }

  void _enlarge() {
    final slide = _slide;
    showDialog<void>(
      context: context,
      builder:
          (context) => Dialog.fullscreen(
            child: Scaffold(
              appBar: AppBar(
                title: Text('第 ${_index + 1} / ${widget.slides.length} 页'),
              ),
              body: SizedBox.expand(
                child: InteractiveViewer(
                  minScale: 1,
                  maxScale: 5,
                  child: _PptSlideImage(
                    provider: widget.imageProvider(slide.imageUrl),
                    pageNumber: _index + 1,
                  ),
                ),
              ),
            ),
          ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.slides.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final slide = _slide;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '第 ${_index + 1} / ${widget.slides.length} 页',
                style: theme.textTheme.titleMedium,
              ),
            ),
            IconButton(
              tooltip: '放大课件',
              onPressed: _enlarge,
              icon: const Icon(Icons.open_in_full),
            ),
          ],
        ),
        const SizedBox(height: 8),
        LayoutBuilder(
          builder: (context, constraints) {
            final height = (constraints.maxWidth * 9 / 16).clamp(180.0, 360.0);
            return SizedBox(
              height: height,
              child: PageView.builder(
                controller: _controller,
                itemCount: widget.slides.length,
                onPageChanged: (value) {
                  setState(() => _index = value);
                  _scrollThumbTo(value);
                  widget.onPageChanged?.call(value);
                },
                itemBuilder: (context, index) {
                  final page = widget.slides[index];
                  return ClipRRect(
                    borderRadius: BorderRadius.circular(12),
                    child: _PptSlideImage(
                      key: ValueKey('ppt-slide-${page.imageId}'),
                      provider: widget.imageProvider(page.imageUrl),
                      pageNumber: index + 1,
                    ),
                  );
                },
              ),
            );
          },
        ),
        if (widget.slides.length > 1)
          SizedBox(
            height: 88,
            child: ListView.separated(
              controller: _thumbController,
              padding: const EdgeInsets.symmetric(vertical: 8),
              scrollDirection: Axis.horizontal,
              itemCount: widget.slides.length,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (context, index) {
                final page = widget.slides[index];
                return Semantics(
                  selected: index == _index,
                  child: Tooltip(
                    message: '第 ${index + 1} 页',
                    child: InkWell(
                      onTap: () => _goTo(index),
                      borderRadius: BorderRadius.circular(8),
                      child: Container(
                        width: 100,
                        padding: const EdgeInsets.all(3),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color:
                                index == _index
                                    ? theme.colorScheme.primary
                                    : theme.colorScheme.outlineVariant,
                            width: index == _index ? 2 : 1,
                          ),
                        ),
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            Image(
                              image: widget.imageProvider(page.imageUrl),
                              fit: BoxFit.contain,
                              excludeFromSemantics: true,
                              errorBuilder:
                                  (_, _, _) => const Icon(Icons.image_outlined),
                            ),
                            Align(
                              alignment: Alignment.bottomRight,
                              child: ColoredBox(
                                color: theme.colorScheme.surface,
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 4,
                                  ),
                                  child: Text(
                                    '${index + 1}',
                                    style: theme.textTheme.labelSmall,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        Row(
          children: [
            IconButton(
              tooltip: '上一页',
              onPressed: _index > 0 ? () => _goTo(_index - 1) : null,
              icon: const Icon(Icons.chevron_left),
            ),
            Expanded(
              child: Center(
                child: _TimeAction(
                  seconds: slide.seekSecond,
                  onPressed: widget.onFocusSeconds,
                  label: _formatAiTime(slide.seekSecond),
                ),
              ),
            ),
            IconButton(
              tooltip: '下一页',
              onPressed:
                  _index < widget.slides.length - 1
                      ? () => _goTo(_index + 1)
                      : null,
              icon: const Icon(Icons.chevron_right),
            ),
          ],
        ),
        const SizedBox(height: 8),
        ExpansionTile(
          key: ValueKey('ocr-${slide.imageId}'),
          tilePadding: EdgeInsets.zero,
          initiallyExpanded: false,
          title: const Text('本页文字'),
          leading: const Icon(Icons.text_snippet_outlined),
          children: [
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: SelectableText(
                  slide.ocrText.isEmpty ? '本页没有可识别的文字' : slide.ocrText,
                  style: theme.textTheme.bodyMedium?.copyWith(height: 1.6),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _PptSlideImage extends StatefulWidget {
  const _PptSlideImage({
    super.key,
    required this.provider,
    required this.pageNumber,
  });

  final ImageProvider provider;
  final int pageNumber;

  @override
  State<_PptSlideImage> createState() => _PptSlideImageState();
}

class _PptSlideImageState extends State<_PptSlideImage> {
  int _attempt = 0;

  void _retry() {
    imageCache.evict(widget.provider);
    setState(() => _attempt++);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ColoredBox(
      color: theme.colorScheme.surfaceContainerHighest,
      child: Image(
        key: ValueKey(_attempt),
        image: widget.provider,
        fit: BoxFit.contain,
        semanticLabel: '课件第 ${widget.pageNumber} 页',
        frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
          if (wasSynchronouslyLoaded || frame != null) return child;
          return const Center(child: Icon(Icons.image_outlined));
        },
        errorBuilder:
            (context, error, stackTrace) => Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.broken_image_outlined),
                  const SizedBox(height: 4),
                  const Text('图片加载失败'),
                  TextButton(onPressed: _retry, child: const Text('重试')),
                ],
              ),
            ),
      ),
    );
  }
}

class CourseRecordSummaryView extends StatelessWidget {
  const CourseRecordSummaryView({
    super.key,
    required this.summary,
    this.onFocusSeconds,
  });

  final ClassroomSummary summary;
  final ValueChanged<int>? onFocusSeconds;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(
              Icons.auto_awesome_outlined,
              size: 16,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(width: 6),
            Text(
              'AI 生成 · 仅供参考',
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
        if (summary.fullOverview.isNotEmpty) ...[
          const SizedBox(height: 8),
          _SummaryCard(
            title: '全文概览',
            children: [
              SelectableText(
                summary.fullOverview,
                style: theme.textTheme.bodyLarge?.copyWith(height: 1.6),
              ),
            ],
          ),
        ],
        if (summary.keyPoints.isNotEmpty) ...[
          const SizedBox(height: 8),
          _SummaryCard(
            title: '关键点',
            children: [
              for (final point in summary.keyPoints)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 6, right: 10),
                        child: Icon(
                          Icons.circle,
                          size: 6,
                          color: theme.colorScheme.primary,
                        ),
                      ),
                      Expanded(
                        child: SelectableText(
                          point,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            height: 1.6,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ],
        if (summary.mindmap.isNotEmpty) ...[
          const SizedBox(height: 8),
          _SummaryCard(
            title: '知识脑图',
            children: [
              for (final node in summary.mindmap)
                _MindmapBranch(node: node, onFocusSeconds: onFocusSeconds),
            ],
          ),
        ],
        if (summary.sections.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text('分段回顾', style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          for (final section in summary.sections)
            Card.outlined(
              margin: const EdgeInsets.only(bottom: 8),
              clipBehavior: Clip.antiAlias,
              child: ExpansionTile(
                shape: const Border(),
                collapsedShape: const Border(),
                tilePadding: const EdgeInsets.symmetric(horizontal: 12),
                childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                title: Text(
                  section.overview.isEmpty ? '分段摘要' : section.overview,
                  style: theme.textTheme.titleSmall,
                ),
                subtitle:
                    section.seekSeconds.isEmpty
                        ? null
                        : Text(_formatAiTime(section.seekSeconds.first)),
                children: [
                  if (section.content.isNotEmpty)
                    SelectableText(
                      section.content,
                      style: theme.textTheme.bodyMedium?.copyWith(height: 1.6),
                    ),
                  if (section.seekSeconds.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Wrap(
                        spacing: 4,
                        children: [
                          for (final second in section.seekSeconds)
                            _TimeAction(
                              seconds: second,
                              onPressed: onFocusSeconds,
                              label: _formatAiTime(second),
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
        ],
      ],
    );
  }
}

class _MindmapBranch extends StatelessWidget {
  const _MindmapBranch({required this.node, required this.onFocusSeconds});

  final ClassroomMindmapNode node;
  final ValueChanged<int>? onFocusSeconds;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final time =
        node.seekSeconds.isEmpty
            ? null
            : _TimeAction(
              seconds: node.seekSeconds.first,
              onPressed: onFocusSeconds,
              label: _formatAiTime(node.seekSeconds.first),
            );
    if (node.children.isEmpty) {
      return ListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(node.label, style: theme.textTheme.bodyMedium),
        trailing: time,
      );
    }
    return ExpansionTile(
      shape: const Border(),
      collapsedShape: const Border(),
      tilePadding: EdgeInsets.zero,
      title: Text(node.label, style: theme.textTheme.titleSmall),
      subtitle:
          time == null
              ? null
              : Align(alignment: Alignment.centerLeft, child: time),
      children: [
        Container(
          margin: const EdgeInsets.only(left: 6),
          padding: const EdgeInsets.only(left: 12),
          decoration: BoxDecoration(
            border: Border(
              left: BorderSide(color: theme.colorScheme.outlineVariant),
            ),
          ),
          child: Column(
            children: [
              for (final child in node.children)
                _MindmapBranch(node: child, onFocusSeconds: onFocusSeconds),
            ],
          ),
        ),
      ],
    );
  }
}

class _SummaryCard extends StatelessWidget {
  const _SummaryCard({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            title,
            style: theme.textTheme.titleSmall?.copyWith(
              color: theme.colorScheme.primary,
            ),
          ),
          const SizedBox(height: 12),
          ...children,
        ],
      ),
    );
  }
}

class _TimeAction extends StatelessWidget {
  const _TimeAction({
    required this.seconds,
    required this.onPressed,
    required this.label,
  });

  final int seconds;
  final ValueChanged<int>? onPressed;
  final String label;

  @override
  Widget build(BuildContext context) {
    if (onPressed == null) {
      return Text(label, style: Theme.of(context).textTheme.labelMedium);
    }
    return Tooltip(
      message: '定位到 $label',
      child: TextButton.icon(
        onPressed: () => onPressed!(seconds),
        style: TextButton.styleFrom(
          visualDensity: VisualDensity.compact,
          padding: const EdgeInsets.symmetric(horizontal: 8),
          minimumSize: const Size(0, 48),
        ),
        icon: const Icon(Icons.subtitles_outlined, size: 16),
        label: Text(label),
      ),
    );
  }
}
