import 'dart:math' as math;

import 'package:anx_reader/enums/text_alignment.dart';
import 'package:anx_reader/models/book_style.dart';
import 'package:flutter/painting.dart';

/// Normalized paragraph inside a chapter for incremental O(1)-viewport
/// pagination.
class NativeParagraph {
  const NativeParagraph({
    required this.index,
    required this.text,
    required this.startOffset,
    required this.endOffset,
    this.isHeading = false,
  });

  final int index;
  final String text;
  final int startOffset;
  final int endOffset;
  final bool isHeading;
}

/// A single rendered paragraph slice belonging to one column/page.
class NativePageSegment {
  const NativePageSegment({
    required this.paragraphIndex,
    required this.text,
    required this.globalStart,
    required this.globalEnd,
    required this.isHeading,
    required this.isParagraphStart,
    required this.isParagraphEnd,
  });

  final int paragraphIndex;
  final String text;
  final int globalStart;
  final int globalEnd;
  final bool isHeading;
  final bool isParagraphStart;
  final bool isParagraphEnd;
}

/// One paginated column/page produced by [NativeChapterPaginator].
class NativePageSlice {
  const NativePageSlice({
    required this.startCharOffset,
    required this.endCharOffset,
    required this.segments,
  });

  final int startCharOffset;
  final int endCharOffset;
  final List<NativePageSegment> segments;

  bool get isEmpty => segments.isEmpty;
}

/// Immutable typography + column geometry spec for pagination caching.
class NativePageLayoutSpec {
  const NativePageLayoutSpec({
    required this.columnWidth,
    required this.columnHeight,
    required this.fontSize,
    required this.headingFontSize,
    required this.lineHeight,
    required this.fontWeight,
    required this.letterSpacing,
    required this.wordSpacing,
    required this.paragraphSpacing,
    required this.indentChars,
    required this.textAlign,
    this.fontFamily,
  });

  factory NativePageLayoutSpec.fromBookStyle({
    required BookStyle style,
    required double columnWidth,
    required double columnHeight,
    required TextAlignmentEnum alignment,
    String? fontFamily,
  }) {
    final baseFont = (style.fontSize * 16.0).clamp(11.0, 48.0);
    final headingScale = (style.headingFontSize.clamp(0.8, 2.2)) * 1.25;
    final headingFont = (baseFont * headingScale).clamp(14.0, 60.0);
    final weightIdx = ((style.fontWeight / 100).round() - 1).clamp(0, 8);
    final resolvedFamily = (fontFamily != null &&
            fontFamily.trim().isNotEmpty &&
            fontFamily != 'system')
        ? fontFamily
        : (style.fontFamily.trim().isNotEmpty && style.fontFamily != 'Arial'
            ? style.fontFamily
            : null);

    final textAlign = switch (alignment) {
      TextAlignmentEnum.left => TextAlign.left,
      TextAlignmentEnum.right => TextAlign.right,
      TextAlignmentEnum.center => TextAlign.center,
      TextAlignmentEnum.justify => TextAlign.justify,
      TextAlignmentEnum.auto => TextAlign.start,
    };

    return NativePageLayoutSpec(
      columnWidth: math.max(80.0, columnWidth),
      columnHeight: math.max(80.0, columnHeight),
      fontSize: baseFont,
      headingFontSize: headingFont,
      lineHeight: style.lineHeight.clamp(1.1, 3.0),
      fontWeight: FontWeight.values[weightIdx],
      letterSpacing: style.letterSpacing,
      wordSpacing: style.wordSpacing,
      paragraphSpacing: (style.paragraphSpacing * baseFont * 0.7).clamp(0, 64),
      indentChars: style.indent.clamp(0, 4),
      textAlign: textAlign,
      fontFamily: resolvedFamily,
    );
  }

  final double columnWidth;
  final double columnHeight;
  final double fontSize;
  final double headingFontSize;
  final double lineHeight;
  final FontWeight fontWeight;
  final double letterSpacing;
  final double wordSpacing;
  final double paragraphSpacing;
  final double indentChars;
  final TextAlign textAlign;
  final String? fontFamily;

  TextStyle bodyStyle(Color color) => TextStyle(
        color: color,
        fontSize: fontSize,
        height: lineHeight,
        fontWeight: fontWeight,
        letterSpacing: letterSpacing,
        wordSpacing: wordSpacing,
        fontFamily: fontFamily,
      );

  TextStyle headingStyle(Color color) => TextStyle(
        color: color,
        fontSize: headingFontSize,
        height: math.max(1.25, lineHeight * 0.85),
        fontWeight: FontWeight.w700,
        letterSpacing: letterSpacing,
        fontFamily: fontFamily,
      );

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is NativePageLayoutSpec &&
        (other.columnWidth - columnWidth).abs() < 0.5 &&
        (other.columnHeight - columnHeight).abs() < 0.5 &&
        (other.fontSize - fontSize).abs() < 0.05 &&
        (other.headingFontSize - headingFontSize).abs() < 0.05 &&
        (other.lineHeight - lineHeight).abs() < 0.01 &&
        other.fontWeight == fontWeight &&
        (other.letterSpacing - letterSpacing).abs() < 0.05 &&
        (other.wordSpacing - wordSpacing).abs() < 0.05 &&
        (other.paragraphSpacing - paragraphSpacing).abs() < 0.1 &&
        (other.indentChars - indentChars).abs() < 0.05 &&
        other.textAlign == textAlign &&
        other.fontFamily == fontFamily;
  }

  @override
  int get hashCode => Object.hash(
        columnWidth.round(),
        columnHeight.round(),
        (fontSize * 10).round(),
        (headingFontSize * 10).round(),
        (lineHeight * 100).round(),
        fontWeight,
        (letterSpacing * 10).round(),
        (wordSpacing * 10).round(),
        paragraphSpacing.round(),
        (indentChars * 10).round(),
        textAlign,
        fontFamily,
      );
}

/// Parsed paragraph list for a single chapter.
class NativeChapterDocument {
  NativeChapterDocument._({
    required this.spineIndex,
    required this.title,
    required this.href,
    required this.paragraphs,
    required this.totalChars,
  });

  /// Maximum chunk length for a single paragraph without line breaks so
  /// [TextPainter.layout] always stays O(1) (< 1 ms) even on malformed files.
  static const int _maxSingleParagraphChars = 1200;

  factory NativeChapterDocument.fromPlainText({
    required int spineIndex,
    required String title,
    required String href,
    required String plainText,
  }) {
    final paragraphs = <NativeParagraph>[];
    final normalizedTitle = title.trim();
    var cursor = 0;

    final rawLines = plainText.split(RegExp(r'\r?\n'));
    for (final raw in rawLines) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) continue;

      if (trimmed.length <= _maxSingleParagraphChars) {
        final isHeading = paragraphs.isEmpty &&
            trimmed.length <= 80 &&
            (normalizedTitle.isEmpty ||
                trimmed == normalizedTitle ||
                normalizedTitle.contains(trimmed));
        paragraphs.add(
          NativeParagraph(
            index: paragraphs.length,
            text: trimmed,
            startOffset: cursor,
            endOffset: cursor + trimmed.length,
            isHeading: isHeading,
          ),
        );
        cursor += trimmed.length + 1;
      } else {
        // Guard against single-line megabyte paragraphs with no newlines.
        var pos = 0;
        while (pos < trimmed.length) {
          var end = math.min(pos + _maxSingleParagraphChars, trimmed.length);
          if (end < trimmed.length) {
            final breakIdx = _findSentenceBreak(trimmed, pos, end);
            if (breakIdx > pos) end = breakIdx;
          }
          final chunk = trimmed.substring(pos, end);
          paragraphs.add(
            NativeParagraph(
              index: paragraphs.length,
              text: chunk,
              startOffset: cursor,
              endOffset: cursor + chunk.length,
            ),
          );
          cursor += chunk.length + 1;
          pos = end;
        }
      }
    }

    if (paragraphs.isEmpty && normalizedTitle.isNotEmpty) {
      paragraphs.add(
        NativeParagraph(
          index: 0,
          text: normalizedTitle,
          startOffset: 0,
          endOffset: normalizedTitle.length,
          isHeading: true,
        ),
      );
      cursor = normalizedTitle.length;
    }

    return NativeChapterDocument._(
      spineIndex: spineIndex,
      title: normalizedTitle,
      href: href,
      paragraphs: paragraphs,
      totalChars: math.max(cursor, 1),
    );
  }

  static int _findSentenceBreak(String text, int start, int maxEnd) {
    final searchFloor = math.max(start + 200, maxEnd - 200);
    for (var i = maxEnd - 1; i >= searchFloor; i--) {
      final ch = text[i];
      if (ch == '。' ||
          ch == '！' ||
          ch == '？' ||
          ch == '.' ||
          ch == '!' ||
          ch == '?') {
        return i + 1;
      }
    }
    return maxEnd;
  }

  final int spineIndex;
  final String title;
  final String href;
  final List<NativeParagraph> paragraphs;
  final int totalChars;

  bool get isEmpty => paragraphs.isEmpty;

  /// Binary-searches the paragraph index containing or immediately following
  /// [charOffset].
  int paragraphIndexForOffset(int charOffset) {
    if (paragraphs.isEmpty) return 0;
    if (charOffset <= 0) return 0;
    if (charOffset >= paragraphs.last.endOffset) {
      return paragraphs.length - 1;
    }

    var lo = 0;
    var hi = paragraphs.length - 1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      final p = paragraphs[mid];
      if (charOffset < p.startOffset) {
        hi = mid - 1;
      } else if (charOffset >= p.endOffset) {
        lo = mid + 1;
      } else {
        return mid;
      }
    }
    return lo.clamp(0, paragraphs.length - 1);
  }
}

/// Viewport-driven Flutter [TextPainter] paginator.
///
/// Computes exact, deterministic page slices for a given [(document, spec)]
/// pair. Normal chapters paginate synchronously in a few milliseconds; huge
/// single-chapter books (> 80k chars) paginate in small 6 ms frame-budgeted
/// chunks so the first paint is instant while total page count remains stable
/// and locks to the exact count as soon as chunked layout completes.
class NativeChapterPaginator {
  NativeChapterPaginator({
    required this.document,
    required this.spec,
  });

  final NativeChapterDocument document;
  final NativePageLayoutSpec spec;

  final Map<int, NativePageSlice> _forwardCache = <int, NativePageSlice>{};
  final List<NativePageSlice> _exactPages = <NativePageSlice>[];
  int _exactCursor = 0;
  bool _exactComplete = false;
  late final int _initialEstimatedPages = _computeInitialEstimatedPages();

  bool get isExactComplete => _exactComplete;
  List<NativePageSlice> get exactPages => _exactPages;

  /// Total single-column page count for this viewport + typography spec.
  /// Never fluctuates on page turns: returns the exact page count once layout
  /// finishes, or a fixed initial estimate while a huge chapter is still
  /// paginating in the background.
  int get totalPages {
    if (document.isEmpty) return 1;
    if (_exactComplete) return math.max(1, _exactPages.length);
    return math.max(_initialEstimatedPages, _exactPages.length);
  }

  /// Resolves the 0-based exact page index containing [charOffset].
  /// Requires [isExactComplete] to be true.
  int exactPageIndexForOffset(int charOffset) {
    if (_exactPages.isEmpty) return 0;
    if (charOffset <= 0) return 0;
    if (charOffset >= _exactPages.last.startCharOffset) {
      return _exactPages.length - 1;
    }
    var lo = 0;
    var hi = _exactPages.length - 1;
    while (lo <= hi) {
      final mid = (lo + hi) >> 1;
      final page = _exactPages[mid];
      if (charOffset < page.startCharOffset) {
        hi = mid - 1;
      } else if (charOffset >= page.endCharOffset) {
        lo = mid + 1;
      } else {
        return mid;
      }
    }
    return lo.clamp(0, _exactPages.length - 1);
  }

  int pageNumberForOffset(int charOffset) {
    if (document.isEmpty) return 1;
    if (_exactComplete) {
      return exactPageIndexForOffset(charOffset) + 1;
    }
    final total = totalPages;
    if (total <= 1 || document.totalChars <= 1) return 1;
    final ratio = (charOffset / document.totalChars).clamp(0.0, 1.0);
    return (ratio * (total - 1)).round() + 1;
  }

  /// Advances exact pagination from 0..document.totalChars within [budget].
  /// Returns `true` when all pages for the chapter have been computed.
  bool paginateStep({Duration budget = const Duration(milliseconds: 8)}) {
    if (_exactComplete) return true;
    if (document.isEmpty) {
      _exactComplete = true;
      return true;
    }

    final sw = Stopwatch()..start();
    while (_exactCursor < document.totalChars) {
      final slice = layoutPageForward(_exactCursor);
      if (slice.isEmpty || slice.endCharOffset <= _exactCursor) {
        break;
      }
      _exactPages.add(slice);
      _exactCursor = slice.endCharOffset;
      if (sw.elapsed >= budget) {
        return false;
      }
    }

    _exactComplete = true;
    return true;
  }

  /// Computes all exact pages synchronously (intended for normal chapters and
  /// unit tests).
  List<NativePageSlice> paginateAll() {
    while (!paginateStep(budget: const Duration(seconds: 10))) {}
    return _exactPages;
  }

  int _computeInitialEstimatedPages() {
    if (document.isEmpty) return 1;
    final avg = _defaultCharsPerPage();
    return math.max(1, (document.totalChars / math.max(40, avg)).ceil());
  }

  int _defaultCharsPerPage() {
    final charsPerLine = math.max(10, (spec.columnWidth / spec.fontSize).floor());
    final linesPerPage = math.max(
      4,
      (spec.columnHeight / (spec.fontSize * spec.lineHeight)).floor(),
    );
    return charsPerLine * linesPerPage;
  }

  /// Lays out one single column starting at [startCharOffset].
  /// When [maxCharOffset] is provided, stops strictly at or before it so
  /// backward-computed columns never overlap the following column.
  NativePageSlice layoutPageForward(
    int startCharOffset, {
    int? maxCharOffset,
  }) {
    if (document.isEmpty) {
      return const NativePageSlice(
        startCharOffset: 0,
        endCharOffset: 0,
        segments: [],
      );
    }

    final effectiveEnd = maxCharOffset != null
        ? maxCharOffset.clamp(0, document.totalChars)
        : document.totalChars;
    final clampedStart = startCharOffset.clamp(0, effectiveEnd);
    if (maxCharOffset == null) {
      final cached = _forwardCache[clampedStart];
      if (cached != null) return cached;
    }

    final segments = <NativePageSegment>[];
    var pIdx = document.paragraphIndexForOffset(clampedStart);
    var pLocalStart = 0;
    if (clampedStart > document.paragraphs[pIdx].startOffset) {
      pLocalStart = (clampedStart - document.paragraphs[pIdx].startOffset)
          .clamp(0, document.paragraphs[pIdx].text.length);
      if (pLocalStart >= document.paragraphs[pIdx].text.length) {
        pIdx++;
        pLocalStart = 0;
      }
    }

    var remainingHeight = spec.columnHeight;
    final pageStart = pIdx < document.paragraphs.length
        ? document.paragraphs[pIdx].startOffset + pLocalStart
        : document.totalChars;
    var pageEnd = pageStart;

    final bodyStyle = spec.bodyStyle(const Color(0xFF000000));
    final headingStyle = spec.headingStyle(const Color(0xFF000000));

    while (pIdx < document.paragraphs.length && remainingHeight > 0) {
      final para = document.paragraphs[pIdx];
      if (para.startOffset >= effectiveEnd) break;
      final localLimit = (effectiveEnd - para.startOffset).clamp(0, para.text.length);
      if (pLocalStart >= localLimit) {
        pIdx++;
        pLocalStart = 0;
        continue;
      }
      final remainingText = para.text.substring(pLocalStart, localLimit);
      if (remainingText.isEmpty) {
        pIdx++;
        pLocalStart = 0;
        continue;
      }

      final isParaStart = pLocalStart == 0;
      final indentPrefix = (!para.isHeading && isParaStart && spec.indentChars >= 0.5)
          ? '\u3000' * spec.indentChars.round()
          : '';
      final displayText = '$indentPrefix$remainingText';
      final style = para.isHeading ? headingStyle : bodyStyle;

      final painter = TextPainter(
        text: TextSpan(text: displayText, style: style),
        textDirection: TextDirection.ltr,
        textAlign: para.isHeading ? TextAlign.left : spec.textAlign,
      )..layout(maxWidth: spec.columnWidth);

      final paraSpacing = para.isHeading
          ? math.max(spec.paragraphSpacing, spec.fontSize * 0.9)
          : spec.paragraphSpacing;

      if (painter.height <= remainingHeight + 0.5) {
        // Whole remaining paragraph (up to effectiveEnd) fits on this page.
        final segStart = para.startOffset + pLocalStart;
        final segEnd = para.startOffset + localLimit;
        final reachedParaEnd = localLimit >= para.text.length;
        segments.add(
          NativePageSegment(
            paragraphIndex: para.index,
            text: remainingText,
            globalStart: segStart,
            globalEnd: segEnd,
            isHeading: para.isHeading,
            isParagraphStart: isParaStart,
            isParagraphEnd: reachedParaEnd,
          ),
        );
        pageEnd = reachedParaEnd ? segEnd + 1 : segEnd;
        remainingHeight -= painter.height + paraSpacing;
        if (!reachedParaEnd) break;
        pIdx++;
        pLocalStart = 0;
        continue;
      }

      // Paragraph overflows the remaining height: fit as many complete lines
      // as possible inside remainingHeight.
      final metrics = painter.computeLineMetrics();
      var fittingLines = 0;
      var usedHeight = 0.0;
      for (final line in metrics) {
        if (usedHeight + line.height <= remainingHeight + 0.5) {
          usedHeight += line.height;
          fittingLines++;
        } else {
          break;
        }
      }

      if (fittingLines == 0) {
        if (segments.isNotEmpty) {
          // Current page already has content; push this paragraph to next page.
          break;
        }
        // Page is empty (e.g. very small viewport); force at least 1 line so we
        // always make forward progress.
        fittingLines = 1;
      }

      final splitDisplayOffset = _endOffsetForLines(
        painter: painter,
        metrics: metrics,
        lineCount: fittingLines,
        totalLength: displayText.length,
      );

      final rawCharsTaken =
          (splitDisplayOffset - indentPrefix.length).clamp(1, remainingText.length);
      final sliceText = remainingText.substring(0, rawCharsTaken);
      final segStart = para.startOffset + pLocalStart;
      final segEnd = segStart + rawCharsTaken;
      final reachedParaEnd = segEnd >= para.endOffset;

      segments.add(
        NativePageSegment(
          paragraphIndex: para.index,
          text: sliceText,
          globalStart: segStart,
          globalEnd: segEnd,
          isHeading: para.isHeading,
          isParagraphStart: isParaStart,
          isParagraphEnd: reachedParaEnd,
        ),
      );
      pageEnd = reachedParaEnd ? para.endOffset + 1 : segEnd;
      break;
    }

    final result = NativePageSlice(
      startCharOffset: pageStart,
      endCharOffset: math.min(pageEnd, effectiveEnd),
      segments: segments,
    );

    // Keep cache bounded (O(1) memory).
    if (maxCharOffset == null) {
      if (_forwardCache.length > 64) {
        _forwardCache.remove(_forwardCache.keys.first);
      }
      _forwardCache[clampedStart] = result;
    }
    return result;
  }

  /// Finds the page immediately preceding [endCharOffset] by paginating forward
  /// across a small local lookback window (~5x average page chars), strictly
  /// bounded at [endCharOffset] so adjacent columns never overlap.
  NativePageSlice? layoutPageBackward(int endCharOffset) {
    if (document.isEmpty || endCharOffset <= 0) return null;
    if (_exactComplete && _exactPages.isNotEmpty) {
      final idx = exactPageIndexForOffset(endCharOffset);
      if (idx > 0 && _exactPages[idx].startCharOffset >= endCharOffset) {
        return _exactPages[idx - 1];
      }
      if (idx > 0) return _exactPages[idx - 1];
      return null;
    }

    final target = endCharOffset.clamp(0, document.totalChars);
    final windowChars = math.max(2000, _defaultCharsPerPage() * 5);
    final rawBack = math.max(0, target - windowChars);
    final startPara =
        document.paragraphs[document.paragraphIndexForOffset(rawBack)];
    var cursor = startPara.startOffset;

    NativePageSlice? previous;
    var guard = 0;
    while (cursor < target && guard < 40) {
      guard++;
      final slice = layoutPageForward(cursor, maxCharOffset: target);
      if (slice.isEmpty || slice.endCharOffset <= cursor) break;
      if (slice.endCharOffset >= target) {
        if (slice.startCharOffset < target) {
          return slice;
        }
        return previous;
      }
      previous = slice;
      cursor = slice.endCharOffset;
    }
    return previous;
  }

  int _endOffsetForLines({
    required TextPainter painter,
    required List<LineMetrics> metrics,
    required int lineCount,
    required int totalLength,
  }) {
    if (lineCount >= metrics.length) return totalLength;
    final lastLine = metrics[lineCount - 1];
    final y = lastLine.baseline - lastLine.ascent + lastLine.height * 0.5;
    // Probe inside the left edge of the target line so Skia/Impeller returns
    // that exact line's [start, end) character boundary with zero off-by-one.
    final probe = painter.getPositionForOffset(Offset(1, y));
    final boundary = painter.getLineBoundary(probe);
    var offset = boundary.end;
    if (offset <= 0) {
      final fallbackPos =
          painter.getPositionForOffset(Offset(spec.columnWidth + 4, y));
      offset = fallbackPos.offset;
    }
    return offset.clamp(1, totalLength);
  }
}
