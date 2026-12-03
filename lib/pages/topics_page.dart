import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../channels.dart';
import '../format.dart';
import '../widgets/copyable_text.dart';
import '../widgets/date_scrubber.dart';
import '../widgets/status_views.dart';
import '../widgets/workflow.dart';
import 'search_page.dart';
import 'settings_page.dart';

class TopicsPage extends StatefulWidget {
  const TopicsPage({super.key});

  @override
  State<TopicsPage> createState() => _TopicsPageState();
}

class _TopicsPageState extends State<TopicsPage> {
  List<Map<Object?, Object?>> topics = const [];
  String? error;
  int _refreshRequest = 0;
  final _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    workflowActivity.addListener(refresh);
    refresh();
  }

  @override
  void dispose() {
    workflowActivity.removeListener(refresh);
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> refresh() async {
    final request = ++_refreshRequest;
    try {
      final values = await nativeCommands.invokeListMethod<Object?>('topics');
      if (!mounted || request != _refreshRequest) return;
      setState(() {
        topics = (values ?? const [])
            .map((value) => Map<Object?, Object?>.from(value! as Map))
            .toList();
        error = null;
      });
    } on PlatformException catch (exception) {
      if (mounted && request == _refreshRequest) {
        setState(() => error = exception.message);
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Topics'),
      actions: [
        IconButton(
          tooltip: 'Search recall',
          onPressed: () => Navigator.of(
            context,
          ).push(MaterialPageRoute(builder: (_) => const SearchPage())),
          icon: const Icon(Icons.search),
        ),
        IconButton(
          tooltip: 'Settings',
          onPressed: () => Navigator.of(
            context,
          ).push(MaterialPageRoute(builder: (_) => const SettingsPage())),
          icon: const Icon(Icons.settings),
        ),
        IconButton(
          tooltip: 'Refresh',
          onPressed: refresh,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: DateNavigatorView<Map<Object?, Object?>>(
      controller: _scrollController,
      items: topics,
      timestampOf: (topic) =>
          (topic['lastSeen'] as int?) ?? (topic['firstSeen'] as int?) ?? 0,
      itemNoun: 'topic',
      onRefresh: refresh,
      header: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ValueListenableBuilder(
            valueListenable: workflowActivity,
            builder: (context, activity, _) =>
                WorkflowBanner(activity: activity),
          ),
          Text(
            'Recurring subjects are grouped here while every separate occurrence keeps its own time range.',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          if (error != null)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: ErrorText(message: error!),
            ),
          const SizedBox(height: 12),
        ],
      ),
      emptyState: const EmptyState(
        icon: Icons.topic_outlined,
        title: 'No topics yet.',
        message: 'Transcribe recordings, then run Summarize.',
      ),
      itemBuilder: (context, topic, _) {
        final episodes = topic['episodes'] as List<Object?>? ?? const [];
        return Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Card(
            margin: EdgeInsets.zero,
            clipBehavior: Clip.antiAlias,
            child: ExpansionTile(
              leading: Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.secondaryContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Icon(Icons.topic_outlined, size: 20),
              ),
              title: Text(
                topic['title'] as String,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              subtitle: Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      '${formatShortTimestamp(topic['firstSeen'] as int)} – '
                      '${formatShortTimestamp(topic['lastSeen'] as int)}',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                    if (episodes.isNotEmpty)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: Theme.of(
                            context,
                          ).colorScheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          '${episodes.length}',
                          style: Theme.of(context).textTheme.labelSmall
                              ?.copyWith(
                                color: Theme.of(
                                  context,
                                ).colorScheme.onSurfaceVariant,
                              ),
                        ),
                      ),
                  ],
                ),
              ),
              childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              expandedCrossAxisAlignment: CrossAxisAlignment.start,
              children: [
                CopyableText(
                  topic['description'] as String,
                  label: 'Description',
                  style: Theme.of(
                    context,
                  ).textTheme.bodyMedium?.copyWith(height: 1.45),
                ),
                if (_isNotEmpty(topic['description']))
                  const SizedBox(height: 16),
                if (_isNotEmpty(topic['currentSummary'])) ...[
                  Text(
                    'Consolidated summary',
                    style: _sectionHeaderStyle(context),
                  ),
                  const SizedBox(height: 8),
                  CopyableText(
                    topic['currentSummary'] as String,
                    label: 'Consolidated summary',
                    style: Theme.of(
                      context,
                    ).textTheme.bodyMedium?.copyWith(height: 1.45),
                  ),
                ],
                const Divider(height: 28),
                if (episodes.isNotEmpty) ...[
                  Text('Occurrences', style: _sectionHeaderStyle(context)),
                  const SizedBox(height: 4),
                ],
                for (final rawEpisode in episodes)
                  _EpisodeTile(
                    episode: Map<Object?, Object?>.from(rawEpisode! as Map),
                  ),
              ],
            ),
          ),
        );
      },
    ),
  );
}

TextStyle? _sectionHeaderStyle(BuildContext context) =>
    Theme.of(context).textTheme.titleSmall?.copyWith(
      fontWeight: FontWeight.w600,
      color: Theme.of(context).colorScheme.primary,
    );

bool _isNotEmpty(Object? value) {
  final text = value?.toString().trim();
  return text != null && text.isNotEmpty;
}

class _EpisodeTile extends StatelessWidget {
  const _EpisodeTile({required this.episode});

  final Map<Object?, Object?> episode;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final start = DateTime.fromMillisecondsSinceEpoch(
      episode['startedAt'] as int,
    ).toLocal();
    final end = DateTime.fromMillisecondsSinceEpoch(
      episode['endedAt'] as int,
    ).toLocal();
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            episode['title'] as String,
            style: Theme.of(context).textTheme.titleSmall,
          ),
          Text(
            '${start.year}-${start.month.toString().padLeft(2, '0')}-'
            '${start.day.toString().padLeft(2, '0')} '
            '${start.hour.toString().padLeft(2, '0')}:'
            '${start.minute.toString().padLeft(2, '0')}–'
            '${end.hour.toString().padLeft(2, '0')}:'
            '${end.minute.toString().padLeft(2, '0')} · '
            '${episode['status']}',
            style: Theme.of(
              context,
            ).textTheme.labelMedium?.copyWith(color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: 8),
          CopyableText(
            _episodeSummary(episode['summary'] as String),
            label: 'Episode summary',
            style: Theme.of(
              context,
            ).textTheme.bodyMedium?.copyWith(height: 1.45),
          ),
        ],
      ),
    );
  }

  String _episodeSummary(String value) {
    try {
      return (jsonDecode(value) as Map<String, dynamic>)['summary'] as String;
    } on Object {
      return value;
    }
  }
}
