// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vela_core/vela_core.dart';
import 'package:vela_desktop/src/media/bangumi/index.dart';
import 'package:vela_desktop/src/ui/appearance_tokens_ext.dart';
import 'package:vela_desktop/src/ui/workspace/search/search_catalog.dart';
import 'package:vela_desktop/src/ui/workspace/search/search_result_projection.dart';
import 'package:vela_desktop/src/ui/workspace/search/search_scope_bar.dart';
import 'package:vela_desktop/src/ui/workspace/stream_discovery/requests.dart'
    show SectionState;
import 'package:vela_desktop/src/ui/workspace/work_detail/hero_widgets.dart';

void main() {
  final lightTokens = VelaVisualTokens.fromPreferences(
    const AppearancePreferences(
      surfaceTheme: VelaSurfaceTheme.chromaticLight,
      reduceMotion: true,
    ),
  );

  testWidgets(
    'SearchScopeBar filter button renders high-contrast pill in light mode',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: VelaAppearanceScope(
              tokens: lightTokens,
              child: SearchScopeBar(
                group: SearchGroup.series,
                scope: SeriesScope.catalog,
                counts: const {SearchGroup.series: 12},
                onGroup: (_) {},
                onScope: (_) {},
                section: SectionState(),
                onFilters: () {},
                onMore: () {},
                onRetry: () {},
                onCancel: () {},
                enabled: true,
              ),
            ),
          ),
        ),
      );

      final button = tester.widget<TextButton>(
        find.byKey(const ValueKey<String>('search-catalog-filter-button')),
      );
      final bg = button.style?.backgroundColor?.resolve(const <WidgetState>{});
      final fg = button.style?.foregroundColor?.resolve(const <WidgetState>{});
      expect(bg, lightTokens.cardSurfaceColor);
      expect(fg, lightTokens.textPrimaryColor);
      expect(wcagContrastRatio(fg!.toARGB32(), bg!.toARGB32()), greaterThan(7.0));
    },
  );

  testWidgets(
    'Work detail rating score and rank render high-contrast badges in light mode',
    (tester) async {
      const rating = BangumiSubjectRating(
        score: 7.0,
        rank: 2778,
        total: 2618,
        counts: {7: 1000, 8: 800},
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: VelaAppearanceScope(
              tokens: lightTokens,
              child: buildRatingPanel(
                lightTokens,
                rating,
                expanded: false,
                onToggle: () {},
              ),
            ),
          ),
        ),
      );

      final scoreBox = tester.widget<DecoratedBox>(
        find.byKey(const ValueKey<String>('work-detail-rating-score-badge')),
      );
      final scoreBg = (scoreBox.decoration as BoxDecoration).color!;
      final scoreText = tester.widget<Text>(find.text('7.0'));
      expect(
        wcagContrastRatio(scoreText.style!.color!.toARGB32(), scoreBg.toARGB32()),
        greaterThan(4.5),
      );

      final rankBox = tester.widget<DecoratedBox>(
        find.byKey(const ValueKey<String>('work-detail-rating-rank-badge')),
      );
      final rankBg = (rankBox.decoration as BoxDecoration).color!;
      final rankText = tester.widget<Text>(find.text('#2778'));
      expect(rankText.style!.fontWeight, FontWeight.w700);
      expect(
        wcagContrastRatio(rankText.style!.color!.toARGB32(), rankBg.toARGB32()),
        greaterThan(4.5),
      );
    },
  );
}
