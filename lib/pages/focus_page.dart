import 'dart:async';

import 'package:flutter/material.dart';

import '../capabilities/east8_time.dart';
import '../services/focus_inbox.dart';

class FocusBell extends StatelessWidget {
  const FocusBell({super.key, required this.inbox});
  final FocusInbox inbox;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: inbox,
    builder: (context, _) {
      final count = inbox.unread;
      return IconButton(
        key: const ValueKey('home-campus-notices'),
        tooltip: count == 0 ? '焦点' : '焦点，$count 条未读消息',
        icon: Badge.count(
          count: count,
          maxCount: 99,
          isLabelVisible: count > 0,
          child: const Icon(Icons.notifications_outlined),
        ),
        onPressed:
            () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => FocusPage(inbox: inbox)),
            ),
      );
    },
  );
}

class FocusPage extends StatefulWidget {
  const FocusPage({super.key, required this.inbox});
  final FocusInbox inbox;

  @override
  State<FocusPage> createState() => _FocusPageState();
}

class _FocusPageState extends State<FocusPage> {
  FocusInbox get inbox => widget.inbox;

  @override
  void initState() {
    super.initState();
    unawaited(inbox.refresh());
  }

  Future<void> _refresh() => inbox.refresh(force: true);

  bool _unreadOnly = false;
  FocusSource? _source;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: inbox,
    builder: (context, _) {
      final entries =
          inbox.items
              .where(
                (entry) =>
                    (_source == null || entry.source == _source) &&
                    (!_unreadOnly || !inbox.isRead(entry)),
              )
              .toList();
      return Scaffold(
        appBar: AppBar(
          title: const Text('焦点'),
          actions: [
            if (entries.any((e) => !inbox.isRead(e)))
              IconButton(
                tooltip: '全部已读',
                icon: const Icon(Icons.done_all_rounded),
                onPressed: () => inbox.markRead(entries),
              ),
          ],
        ),
        body: SafeArea(
          top: false,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _filters(),
                  Expanded(
                    child: RefreshIndicator(
                      onRefresh: _refresh,
                      child: _list(entries),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );

  Widget _filters() => SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
    child: Row(
      spacing: 8,
      children: [
        for (final unread in [false, true])
          ChoiceChip(
            label: Text(unread ? '未读' : '全部'),
            showCheckmark: false,
            selected: _unreadOnly == unread && _source == null,
            onSelected:
                (_) => setState(() {
                  _unreadOnly = unread;
                  _source = null;
                }),
          ),
        if (inbox.sources.length > 1)
          for (final source in inbox.sources)
            ChoiceChip(
              label: Text(source.label),
              showCheckmark: false,
              selected: _source == source,
              onSelected:
                  (_) => setState(() {
                    _source = source;
                    _unreadOnly = false;
                  }),
            ),
      ],
    ),
  );

  Widget _list(List<FocusEntry> entries) {
    final sources = _source == null ? inbox.sources : [_source!];
    final now = east8Now();
    return ListView.builder(
      key: ValueKey((_source?.id, _unreadOnly)),
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.only(bottom: 24),
      itemCount: entries.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) {
          return Column(
            children: [
              for (final source in sources)
                switch (inbox.statusOf(source)) {
                  null => const LinearProgressIndicator(),
                  FocusStatus.failed => TextButton(
                    onPressed: _refresh,
                    child: Text('${source.label}加载失败，点击重试'),
                  ),
                  FocusStatus.disabled => _Message(
                    '${source.label}暂不可用，请检查在线功能设置',
                  ),
                  FocusStatus.ready => const SizedBox.shrink(),
                },
              if (entries.isEmpty &&
                  sources.every((s) => inbox.statusOf(s) == FocusStatus.ready))
                _Message(_unreadOnly ? '暂无未读消息' : '暂无消息'),
            ],
          );
        }
        final entry = entries[index - 1];
        final day = _day(entry.message.publishedAt, now);
        final first =
            index == 1 ||
            day != _day(entries[index - 2].message.publishedAt, now);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (first)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
                child: Text(
                  day,
                  style: Theme.of(context).textTheme.labelLarge?.copyWith(
                    color: Theme.of(context).colorScheme.primary,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              )
            else
              const Divider(height: 1, indent: 32, endIndent: 16),
            _MessageRow(entry: entry, inbox: inbox),
          ],
        );
      },
    );
  }
}

String _day(DateTime? timestamp, DateTime now) {
  if (timestamp == null) return '更早';
  final local = east8WallClock(timestamp);
  if (DateUtils.isSameDay(local, now)) return '今天';
  if (DateUtils.isSameDay(local, DateUtils.addDaysToDate(now, -1))) return '昨天';
  return _date(timestamp);
}

String _time(DateTime value) {
  final date = east8WallClock(value);
  return '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
}

class _Message extends StatelessWidget {
  const _Message(this.text);
  final String text;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 48),
    child: Text(
      text,
      textAlign: TextAlign.center,
      style: Theme.of(context).textTheme.bodyMedium,
    ),
  );
}

String _date(DateTime value) {
  final date = east8WallClock(value);
  return '${date.year}年${date.month}月${date.day}日';
}

class _MessageRow extends StatelessWidget {
  const _MessageRow({required this.entry, required this.inbox});
  final FocusEntry entry;
  FocusMessage get item => entry.message;
  final FocusInbox inbox;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final read = inbox.isRead(entry);
    final summary = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                entry.source.label,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
            if (item.publishedAt != null)
              Text(
                _time(item.publishedAt!),
                style: theme.textTheme.labelMedium?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          item.title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.titleMedium?.copyWith(
            fontWeight: read ? FontWeight.normal : FontWeight.bold,
            color: read ? colors.onSurfaceVariant : colors.onSurface,
          ),
        ),
        if (!read && item.content.trim().isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(
            item.content.trim().replaceAll(RegExp(r'\s+'), ' '),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
    return Row(
      children: [
        Expanded(
          child: Semantics(
            label: read ? '已读' : '未读',
            button: true,
            child: InkWell(
              onTap: () {
                unawaited(inbox.markRead([entry]));
                Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => _MessageDetail(entry),
                  ),
                );
              },
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 16, 0, 16),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 20,
                      height:
                          MediaQuery.textScalerOf(
                            context,
                          ).scale(theme.textTheme.labelMedium!.fontSize!) *
                          (theme.textTheme.labelMedium!.height ?? 1),
                      child:
                          read
                              ? null
                              : Icon(
                                Icons.circle,
                                size: 8,
                                color: colors.primary,
                              ),
                    ),
                    Expanded(child: summary),
                  ],
                ),
              ),
            ),
          ),
        ),
        PopupMenuButton<bool>(
          tooltip: '阅读状态',
          onSelected: (value) => inbox.markRead([entry], read: value),
          itemBuilder:
              (_) => [
                PopupMenuItem(
                  value: !read,
                  child: Text(read ? '标记为未读' : '标记为已读'),
                ),
              ],
        ),
      ],
    );
  }
}

class _MessageDetail extends StatelessWidget {
  const _MessageDetail(this.entry);
  final FocusEntry entry;
  FocusMessage get item => entry.message;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(entry.source.label)),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: ListView(
              padding: const EdgeInsets.all(20),
              children: [
                Text(item.title, style: theme.textTheme.headlineSmall),
                if (item.publishedAt != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    '${_date(item.publishedAt!)}  ${_time(item.publishedAt!)}',
                    style: theme.textTheme.bodySmall,
                  ),
                ],
                const SizedBox(height: 20),
                SelectableText(
                  item.content.trim().isEmpty ? '暂无内容' : item.content,
                  style: theme.textTheme.bodyLarge?.copyWith(height: 1.65),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
