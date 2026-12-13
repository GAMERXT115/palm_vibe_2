import 'package:flutter/material.dart';

import 'api.dart';
import 'widgets.dart';

enum _Filter { all, hollywood, bollywood, movies, tvShows }

enum _Sort {
  added('Default (recently added to list)'),
  releaseNew('Release date: newest first'),
  releaseOld('Release date: oldest first'),
  nameAsc('Alphabetical: A to Z'),
  nameDesc('Alphabetical: Z to A');

  const _Sort(this.label);
  final String label;
}

/// Watchlist: movies and TV shows in separate grids, with filters and sorting.
class WatchlistScreen extends StatefulWidget {
  const WatchlistScreen({super.key});

  @override
  State<WatchlistScreen> createState() => _WatchlistScreenState();
}

class _WatchlistScreenState extends State<WatchlistScreen> {
  _Filter _filter = _Filter.all;
  _Sort _sort = _Sort.added;

  bool _passes(MediaItem i) {
    switch (_filter) {
      case _Filter.all:
        return true;
      case _Filter.hollywood:
        return i.industry == Industry.hollywood;
      case _Filter.bollywood:
        return i.industry == Industry.bollywood;
      case _Filter.movies:
        return !i.isTv;
      case _Filter.tvShows:
        return i.isTv;
    }
  }

  DateTime? _when(MediaItem i) => i.releaseDate ?? (i.year != null ? DateTime(i.year!) : null);

  List<MediaItem> _sorted(List<MediaItem> src) {
    final l = [...src];
    switch (_sort) {
      case _Sort.added:
        break; // the order they were saved in
      case _Sort.releaseNew:
      case _Sort.releaseOld:
        l.sort((a, b) {
          final x = _when(a), y = _when(b);
          if (x == null && y == null) return 0;
          if (x == null) return 1; // unknown dates go last
          if (y == null) return -1;
          return _sort == _Sort.releaseNew ? y.compareTo(x) : x.compareTo(y);
        });
      case _Sort.nameAsc:
        l.sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
      case _Sort.nameDesc:
        l.sort((a, b) => b.title.toLowerCase().compareTo(a.title.toLowerCase()));
    }
    return l;
  }

  Widget _section(String title, List<MediaItem> items) {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(32, 12, 32, 14),
        child: Row(children: [
          Text(title, style: displayStyle(24)),
          const SizedBox(width: 12),
          Text('${items.length}', style: bodyStyle(14, color: AppColors.textDim)),
        ]),
      ),
      PosterGrid(items: items, shrinkWrap: true),
      const SizedBox(height: 28),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Watchlist.instance,
      builder: (context, _) {
        final all = Watchlist.instance.items;
        for (final i in all) {
          i.loadDetails(); // release dates are needed for sorting
        }
        return ListenableBuilder(
          listenable: Listenable.merge(all),
          builder: (context, _) {
            final shown = _sorted(all.where(_passes).toList());
            final movies = shown.where((i) => !i.isTv).toList();
            final shows = shown.where((i) => i.isTv).toList();
            final active = _filter != _Filter.all || _sort != _Sort.added;

            return ListView(
              padding: const EdgeInsets.only(bottom: 40),
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(32, 24, 32, 6),
                  child: Row(children: [
                    Text('Watchlist', style: displayStyle(34)),
                    const SizedBox(width: 16),
                    Text('${shown.length} of ${all.length}', style: bodyStyle(14, color: AppColors.textDim)),
                  ]),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(32, 10, 32, 8),
                  child: Wrap(spacing: 16, runSpacing: 12, crossAxisAlignment: WrapCrossAlignment.center, children: [
                    PillTabs<_Filter>(
                      options: const {
                        _Filter.all: 'All',
                        _Filter.hollywood: 'Hollywood',
                        _Filter.bollywood: 'Bollywood',
                        _Filter.movies: 'Movies',
                        _Filter.tvShows: 'TV Shows',
                      },
                      value: _filter,
                      onChanged: (v) => setState(() => _filter = v),
                    ),
                    PopupMenuButton<_Sort>(
                      tooltip: 'Sort',
                      color: AppColors.surfaceHigh,
                      onSelected: (v) => setState(() => _sort = v),
                      itemBuilder: (_) => [
                        for (final s in _Sort.values)
                          PopupMenuItem(
                            value: s,
                            child: Row(children: [
                              SizedBox(width: 24, child: s == _sort ? const Icon(Icons.check_rounded, size: 18) : null),
                              Text(s.label, style: bodyStyle(14)),
                            ]),
                          ),
                      ],
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                        decoration: BoxDecoration(
                          color: _sort != _Sort.added ? AppColors.primary.withAlpha(60) : AppColors.surface,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: _sort != _Sort.added ? AppColors.primary : AppColors.line),
                        ),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          const Icon(Icons.sort_rounded, size: 18),
                          const SizedBox(width: 8),
                          Text(_sort == _Sort.added ? 'Sort' : _sort.label, style: bodyStyle(13.5, weight: FontWeight.w700)),
                        ]),
                      ),
                    ),
                    if (active)
                      TextButton.icon(
                        onPressed: () => setState(() {
                          _filter = _Filter.all;
                          _sort = _Sort.added;
                        }),
                        icon: const Icon(Icons.close_rounded, size: 18),
                        label: const Text('Reset'),
                      ),
                  ]),
                ),
                if (all.isEmpty)
                  _empty(Icons.bookmark_border_rounded, 'Nothing saved yet',
                      'Tap the bookmark on any poster to save it here.')
                else if (shown.isEmpty)
                  _empty(Icons.filter_alt_off_rounded, 'Nothing matches this filter', 'Try another filter or press Reset.')
                else ...[
                  if (movies.isNotEmpty) _section('Movies', movies),
                  if (shows.isNotEmpty) _section('TV Shows', shows),
                ],
              ],
            );
          },
        );
      },
    );
  }

  Widget _empty(IconData icon, String title, String sub) => Padding(
        padding: const EdgeInsets.only(top: 90),
        child: Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon, size: 56, color: AppColors.primary),
            const SizedBox(height: 14),
            Text(title, style: displayStyle(20)),
            const SizedBox(height: 6),
            Text(sub, style: bodyStyle(14, color: AppColors.textDim)),
          ]),
        ),
      );
}
