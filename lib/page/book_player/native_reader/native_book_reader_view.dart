import 'dart:async';
import 'dart:math' as math;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/book_style.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/page/book_player/native_reader/native_chapter_paginator.dart';
import 'package:anx_reader/page/book_player/native_reader/native_markup_parser.dart';
import 'package:anx_reader/page/book_player/native_reader/native_page_widgets.dart';
import 'package:anx_reader/service/book_content/book_content.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/widgets/reading_page/style_widget.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

/// Snapshot of the current reading position emitted by [NativeBookReaderView].
class NativeReadingLocation {
  const NativeReadingLocation({
    required this.spineIndex,
    required this.charOffset,
    required this.chapterTitle,
    required this.chapterHref,
    required this.chapterCurrentPage,
    required this.chapterTotalPages,
    required this.bookPercentage,
    required this.cfi,
  });

  final int spineIndex;
  final int charOffset;
  final String chapterTitle;
  final String chapterHref;
  final int chapterCurrentPage;
  final int chapterTotalPages;
  final double bookPercentage;
  final String cfi;
}

class _RenderedSpread {
  const _RenderedSpread({
    required this.spineIndex,
    required this.left,
    this.right,
  });

  final int spineIndex;
  final NativePageSlice left;
  final NativePageSlice? right;

  int get startCharOffset => left.startCharOffset;
  int get endCharOffset => right?.endCharOffset ?? left.endCharOffset;
}

/// Controller exposing imperative navigation, style, search, and TTS highlight
/// commands on a mounted [NativeBookReaderView].
class NativeBookReaderController {
  _NativeBookReaderViewState? _state;

  bool get isAttached => _state != null && _state!.mounted;

  void _attach(_NativeBookReaderViewState state) {
    _state = state;
  }

  void _detach(_NativeBookReaderViewState state) {
    if (identical(_state, state)) {
      _state = null;
    }
  }

  Future<void> nextPage() => _state?.nextPage() ?? Future.value();
  Future<void> prevPage() => _state?.prevPage() ?? Future.value();
  Future<void> nextChapter() => _state?.nextChapter() ?? Future.value();
  Future<void> prevChapter() => _state?.prevChapter() ?? Future.value();

  Future<void> goToHref(String href) =>
      _state?.goToHref(href) ?? Future.value();

  Future<void> goToCfi(
    String cfi, {
    int? spineIndex,
    int? charOffset,
    String? highlightText,
  }) =>
      _state?.goToCfi(
        cfi,
        spineIndex: spineIndex,
        charOffset: charOffset,
        highlightText: highlightText,
      ) ??
      Future.value();

  Future<void> goToPercentage(double fraction) =>
      _state?.goToPercentage(fraction) ?? Future.value();

  Future<void> highlightTtsUnit(TtsSentenceUnit unit) =>
      _state?.highlightTtsUnit(unit) ?? Future.value();

  void clearHighlight() => _state?.clearHighlight();

  void clearSelection() => _state?.clearSelection();

  void setAnnotations(List<BookNote> notes) => _state?.setAnnotations(notes);
  void addAnnotation(BookNote note) => _state?.addAnnotation(note);
  void removeAnnotation(String cfi) => _state?.removeAnnotation(cfi);

  void updateStyle(BookStyle style) => _state?.updateStyle(style);
  void updateTheme({required Color backgroundColor, required Color textColor}) =>
      _state?.updateTheme(
        backgroundColor: backgroundColor,
        textColor: textColor,
      );
  void updatePageTurnStyle(PageTurn style) =>
      _state?.updatePageTurnStyle(style);

  String currentChapterPlainText() => _state?.currentChapterPlainText() ?? '';
  String previousContent(int count) => _state?.previousContent(count) ?? '';
}

/// Pure-Flutter "paginate first, render only visible page" reader surface
/// backed directly by [BookContentEngine] (zero WebView, O(1) GPU/memory).
class NativeBookReaderView extends StatefulWidget {
  const NativeBookReaderView({
    super.key,
    required this.bookRef,
    required this.controller,
    required this.backgroundColor,
    required this.textColor,
    required this.bookStyle,
    required this.pageTurnStyle,
    this.initialCfi,
    this.initialPercentage = 0.0,
    this.engine,
    this.initialAnnotations = const [],
    this.onTocLoaded,
    this.onRelocated,
    this.onToggleMenu,
    this.onLoadEnd,
    this.onError,
    this.onTextSelected,
    this.onAnnotationTap,
    this.onFootnoteTap,
    this.onSelectionCleared,
  });

  final BookRef bookRef;
  final NativeBookReaderController controller;
  final Color backgroundColor;
  final Color textColor;
  final BookStyle bookStyle;
  final PageTurn pageTurnStyle;
  final String? initialCfi;
  final double initialPercentage;
  final BookContentEngine? engine;
  final List<BookNote> initialAnnotations;
  final ValueChanged<List<TocItem>>? onTocLoaded;
  final ValueChanged<NativeReadingLocation>? onRelocated;
  final VoidCallback? onToggleMenu;
  final VoidCallback? onLoadEnd;
  final ValueChanged<Object>? onError;
  final ValueChanged<NativeTextSelection>? onTextSelected;
  final void Function(BookNote note, Rect normalizedRect, String? contextText)?
      onAnnotationTap;
  final void Function(String footnoteText, Rect normalizedRect)? onFootnoteTap;

  /// Called when selection is cleared or user taps the reading surface to
  /// dismiss an open context menu. Returns `true` if an overlay was dismissed.
  final bool Function()? onSelectionCleared;

  @override
  State<NativeBookReaderView> createState() => _NativeBookReaderViewState();
}

class _NativeBookReaderViewState extends State<NativeBookReaderView>
    with SingleTickerProviderStateMixin {
  late BookStyle _style;
  late Color _bgColor;
  late Color _fgColor;
  late PageTurn _pageTurnStyle;

  BookContentEngine get _engine => widget.engine ?? sharedBookContentEngine;

  int _spineCount = 0;
  int _currentSpineIndex = 0;
  int _currentCharOffset = 0;
  bool _loading = true;
  bool _notifiedLoadEnd = false;
  String? _errorMessage;

  final Map<int, NativeChapterDocument> _chapterDocs = {};
  final Map<int, NativeChapterPaginator> _paginators = {};
  NativePageLayoutSpec? _layoutSpec;
  int _columnCount = 1;
  double _lastViewportWidth = 0;
  double _lastViewportHeight = 0;
  Timer? _bgPaginateTimer;
  int _bgPaginateGeneration = 0;

  _RenderedSpread? _currentSpread;
  _RenderedSpread? _transitionFromSpread;
  int _transitionDirection = 1; // +1 forward, -1 backward
  late final AnimationController _turnAnim;

  // Interactive horizontal drag state
  bool _dragging = false;
  double _dragDeltaX = 0;
  _RenderedSpread? _dragTargetSpread;
  int _dragDirection = 0;

  // Active highlight (TTS or search jump)
  int? _highlightSpineIndex;
  int? _highlightStart;
  int? _highlightEnd;

  // Saved annotations (highlights / underlines from tb_notes)
  final List<BookNote> _annotations = [];
  final Map<int, List<NativeAnnotationRange>> _resolvedAnnotations = {};

  // Text selection & raw pointer tracking (bypasses gesture-arena conflict
  // between SelectionArea mouse-drag selection and tap/swipe page turning).
  // Separate SelectionAreas per column prevent 2-column mouse drags from
  // bleeding selection into the adjacent column.
  final FocusNode _leftSelectionFocusNode = FocusNode();
  final FocusNode _rightSelectionFocusNode = FocusNode();
  String _selectedPlainText = '';
  int _selectedColumnIndex = 0;
  int? _activePointerId;
  PointerDeviceKind? _pointerDownKind;
  Offset? _pointerDownGlobal;
  Offset? _pointerDownLocal;
  Offset? _pointerUpGlobal;
  DateTime? _pointerDownTime;
  bool _pointerMoved = false;
  bool _hadSelectionOnDown = false;
  bool _suppressNextTapUp = false;

  @override
  void initState() {
    super.initState();
    _style = widget.bookStyle;
    _bgColor = widget.backgroundColor;
    _fgColor = widget.textColor;
    _pageTurnStyle = widget.pageTurnStyle;
    _annotations.addAll(widget.initialAnnotations);
    _turnAnim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 240),
    )..addStatusListener((status) {
        if (status == AnimationStatus.completed && mounted) {
          setState(() {
            _transitionFromSpread = null;
          });
        }
      });
    widget.controller._attach(this);
    unawaited(_initializeBook());
  }

  @override
  void didUpdateWidget(covariant NativeBookReaderView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller._detach(this);
      widget.controller._attach(this);
    }
  }

  @override
  void dispose() {
    _bgPaginateTimer?.cancel();
    widget.controller._detach(this);
    _turnAnim.dispose();
    _leftSelectionFocusNode.dispose();
    _rightSelectionFocusNode.dispose();
    super.dispose();
  }

  Future<void> _initializeBook() async {
    try {
      final spineCount = await _engine.getSpineCount(widget.bookRef);
      final toc = await _engine.readToc(widget.bookRef);
      if (!mounted) return;
      _spineCount = spineCount;
      widget.onTocLoaded?.call(toc);

      var initialSpine = 0;
      final cfi = widget.initialCfi?.trim() ?? '';
      if (cfi.isNotEmpty) {
        try {
          final parsed = EpubCfiBuilder.parse(cfi);
          final parsedSpine = EpubCfiBuilder.toSpineIndex(parsed);
          if (parsedSpine != null && parsedSpine >= 0 && parsedSpine < spineCount) {
            initialSpine = parsedSpine;
          }
        } catch (_) {}
      } else if (widget.initialPercentage > 0 && spineCount > 0) {
        initialSpine = (widget.initialPercentage * spineCount)
            .floor()
            .clamp(0, spineCount - 1);
      }

      final doc = await _ensureChapterDocument(initialSpine);
      if (!mounted) return;

      var initialOffset = 0;
      if (widget.initialPercentage > 0 && spineCount > 0) {
        // Estimate intra-chapter character offset from book percentage so
        // giant 1-2 chapter books resume right near the user's last spot.
        final chapterSpan = 1.0 / spineCount;
        final chapterStartPct = initialSpine * chapterSpan;
        final localFraction =
            ((widget.initialPercentage - chapterStartPct) / chapterSpan)
                .clamp(0.0, 0.999);
        initialOffset = (localFraction * doc.totalChars).round();
        // Snap to paragraph start for clean first-line alignment.
        if (doc.paragraphs.isNotEmpty) {
          initialOffset =
              doc.paragraphs[doc.paragraphIndexForOffset(initialOffset)].startOffset;
        }
      }

      _currentSpineIndex = initialSpine;
      _currentCharOffset = initialOffset;
      _loading = false;

      if (_layoutSpec != null) {
        _rebuildCurrentSpread(animate: false);
      } else {
        setState(() {});
      }
      _notifyLoadEndOnce();
    } catch (error, stackTrace) {
      AnxLog.severe('NativeBookReaderView init failed: $error\n$stackTrace');
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorMessage = error.toString();
      });
      widget.onError?.call(error);
    }
  }

  void _notifyLoadEndOnce() {
    if (_notifiedLoadEnd) return;
    _notifiedLoadEnd = true;
    widget.onLoadEnd?.call();
  }

  Future<NativeChapterDocument> _ensureChapterDocument(int spineIndex) async {
    final existing = _chapterDocs[spineIndex];
    if (existing != null) return existing;

    final chapter = await _engine.readChapter(widget.bookRef, spineIndex);
    final format = widget.bookRef.format ?? detectBookFormat(widget.bookRef.path);
    final doc = NativeChapterDocument.fromMarkup(
      spineIndex: spineIndex,
      title: chapter.title,
      href: chapter.href,
      rawMarkup: chapter.rawMarkup,
      fallbackPlainText: chapter.plainText,
      preferHtml: format == BookFormat.mobi,
    );
    _chapterDocs[spineIndex] = doc;
    _resolveAnnotationsForChapter(spineIndex, doc);
    // Keep at most 4 chapter documents in memory.
    while (_chapterDocs.length > 4) {
      final evictKey = _chapterDocs.keys.firstWhere(
        (k) => k != _currentSpineIndex,
        orElse: () => _chapterDocs.keys.first,
      );
      _chapterDocs.remove(evictKey);
      _paginators.remove(evictKey);
      _resolvedAnnotations.remove(evictKey);
    }
    return doc;
  }

  NativeChapterPaginator? _paginatorFor(int spineIndex) {
    final spec = _layoutSpec;
    final doc = _chapterDocs[spineIndex];
    if (spec == null || doc == null) return null;
    final cached = _paginators[spineIndex];
    if (cached != null && cached.spec == spec) return cached;
    final created = NativeChapterPaginator(document: doc, spec: spec);
    // Normal chapters (< 80k chars) paginate synchronously in ~10-20 ms so the
    // page count is 100% exact immediately; giant chapters paginate in small
    // frame-budgeted chunks without blocking first paint.
    if (doc.totalChars <= 80000) {
      created.paginateAll();
    } else {
      _scheduleBackgroundPagination(spineIndex, created);
    }
    _paginators[spineIndex] = created;
    return created;
  }

  void _scheduleBackgroundPagination(
    int spineIndex,
    NativeChapterPaginator paginator,
  ) {
    _bgPaginateTimer?.cancel();
    final gen = ++_bgPaginateGeneration;

    void tick() {
      if (!mounted || gen != _bgPaginateGeneration) return;
      if (_paginators[spineIndex] != paginator) return;
      final done = paginator.paginateStep(
        budget: const Duration(milliseconds: 6),
      );
      if (done) {
        if (mounted && spineIndex == _currentSpineIndex) {
          // Snap current spread to the exact page index now that full layout
          // for this viewport is complete.
          _currentSpread = _buildSpreadAt(_currentSpineIndex, _currentCharOffset);
          if (_currentSpread != null) {
            _currentCharOffset = _currentSpread!.startCharOffset;
          }
          setState(() {});
          _emitRelocated();
        }
        return;
      }
      _bgPaginateTimer = Timer(const Duration(milliseconds: 12), tick);
    }

    _bgPaginateTimer = Timer(const Duration(milliseconds: 16), tick);
  }

  _RenderedSpread? _buildSpreadAt(int spineIndex, int charOffset) {
    final paginator = _paginatorFor(spineIndex);
    if (paginator == null) return null;
    if (paginator.isExactComplete && paginator.exactPages.isNotEmpty) {
      final rawIdx = paginator.exactPageIndexForOffset(charOffset);
      final leftIdx = _columnCount >= 2 ? (rawIdx ~/ 2) * 2 : rawIdx;
      final left = paginator.exactPages[leftIdx];
      final right = (_columnCount >= 2 && leftIdx + 1 < paginator.exactPages.length)
          ? paginator.exactPages[leftIdx + 1]
          : null;
      return _RenderedSpread(spineIndex: spineIndex, left: left, right: right);
    }
    final left = paginator.layoutPageForward(charOffset);
    NativePageSlice? right;
    if (_columnCount >= 2 &&
        left.endCharOffset < paginator.document.totalChars) {
      final candidate = paginator.layoutPageForward(left.endCharOffset);
      if (!candidate.isEmpty) {
        right = candidate;
      }
    }
    return _RenderedSpread(spineIndex: spineIndex, left: left, right: right);
  }

  _RenderedSpread? _buildSpreadBackward(int spineIndex, int beforeCharOffset) {
    final paginator = _paginatorFor(spineIndex);
    if (paginator == null || beforeCharOffset <= 0) return null;
    if (paginator.isExactComplete && paginator.exactPages.isNotEmpty) {
      final currentIdx = paginator.exactPageIndexForOffset(beforeCharOffset);
      final currentSpreadIdx = _columnCount >= 2 ? (currentIdx ~/ 2) : currentIdx;
      // If beforeCharOffset is at chapter end (entering from next chapter), show
      // the last spread of this chapter.
      final targetSpreadIdx = beforeCharOffset >= paginator.document.totalChars
          ? (_columnCount >= 2
              ? (paginator.exactPages.length - 1) ~/ 2
              : paginator.exactPages.length - 1)
          : currentSpreadIdx - 1;
      if (targetSpreadIdx < 0) return null;
      final leftIdx = _columnCount >= 2 ? targetSpreadIdx * 2 : targetSpreadIdx;
      final left = paginator.exactPages[leftIdx];
      final right = (_columnCount >= 2 && leftIdx + 1 < paginator.exactPages.length)
          ? paginator.exactPages[leftIdx + 1]
          : null;
      return _RenderedSpread(spineIndex: spineIndex, left: left, right: right);
    }
    if (_columnCount >= 2) {
      final right = paginator.layoutPageBackward(beforeCharOffset);
      if (right == null) return null;
      if (right.startCharOffset > 0) {
        final left = paginator.layoutPageBackward(right.startCharOffset);
        if (left != null) {
          return _RenderedSpread(
            spineIndex: spineIndex,
            left: left,
            right: right,
          );
        }
      }
      return _RenderedSpread(spineIndex: spineIndex, left: right);
    }
    final prev = paginator.layoutPageBackward(beforeCharOffset);
    if (prev == null) return null;
    return _RenderedSpread(spineIndex: spineIndex, left: prev);
  }

  void _rebuildCurrentSpread({required bool animate, int direction = 1}) {
    final previous = _currentSpread;
    final next = _buildSpreadAt(_currentSpineIndex, _currentCharOffset);
    if (next == null) return;
    _currentCharOffset = next.startCharOffset;

    if (animate &&
        previous != null &&
        _pageTurnStyle != PageTurn.noAnimation) {
      _transitionFromSpread = previous;
      _transitionDirection = direction;
      _currentSpread = next;
      _turnAnim.forward(from: 0.0);
    } else {
      _transitionFromSpread = null;
      _turnAnim.value = 1.0;
      _currentSpread = next;
    }

    setState(() {});
    _emitRelocated();
  }

  void _emitRelocated() {
    final doc = _chapterDocs[_currentSpineIndex];
    final paginator = _paginatorFor(_currentSpineIndex);
    if (doc == null || paginator == null || _spineCount <= 0) return;

    final rawPage = paginator.pageNumberForOffset(_currentCharOffset);
    final rawTotal = paginator.totalPages;
    final spreadPage =
        _columnCount >= 2 ? ((rawPage - 1) ~/ 2) + 1 : rawPage;
    final spreadTotal =
        _columnCount >= 2 ? math.max(1, (rawTotal / 2).ceil()) : rawTotal;

    final localFrac =
        (_currentCharOffset / math.max(1, doc.totalChars)).clamp(0.0, 1.0);
    final bookPct =
        ((_currentSpineIndex + localFrac) / _spineCount).clamp(0.0, 1.0);

    widget.onRelocated?.call(
      NativeReadingLocation(
        spineIndex: _currentSpineIndex,
        charOffset: _currentCharOffset,
        chapterTitle: doc.title,
        chapterHref: doc.href,
        chapterCurrentPage: spreadPage.clamp(1, spreadTotal),
        chapterTotalPages: spreadTotal,
        bookPercentage: bookPct,
        cfi: EpubCfiBuilder.fromSpineIndex(_currentSpineIndex),
      ),
    );
  }

  Future<void> nextPage() async {
    if (_loading || _currentSpread == null) return;
    widget.onSelectionCleared?.call();
    final doc = _chapterDocs[_currentSpineIndex];
    if (doc == null) return;

    final nextOffset = _currentSpread!.endCharOffset;
    if (nextOffset < doc.totalChars) {
      _currentCharOffset = nextOffset;
      _rebuildCurrentSpread(animate: true, direction: 1);
      return;
    }

    if (_currentSpineIndex + 1 < _spineCount) {
      await _ensureChapterDocument(_currentSpineIndex + 1);
      if (!mounted) return;
      _currentSpineIndex += 1;
      _currentCharOffset = 0;
      _rebuildCurrentSpread(animate: true, direction: 1);
    }
  }

  Future<void> prevPage() async {
    if (_loading || _currentSpread == null) return;
    widget.onSelectionCleared?.call();

    if (_currentSpread!.startCharOffset > 0) {
      final prev = _buildSpreadBackward(
        _currentSpineIndex,
        _currentSpread!.startCharOffset,
      );
      if (prev != null) {
        final previous = _currentSpread;
        _currentCharOffset = prev.startCharOffset;
        if (previous != null && _pageTurnStyle != PageTurn.noAnimation) {
          _transitionFromSpread = previous;
          _transitionDirection = -1;
          _currentSpread = prev;
          _turnAnim.forward(from: 0.0);
        } else {
          _transitionFromSpread = null;
          _currentSpread = prev;
        }
        setState(() {});
        _emitRelocated();
        return;
      }
    }

    if (_currentSpineIndex > 0) {
      final targetSpine = _currentSpineIndex - 1;
      final prevDoc = await _ensureChapterDocument(targetSpine);
      if (!mounted) return;
      final tailSpread = _buildSpreadBackward(targetSpine, prevDoc.totalChars);
      final previous = _currentSpread;
      _currentSpineIndex = targetSpine;
      _currentCharOffset = tailSpread?.startCharOffset ?? 0;
      final next = tailSpread ?? _buildSpreadAt(targetSpine, 0);
      if (next == null) return;
      if (previous != null && _pageTurnStyle != PageTurn.noAnimation) {
        _transitionFromSpread = previous;
        _transitionDirection = -1;
        _currentSpread = next;
        _turnAnim.forward(from: 0.0);
      } else {
        _transitionFromSpread = null;
        _currentSpread = next;
      }
      setState(() {});
      _emitRelocated();
    }
  }

  Future<void> nextChapter() async {
    if (_currentSpineIndex + 1 >= _spineCount) return;
    await _ensureChapterDocument(_currentSpineIndex + 1);
    if (!mounted) return;
    _currentSpineIndex += 1;
    _currentCharOffset = 0;
    _rebuildCurrentSpread(animate: true, direction: 1);
  }

  Future<void> prevChapter() async {
    if (_currentSpineIndex <= 0) return;
    await _ensureChapterDocument(_currentSpineIndex - 1);
    if (!mounted) return;
    _currentSpineIndex -= 1;
    _currentCharOffset = 0;
    _rebuildCurrentSpread(animate: true, direction: -1);
  }

  Future<void> goToHref(String href) async {
    final trimmed = href.trim();
    if (trimmed.isEmpty) return;
    if (trimmed.startsWith('#')) {
      final anchorId = trimmed.substring(1);
      final doc = _chapterDocs[_currentSpineIndex];
      final targetOffset = doc?.anchorOffsets[anchorId];
      if (targetOffset != null) {
        _currentCharOffset = targetOffset;
        _rebuildCurrentSpread(animate: false);
      }
      return;
    }
    try {
      final hashIdx = trimmed.indexOf('#');
      final pathPart = hashIdx >= 0 ? trimmed.substring(0, hashIdx) : trimmed;
      final fragment = hashIdx >= 0 ? trimmed.substring(hashIdx + 1) : '';
      final doc = await openParsedBookDocument(
        widget.bookRef.path,
        formatHint: widget.bookRef.format,
      );
      int? targetSpine;
      try {
        targetSpine = doc.resolveHref(pathPart);
      } finally {
        await doc.close();
      }
      if (targetSpine == null || targetSpine < 0 || targetSpine >= _spineCount) {
        return;
      }
      final chapterDoc = await _ensureChapterDocument(targetSpine);
      if (!mounted) return;
      _currentSpineIndex = targetSpine;
      _currentCharOffset = fragment.isNotEmpty
          ? (chapterDoc.anchorOffsets[fragment] ?? 0)
          : 0;
      _rebuildCurrentSpread(animate: false);
    } catch (error) {
      AnxLog.warning('NativeBookReaderView goToHref failed: $error');
    }
  }

  Future<void> goToCfi(
    String cfi, {
    int? spineIndex,
    int? charOffset,
    String? highlightText,
  }) async {
    final trimmed = cfi.trim();
    if (_spineCount <= 0) return;

    var targetSpine = spineIndex ?? _currentSpineIndex;
    ParsedCfi? parsed;
    if (spineIndex == null && trimmed.isNotEmpty) {
      try {
        parsed = EpubCfiBuilder.parse(trimmed);
        final parsedSpine = EpubCfiBuilder.toSpineIndex(parsed);
        if (parsedSpine != null &&
            parsedSpine >= 0 &&
            parsedSpine < _spineCount) {
          targetSpine = parsedSpine;
        }
      } catch (_) {}
    }
    targetSpine = targetSpine.clamp(0, _spineCount - 1);

    final doc = await _ensureChapterDocument(targetSpine);
    if (!mounted) return;

    var resolvedOffset = 0;
    int? hlStart;
    int? hlEnd;

    final trimmedHighlight = highlightText?.trim() ?? '';
    if (trimmedHighlight.isNotEmpty) {
      final found = _findTextOffsetInDoc(
        doc,
        trimmedHighlight,
        hintOffset: charOffset,
      );
      if (found != null) {
        resolvedOffset = found.$1;
        hlStart = found.$1;
        hlEnd = found.$2;
      } else if (charOffset != null) {
        resolvedOffset = charOffset.clamp(0, doc.totalChars);
      }
    } else if (charOffset != null) {
      resolvedOffset = charOffset.clamp(0, doc.totalChars);
    } else if (trimmed.contains('!')) {
      // Standard EPUB CFI (e.g. bookmark / note / WebView position): resolve
      // its DOM node text and locate it in the native chapter document.
      final snippet = await _extractCfiAnchorText(targetSpine, trimmed);
      if (!mounted) return;
      if (snippet != null && snippet.isNotEmpty) {
        final found = _findTextOffsetInDoc(doc, snippet);
        if (found != null) {
          resolvedOffset = found.$1;
        }
      }
    }

    if (hlStart != null && hlEnd != null) {
      _highlightSpineIndex = targetSpine;
      _highlightStart = hlStart;
      _highlightEnd = hlEnd;
    }

    _currentSpineIndex = targetSpine;
    final paginator = _paginatorFor(targetSpine);
    if (paginator != null && paginator.isExactComplete) {
      _currentCharOffset = resolvedOffset;
    } else if (doc.paragraphs.isNotEmpty) {
      _currentCharOffset =
          doc.paragraphs[doc.paragraphIndexForOffset(resolvedOffset)].startOffset;
    } else {
      _currentCharOffset = 0;
    }
    _rebuildCurrentSpread(animate: false);
  }

  Future<String?> _extractCfiAnchorText(int spineIndex, String cfi) async {
    try {
      final chapter = await _engine.readChapter(widget.bookRef, spineIndex);
      if (chapter.rawMarkup.trim().isEmpty) return null;
      final format = widget.bookRef.format ?? detectBookFormat(widget.bookRef.path);
      final xmlDoc = XmlDoc.parseXhtmlOrHtml(
        chapter.rawMarkup,
        preferHtml: format == BookFormat.mobi,
      );
      final parsed = EpubCfiBuilder.parse(EpubCfiBuilder.collapse(cfi));
      final segments = parsed.segments;
      if (segments == null || segments.length < 2) return null;
      final resolved = EpubCfiBuilder.resolveNode(
        xmlDoc.documentElement,
        segments.last,
      );
      final node = resolved.node;
      if (node == null) return null;
      final rawText = node.textContent.trim();
      if (rawText.isEmpty) return null;
      final start = (resolved.offset ?? 0).clamp(0, rawText.length);
      final tail = rawText.substring(start).trim();
      final candidate = tail.length >= 6 ? tail : rawText;
      return candidate.length > 32 ? candidate.substring(0, 32) : candidate;
    } catch (_) {
      return null;
    }
  }

  Future<void> goToPercentage(double fraction) async {
    if (_spineCount <= 0) return;
    final clamped = fraction.clamp(0.0, 0.9999);
    final exactSpine = clamped * _spineCount;
    final targetSpine = exactSpine.floor().clamp(0, _spineCount - 1);
    final localFrac = (exactSpine - targetSpine).clamp(0.0, 0.999);

    final doc = await _ensureChapterDocument(targetSpine);
    if (!mounted) return;

    var offset = (localFrac * doc.totalChars).round();
    if (doc.paragraphs.isNotEmpty) {
      offset = doc.paragraphs[doc.paragraphIndexForOffset(offset)].startOffset;
    }

    _currentSpineIndex = targetSpine;
    _currentCharOffset = offset;
    _rebuildCurrentSpread(animate: false);
  }

  Future<void> highlightTtsUnit(TtsSentenceUnit unit) async {
    final targetSpine =
        unit.spineIndex.clamp(0, math.max(0, _spineCount - 1)).toInt();
    final doc = await _ensureChapterDocument(targetSpine);
    if (!mounted) return;

    final found = _findTextOffsetInDoc(
      doc,
      unit.text,
      hintOffset: unit.charOffset,
    );
    final start =
        (found?.$1 ?? unit.charOffset.clamp(0, doc.totalChars)).toInt();
    final end =
        (found?.$2 ?? math.min(start + unit.text.length, doc.totalChars))
            .toInt();

    _highlightSpineIndex = targetSpine;
    _highlightStart = start;
    _highlightEnd = end;

    final needsJump = targetSpine != _currentSpineIndex ||
        _currentSpread == null ||
        start < _currentSpread!.startCharOffset ||
        start >= _currentSpread!.endCharOffset;

    if (needsJump) {
      _currentSpineIndex = targetSpine;
      final paraStart = doc.paragraphs.isEmpty
          ? 0
          : doc.paragraphs[doc.paragraphIndexForOffset(start)].startOffset;
      _currentCharOffset = paraStart;
      _rebuildCurrentSpread(animate: false);
    } else {
      setState(() {});
    }
  }

  void clearHighlight() {
    if (_highlightSpineIndex == null) return;
    setState(() {
      _highlightSpineIndex = null;
      _highlightStart = null;
      _highlightEnd = null;
    });
  }

  void clearSelection() {
    _selectedPlainText = '';
    if (_leftSelectionFocusNode.hasFocus) {
      _leftSelectionFocusNode.unfocus();
    }
    if (_rightSelectionFocusNode.hasFocus) {
      _rightSelectionFocusNode.unfocus();
    }
  }

  void setAnnotations(List<BookNote> notes) {
    _annotations
      ..clear()
      ..addAll(notes);
    _resolvedAnnotations.clear();
    for (final entry in _chapterDocs.entries) {
      _resolveAnnotationsForChapter(entry.key, entry.value);
    }
    if (mounted) setState(() {});
  }

  void addAnnotation(BookNote note) {
    _annotations.removeWhere((n) =>
        (note.id != null && n.id == note.id) || n.cfi == note.cfi);
    _annotations.add(note);
    final currentDoc = _chapterDocs[_currentSpineIndex];
    if (currentDoc != null) {
      _resolveAnnotationsForChapter(_currentSpineIndex, currentDoc);
    }
    if (mounted) setState(() {});
  }

  void removeAnnotation(String cfi) {
    _annotations.removeWhere((n) => n.cfi == cfi);
    for (final entry in _chapterDocs.entries) {
      _resolveAnnotationsForChapter(entry.key, entry.value);
    }
    if (mounted) setState(() {});
  }

  void _resolveAnnotationsForChapter(int spineIndex, NativeChapterDocument doc) {
    final resolved = <NativeAnnotationRange>[];
    for (final note in _annotations) {
      if (note.type == 'bookmark') continue;
      int? noteSpine;
      int? cfiStartHint;
      int? cfiEndHint;
      try {
        final parsed = EpubCfiBuilder.parse(note.cfi);
        noteSpine = EpubCfiBuilder.toSpineIndex(parsed);
      } catch (_) {}
      if (noteSpine == null) {
        final spineMatch = RegExp(r'/6/(\d+)!').firstMatch(note.cfi);
        if (spineMatch != null) {
          final step = int.tryParse(spineMatch.group(1)!);
          if (step != null && step >= 2 && step.isEven) {
            noteSpine = step ~/ 2 - 1;
          }
        }
      }
      final nativeRangeMatch =
          RegExp(r'/4/2/1:(\d+),/4/2/1:(\d+)').firstMatch(note.cfi);
      if (nativeRangeMatch != null) {
        cfiStartHint = int.tryParse(nativeRangeMatch.group(1)!);
        cfiEndHint = int.tryParse(nativeRangeMatch.group(2)!);
      } else {
        final singleOffset = RegExp(r':(\d+)').firstMatch(note.cfi);
        if (singleOffset != null) {
          cfiStartHint = int.tryParse(singleOffset.group(1)!);
        }
      }

      if (noteSpine != null && noteSpine != spineIndex) continue;

      final content = note.content.replaceAll('\u3000', '').trim();
      if (content.isEmpty && (cfiStartHint == null || cfiEndHint == null)) {
        continue;
      }

      var found = (cfiStartHint != null &&
              cfiEndHint != null &&
              cfiEndHint > cfiStartHint &&
              cfiStartHint >= 0 &&
              cfiEndHint <= doc.totalChars)
          ? _verifyExactDocRange(doc, cfiStartHint, cfiEndHint, content)
          : null;

      found ??= content.isNotEmpty
          ? _findTextOffsetInDoc(
              doc,
              content,
              hintOffset: cfiStartHint,
            )
          : null;

      if (found == null &&
          cfiStartHint != null &&
          cfiEndHint != null &&
          cfiEndHint > cfiStartHint) {
        final clampedStart = cfiStartHint.clamp(0, doc.totalChars);
        final clampedEnd = cfiEndHint.clamp(clampedStart, doc.totalChars);
        if (clampedEnd > clampedStart) {
          found = (clampedStart, clampedEnd);
        }
      }
      if (found == null) continue;

      resolved.add(
        NativeAnnotationRange(
          note: note,
          spineIndex: spineIndex,
          startOffset: found.$1,
          endOffset: found.$2,
          color: _parseNoteColor(note.color),
        ),
      );
    }
    _resolvedAnnotations[spineIndex] = resolved;
  }

  Color _parseNoteColor(String raw) {
    final cleaned = raw.trim().replaceFirst('#', '');
    if (cleaned.length == 6) {
      final value = int.tryParse('FF$cleaned', radix: 16);
      if (value != null) return Color(value);
    } else if (cleaned.length == 8) {
      final value = int.tryParse(cleaned, radix: 16);
      if (value != null) return Color(value);
    }
    return const Color(0xFFFFD54F);
  }

  Rect _globalPointToNormalizedRect(Offset globalPos) {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) {
      return const Rect.fromLTRB(0.3, 0.4, 0.7, 0.5);
    }
    final local = box.globalToLocal(globalPos);
    final w = math.max(1.0, box.size.width);
    final h = math.max(1.0, box.size.height);
    final cx = (local.dx / w).clamp(0.05, 0.95);
    final cy = (local.dy / h).clamp(0.05, 0.95);
    return Rect.fromLTRB(
      (cx - 0.08).clamp(0.0, 1.0),
      (cy - 0.03).clamp(0.0, 1.0),
      (cx + 0.08).clamp(0.0, 1.0),
      (cy + 0.03).clamp(0.0, 1.0),
    );
  }

  Rect _selectionNormalizedRect() {
    final p1 = _pointerDownGlobal;
    final p2 = _pointerUpGlobal;
    if (p1 == null || p2 == null) {
      return _globalPointToNormalizedRect(p2 ?? p1 ?? Offset.zero);
    }
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) {
      return const Rect.fromLTRB(0.3, 0.4, 0.7, 0.5);
    }
    final l1 = box.globalToLocal(p1);
    final l2 = box.globalToLocal(p2);
    final w = math.max(1.0, box.size.width);
    final h = math.max(1.0, box.size.height);
    return Rect.fromLTRB(
      (math.min(l1.dx, l2.dx) / w).clamp(0.0, 1.0),
      (math.min(l1.dy, l2.dy) / h).clamp(0.0, 1.0),
      (math.max(l1.dx, l2.dx) / w).clamp(0.0, 1.0),
      (math.max(l1.dy, l2.dy) / h).clamp(0.0, 1.0),
    );
  }

  String _extractContextAround(
    NativeChapterDocument doc,
    int startOffset,
    int endOffset,
  ) {
    final pIdx = doc.paragraphIndexForOffset(startOffset);
    if (pIdx < 0 || pIdx >= doc.paragraphs.length) return '';
    final paraText = doc.paragraphs[pIdx].text;
    if (paraText.length <= 240) return paraText;
    final localStart = (startOffset - doc.paragraphs[pIdx].startOffset)
        .clamp(0, paraText.length);
    final localEnd =
        (endOffset - doc.paragraphs[pIdx].startOffset).clamp(localStart, paraText.length);
    final ctxStart = math.max(0, localStart - 80);
    final ctxEnd = math.min(paraText.length, localEnd + 80);
    return paraText.substring(ctxStart, ctxEnd);
  }

  (int, int)? _verifyExactDocRange(
    NativeChapterDocument doc,
    int start,
    int end,
    String expectedContent,
  ) {
    if (expectedContent.isEmpty) return (start, end);
    final normExpected =
        expectedContent.replaceAll(RegExp(r'\s+'), '').toLowerCase();
    if (normExpected.isEmpty) return (start, end);

    final buf = StringBuffer();
    final startIdx = doc.paragraphIndexForOffset(start);
    final endIdx = doc.paragraphIndexForOffset(math.max(start, end - 1));
    for (var i = startIdx; i <= endIdx && i < doc.paragraphs.length; i++) {
      final p = doc.paragraphs[i];
      if (p.endOffset <= start || p.startOffset >= end) continue;
      final ls = (start - p.startOffset).clamp(0, p.text.length);
      final le = (end - p.startOffset).clamp(ls, p.text.length);
      if (le > ls) {
        buf.write(p.text.substring(ls, le));
      }
    }
    final normActual =
        buf.toString().replaceAll(RegExp(r'\s+'), '').toLowerCase();
    return normActual == normExpected ? (start, end) : null;
  }

  (int, int)? _findTextOffsetInSegments(
    List<NativePageSegment> segments,
    String needle,
  ) {
    final cleaned = needle.replaceAll('\u3000', '').trim();
    if (cleaned.isEmpty || segments.isEmpty) return null;

    if (cleaned.contains('\n')) {
      final lines = cleaned
          .split(RegExp(r'\r?\n'))
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList();
      if (lines.length >= 2) {
        final firstLower = lines.first.toLowerCase();
        final lastLower = lines.last.toLowerCase();
        for (var i = 0; i < segments.length; i++) {
          final sFirst = segments[i];
          final firstHit = sFirst.text.toLowerCase().indexOf(firstLower);
          if (firstHit < 0) continue;
          for (var j = i; j < segments.length; j++) {
            final sLast = segments[j];
            final searchFrom = j == i ? firstHit + lines.first.length : 0;
            if (searchFrom > sLast.text.length) continue;
            final lastHit =
                sLast.text.toLowerCase().indexOf(lastLower, searchFrom);
            if (lastHit >= 0) {
              return (
                sFirst.globalStart + firstHit,
                sLast.globalStart + lastHit + lines.last.length,
              );
            }
          }
        }
      }
    }

    final lowerNeedle = cleaned.toLowerCase();
    for (final seg in segments) {
      final hit = seg.text.toLowerCase().indexOf(lowerNeedle);
      if (hit >= 0) {
        final start = seg.globalStart + hit;
        return (start, start + cleaned.length);
      }
    }
    return null;
  }

  void _emitCurrentSelectionIfReady() {
    final raw = _selectedPlainText.replaceAll('\u3000', '').trim();
    if (raw.isEmpty) return;
    final spread = _currentSpread;
    final doc = _chapterDocs[_currentSpineIndex];
    if (spread == null || doc == null) return;

    // Scope lookup strictly to the column whose SelectionArea emitted the
    // selection so duplicate words in the other column are never highlighted.
    final bool isRightCol =
        _columnCount >= 2 && _selectedColumnIndex == 1 && spread.right != null;
    final primarySlice = isRightCol ? spread.right! : spread.left;
    final primarySegments = primarySlice.segments;
    final hintOffset = primarySlice.startCharOffset;

    final found = _findTextOffsetInSegments(primarySegments, raw) ??
        _findTextOffsetInDoc(
          doc,
          raw,
          hintOffset: hintOffset,
        );
    final start = found?.$1 ?? hintOffset;
    final end = found?.$2 ?? math.min(doc.totalChars, start + raw.length);
    final spineStep = (_currentSpineIndex + 1) * 2;
    // Standard 2-comma EPUB range CFI: epubcfi(parent,start,end)
    final cfi = 'epubcfi(/6/$spineStep!,/4/2/1:$start,/4/2/1:$end)';
    final normRect = _selectionNormalizedRect();
    final ctxText = _extractContextAround(doc, start, end);

    _suppressNextTapUp = true;
    widget.onTextSelected?.call(
      NativeTextSelection(
        text: raw,
        cfi: cfi,
        spineIndex: _currentSpineIndex,
        startOffset: start,
        endOffset: end,
        normalizedRect: normRect,
        contextText: ctxText,
      ),
    );
  }

  Future<void> _handleFootnoteTap(String href, Offset globalPos) async {
    _suppressNextTapUp = true;
    final normRect = _globalPointToNormalizedRect(globalPos);
    final text = await _resolveFootnoteText(href);
    if (!mounted) return;
    final displayText = (text != null && text.isNotEmpty)
        ? text
        : 'Footnote ($href)';
    if (widget.onFootnoteTap != null) {
      widget.onFootnoteTap!(displayText, normRect);
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      builder: (sheetCtx) => Padding(
        padding: const EdgeInsets.all(20),
        child: SingleChildScrollView(
          child: Text(
            displayText,
            style: TextStyle(fontSize: _style.fontSize * 15, height: 1.5),
          ),
        ),
      ),
    );
  }

  Future<String?> _resolveFootnoteText(String href) async {
    final trimmed = href.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.startsWith('#')) {
      final id = trimmed.substring(1);
      final currentDoc = _chapterDocs[_currentSpineIndex];
      final cached = currentDoc?.footnotes[id];
      if (cached != null && cached.isNotEmpty) return cached;
      try {
        final chapter = await _engine.readChapter(widget.bookRef, _currentSpineIndex);
        final format = widget.bookRef.format ?? detectBookFormat(widget.bookRef.path);
        return NativeMarkupParser.extractElementTextById(
          chapter.rawMarkup,
          id,
          preferHtml: format == BookFormat.mobi,
        );
      } catch (_) {
        return null;
      }
    }

    // Cross-chapter footnote reference, e.g. notes.xhtml#fn3.
    final hashIdx = trimmed.indexOf('#');
    final pathPart = hashIdx >= 0 ? trimmed.substring(0, hashIdx) : trimmed;
    final targetId = hashIdx >= 0 ? trimmed.substring(hashIdx + 1) : '';
    try {
      final parsed = await openParsedBookDocument(
        widget.bookRef.path,
        formatHint: widget.bookRef.format,
      );
      int? targetSpine;
      try {
        targetSpine = parsed.resolveHref(pathPart);
      } finally {
        await parsed.close();
      }
      if (targetSpine == null) return null;
      final chapter = await _engine.readChapter(widget.bookRef, targetSpine);
      if (targetId.isEmpty) {
        final plain = chapter.plainText.trim();
        return plain.length > 600 ? '${plain.substring(0, 600)}…' : plain;
      }
      final format = widget.bookRef.format ?? detectBookFormat(widget.bookRef.path);
      return NativeMarkupParser.extractElementTextById(
        chapter.rawMarkup,
        targetId,
        preferHtml: format == BookFormat.mobi,
      );
    } catch (_) {
      return null;
    }
  }

  void _handleAnnotationTap(BookNote note, Offset globalPos) {
    _suppressNextTapUp = true;
    final normRect = _globalPointToNormalizedRect(globalPos);
    final doc = _chapterDocs[_currentSpineIndex];
    String? ctxText;
    if (doc != null) {
      final found = _findTextOffsetInDoc(doc, note.content);
      if (found != null) {
        ctxText = _extractContextAround(doc, found.$1, found.$2);
      }
    }
    widget.onAnnotationTap?.call(note, normRect, ctxText);
  }

  (int, int)? _findTextOffsetInDoc(
    NativeChapterDocument doc,
    String needle, {
    int? hintOffset,
  }) {
    if (needle.isEmpty || doc.paragraphs.isEmpty) return null;
    final cleaned = needle.replaceAll('\u3000', '').trim();
    if (cleaned.isEmpty) return null;
    final hintPara =
        hintOffset != null ? doc.paragraphIndexForOffset(hintOffset) : 0;

    // Multi-paragraph selection (contains newline): match first line in para i
    // and last line in para j >= i.
    if (cleaned.contains('\n')) {
      final lines = cleaned
          .split(RegExp(r'\r?\n'))
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toList();
      if (lines.length >= 2) {
        final firstLower = lines.first.toLowerCase();
        final lastLower = lines.last.toLowerCase();
        for (var delta = 0; delta < doc.paragraphs.length; delta++) {
          for (final sign in delta == 0 ? const [0] : const [1, -1]) {
            final idx = hintPara + sign * delta;
            if (idx < 0 || idx >= doc.paragraphs.length) continue;
            final pFirst = doc.paragraphs[idx];
            final firstHit = pFirst.text.toLowerCase().indexOf(firstLower);
            if (firstHit < 0) continue;
            final maxLookahead = math.min(
              doc.paragraphs.length - 1,
              idx + lines.length + 2,
            );
            for (var j = idx + 1; j <= maxLookahead; j++) {
              final pLast = doc.paragraphs[j];
              final lastHit = pLast.text.toLowerCase().indexOf(lastLower);
              if (lastHit >= 0) {
                return (
                  pFirst.startOffset + firstHit,
                  pLast.startOffset + lastHit + lines.last.length,
                );
              }
            }
          }
        }
      }
    }

    final lowerNeedle = cleaned.toLowerCase();
    // Search near hint first for O(1) TTS/annotation alignment, picking the
    // occurrence closest to hintOffset when the needle repeats in a paragraph.
    for (var delta = 0; delta < doc.paragraphs.length; delta++) {
      for (final sign in delta == 0 ? const [0] : const [1, -1]) {
        final idx = hintPara + sign * delta;
        if (idx < 0 || idx >= doc.paragraphs.length) continue;
        final p = doc.paragraphs[idx];
        final lowerText = p.text.toLowerCase();
        var bestHit = -1;
        var bestDist = 1 << 30;
        var searchFrom = 0;
        while (true) {
          final hit = lowerText.indexOf(lowerNeedle, searchFrom);
          if (hit < 0) break;
          if (hintOffset == null) {
            bestHit = hit;
            break;
          }
          final dist = (p.startOffset + hit - hintOffset).abs();
          if (dist < bestDist) {
            bestDist = dist;
            bestHit = hit;
          }
          searchFrom = hit + 1;
        }
        if (bestHit >= 0) {
          final start = p.startOffset + bestHit;
          return (start, start + cleaned.length);
        }
      }
    }
    return null;
  }

  void updateStyle(BookStyle style) {
    _style = style;
    _paginators.clear();
    _layoutSpec = null;
    setState(() {});
  }

  void updateTheme({required Color backgroundColor, required Color textColor}) {
    setState(() {
      _bgColor = backgroundColor;
      _fgColor = textColor;
    });
  }

  void updatePageTurnStyle(PageTurn style) {
    setState(() {
      _pageTurnStyle = style;
    });
  }

  String currentChapterPlainText() {
    final doc = _chapterDocs[_currentSpineIndex];
    if (doc == null) return '';
    return doc.paragraphs.map((p) => p.text).join('\n');
  }

  String previousContent(int count) {
    final doc = _chapterDocs[_currentSpineIndex];
    if (doc == null || count <= 0) return '';
    final full = currentChapterPlainText();
    final end = _currentCharOffset.clamp(0, full.length);
    final start = math.max(0, end - count);
    return full.substring(start, end);
  }

  void _syncLayoutForSize(Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    final maxCols = _style.maxColumnCount;
    final useTwoCols = maxCols == 2 ||
        (maxCols == 0 && size.width >= _style.columnThreshold);
    final columns = useTwoCols ? 2 : 1;

    final sidePad = (_style.sideMargin * 4.0).clamp(16.0, 96.0);
    final topPad = _style.topMargin.clamp(28.0, 140.0);
    final bottomPad = _style.bottomMargin.clamp(28.0, 120.0);
    const columnGap = 48.0;

    final usableWidth = math.max(120.0, size.width - sidePad * 2);
    final columnWidth =
        columns == 2 ? (usableWidth - columnGap) / 2 : usableWidth;
    final columnHeight = math.max(120.0, size.height - topPad - bottomPad);

    String? fontFamily;
    try {
      fontFamily = Prefs().font.name;
    } catch (_) {
      fontFamily = null;
    }
    final nextSpec = NativePageLayoutSpec.fromBookStyle(
      style: _style,
      columnWidth: columnWidth,
      columnHeight: columnHeight,
      alignment: Prefs().textAlignment,
      fontFamily: fontFamily,
    );

    final changed = _layoutSpec != nextSpec ||
        _columnCount != columns ||
        (size.width - _lastViewportWidth).abs() > 1 ||
        (size.height - _lastViewportHeight).abs() > 1;

    if (!changed) return;

    _layoutSpec = nextSpec;
    _columnCount = columns;
    _lastViewportWidth = size.width;
    _lastViewportHeight = size.height;
    _bgPaginateTimer?.cancel();
    _bgPaginateGeneration++;
    _paginators.clear();

    if (!_loading && _chapterDocs.containsKey(_currentSpineIndex)) {
      _currentSpread = _buildSpreadAt(_currentSpineIndex, _currentCharOffset);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _emitRelocated();
      });
    }
  }

  void _handlePointerDown(PointerDownEvent event) {
    // Ignore right-click / middle-click on mouse.
    if (event.kind == PointerDeviceKind.mouse &&
        event.buttons != kPrimaryButton) {
      return;
    }
    _activePointerId = event.pointer;
    _pointerDownKind = event.kind;
    _pointerDownGlobal = event.position;
    _pointerDownLocal = event.localPosition;
    _pointerUpGlobal = event.position;
    _pointerDownTime = DateTime.now();
    _pointerMoved = false;
    _hadSelectionOnDown = _selectedPlainText.trim().isNotEmpty;
    _suppressNextTapUp = false;
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (event.pointer != _activePointerId || _pointerDownGlobal == null) {
      return;
    }
    final delta = event.position - _pointerDownGlobal!;
    if (!_pointerMoved && delta.distance > 8.0) {
      _pointerMoved = true;
    }

    // Never intercept mouse drags: let SelectionArea own mouse drag-selection
    // cleanly without any competing HorizontalDragGestureRecognizer.
    if (_pointerDownKind != PointerDeviceKind.touch || _hadSelectionOnDown) {
      return;
    }
    if (_loading ||
        _currentSpread == null ||
        _pageTurnStyle == PageTurn.noAnimation) {
      return;
    }

    if (!_dragging) {
      if (delta.dx.abs() > 14.0 && delta.dx.abs() > delta.dy.abs() * 1.2) {
        _turnAnim.stop();
        _transitionFromSpread = null;
        _dragging = true;
        _dragDeltaX = delta.dx;
        _dragDirection = _dragDeltaX < 0 ? 1 : -1;
        _dragTargetSpread = _previewAdjacentSpread(_dragDirection);
        setState(() {});
      }
      return;
    }

    _dragDeltaX = delta.dx;
    final nextDir = _dragDeltaX < 0 ? 1 : -1;
    if (nextDir != _dragDirection) {
      _dragDirection = nextDir;
      _dragTargetSpread = _previewAdjacentSpread(nextDir);
    }
    setState(() {});
  }

  void _handlePointerUp(PointerUpEvent event, Size size) {
    if (event.pointer != _activePointerId) return;
    _activePointerId = null;
    _pointerUpGlobal = event.position;

    if (_dragging) {
      final elapsedMs = math.max(
        1,
        DateTime.now().difference(_pointerDownTime ?? DateTime.now()).inMilliseconds,
      );
      final velocity = (_dragDeltaX / elapsedMs) * 1000.0;
      final commitForward =
          _dragDeltaX < -size.width * 0.18 || velocity < -350;
      final commitBackward =
          _dragDeltaX > size.width * 0.18 || velocity > 350;

      setState(() {
        _dragging = false;
        _dragDeltaX = 0;
        _dragTargetSpread = null;
        _dragDirection = 0;
      });

      if (commitForward) {
        unawaited(nextPage());
      } else if (commitBackward) {
        unawaited(prevPage());
      }
      return;
    }

    final moved = _pointerMoved;
    final hadSelection = _hadSelectionOnDown;
    final localTap = _pointerDownLocal ?? event.localPosition;
    final elapsedMs = DateTime.now()
        .difference(_pointerDownTime ?? DateTime.now())
        .inMilliseconds;

    // Defer to microtask (not addPostFrameCallback, which never runs if no
    // frame is scheduled) so SelectionArea and inline TapGestureRecognizers
    // finish handling this pointer-up synchronously first.
    Future.microtask(() {
      if (!mounted) return;
      if (_suppressNextTapUp) {
        _suppressNextTapUp = false;
        return;
      }

      final hasSelectionNow = _selectedPlainText.trim().isNotEmpty;
      if (hasSelectionNow && (moved || !hadSelection)) {
        _emitCurrentSelectionIfReady();
        return;
      }

      if (moved) return;

      if (hadSelection) {
        clearSelection();
        widget.onSelectionCleared?.call();
        return;
      }

      if (widget.onSelectionCleared?.call() == true) {
        clearSelection();
        return;
      }

      if (elapsedMs > 500) return;

      final ratio = localTap.dx / math.max(1.0, size.width);
      if (ratio < 0.30) {
        unawaited(prevPage());
      } else if (ratio > 0.70) {
        unawaited(nextPage());
      } else {
        widget.onToggleMenu?.call();
      }
    });
  }

  void _handlePointerCancel(PointerCancelEvent event) {
    if (event.pointer != _activePointerId) return;
    _activePointerId = null;
    if (_dragging) {
      setState(() {
        _dragging = false;
        _dragDeltaX = 0;
        _dragTargetSpread = null;
        _dragDirection = 0;
      });
    }
  }

  _RenderedSpread? _previewAdjacentSpread(int direction) {
    final spread = _currentSpread;
    final doc = _chapterDocs[_currentSpineIndex];
    if (spread == null || doc == null) return null;
    if (direction > 0) {
      if (spread.endCharOffset < doc.totalChars) {
        return _buildSpreadAt(_currentSpineIndex, spread.endCharOffset);
      }
      if (_chapterDocs.containsKey(_currentSpineIndex + 1)) {
        return _buildSpreadAt(_currentSpineIndex + 1, 0);
      }
      return null;
    } else {
      if (spread.startCharOffset > 0) {
        return _buildSpreadBackward(_currentSpineIndex, spread.startCharOffset);
      }
      final prevDoc = _chapterDocs[_currentSpineIndex - 1];
      if (prevDoc != null) {
        return _buildSpreadBackward(_currentSpineIndex - 1, prevDoc.totalChars);
      }
      return null;
    }
  }

  Widget _wrapColumnSelection({
    required int columnIndex,
    required bool interactive,
    required Widget child,
  }) {
    if (!interactive) return child;
    final focusNode =
        columnIndex == 0 ? _leftSelectionFocusNode : _rightSelectionFocusNode;
    return SelectionArea(
      focusNode: focusNode,
      contextMenuBuilder: (_, __) => const SizedBox.shrink(),
      onSelectionChanged: (content) {
        final text = content?.plainText ?? '';
        if (text.isNotEmpty) {
          _selectedColumnIndex = columnIndex;
          _selectedPlainText = text;
        } else if (_selectedColumnIndex == columnIndex) {
          _selectedPlainText = '';
        }
      },
      child: child,
    );
  }

  Widget _buildSpreadSurface(
    _RenderedSpread spread,
    Size viewportSize, {
    bool interactive = true,
  }) {
    final spec = _layoutSpec;
    if (spec == null) return ColoredBox(color: _bgColor);

    final sidePad = (_style.sideMargin * 4.0).clamp(16.0, 96.0);
    final topPad = _style.topMargin.clamp(28.0, 140.0);
    final bottomPad = _style.bottomMargin.clamp(28.0, 120.0);
    const columnGap = 48.0;

    final highlightRange = _highlightSpineIndex == spread.spineIndex &&
            _highlightStart != null &&
            _highlightEnd != null
        ? (_highlightStart!, _highlightEnd!)
        : null;
    final chapterAnnotations =
        _resolvedAnnotations[spread.spineIndex] ?? const <NativeAnnotationRange>[];

    return RepaintBoundary(
      child: ColoredBox(
        color: _bgColor,
        child: Padding(
          padding: EdgeInsets.fromLTRB(sidePad, topPad, sidePad, bottomPad),
          child: _columnCount == 2
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: spec.columnWidth,
                      height: spec.columnHeight,
                      child: _wrapColumnSelection(
                        columnIndex: 0,
                        interactive: interactive,
                        child: NativePageColumn(
                          slice: spread.left,
                          spec: spec,
                          textColor: _fgColor,
                          backgroundColor: _bgColor,
                          bookRef: widget.bookRef,
                          engine: _engine,
                          highlightRange: highlightRange,
                          annotations: chapterAnnotations,
                          onFootnoteTap: _handleFootnoteTap,
                          onLinkTap: goToHref,
                          onAnnotationTap: _handleAnnotationTap,
                        ),
                      ),
                    ),
                    const SizedBox(width: columnGap),
                    SizedBox(
                      width: spec.columnWidth,
                      height: spec.columnHeight,
                      child: spread.right != null
                          ? _wrapColumnSelection(
                              columnIndex: 1,
                              interactive: interactive,
                              child: NativePageColumn(
                                slice: spread.right!,
                                spec: spec,
                                textColor: _fgColor,
                                backgroundColor: _bgColor,
                                bookRef: widget.bookRef,
                                engine: _engine,
                                highlightRange: highlightRange,
                                annotations: chapterAnnotations,
                                onFootnoteTap: _handleFootnoteTap,
                                onLinkTap: goToHref,
                                onAnnotationTap: _handleAnnotationTap,
                              ),
                            )
                          : const SizedBox.shrink(),
                    ),
                  ],
                )
              : SizedBox(
                  width: spec.columnWidth,
                  height: spec.columnHeight,
                  child: _wrapColumnSelection(
                    columnIndex: 0,
                    interactive: interactive,
                    child: NativePageColumn(
                      slice: spread.left,
                      spec: spec,
                      textColor: _fgColor,
                      backgroundColor: _bgColor,
                      bookRef: widget.bookRef,
                      engine: _engine,
                      highlightRange: highlightRange,
                      annotations: chapterAnnotations,
                      onFootnoteTap: _handleFootnoteTap,
                      onLinkTap: goToHref,
                      onAnnotationTap: _handleAnnotationTap,
                    ),
                  ),
                ),
        ),
      ),
    );
  }

  Widget _buildAnimatedPages(Size size) {
    final current = _currentSpread;
    if (current == null) return ColoredBox(color: _bgColor);

    if (_dragging && _dragTargetSpread != null) {
      final t = (_dragDeltaX.abs() / math.max(1.0, size.width)).clamp(0.0, 1.0);
      return _composeTransition(
        size: size,
        outgoing: current,
        incoming: _dragTargetSpread!,
        direction: _dragDirection,
        progress: t,
      );
    }

    final from = _transitionFromSpread;
    if (from != null && _turnAnim.isAnimating) {
      return AnimatedBuilder(
        animation: _turnAnim,
        builder: (context, _) {
          final t = Curves.easeOutCubic.transform(_turnAnim.value);
          return _composeTransition(
            size: size,
            outgoing: from,
            incoming: current,
            direction: _transitionDirection,
            progress: t,
          );
        },
      );
    }

    return _buildSpreadSurface(current, size);
  }

  Widget _composeTransition({
    required Size size,
    required _RenderedSpread outgoing,
    required _RenderedSpread incoming,
    required int direction,
    required double progress,
  }) {
    final w = size.width;
    final outgoingWidget =
        _buildSpreadSurface(outgoing, size, interactive: false);
    final incomingWidget =
        _buildSpreadSurface(incoming, size, interactive: false);

    if (_pageTurnStyle == PageTurn.cover || _pageTurnStyle == PageTurn.curl) {
      if (direction > 0) {
        // Outgoing slides left off screen, revealing stationary incoming underneath.
        final dx = -w * progress;
        return Stack(
          children: [
            Positioned.fill(child: incomingWidget),
            Positioned.fill(
              child: Transform.translate(
                offset: Offset(dx, 0),
                child: DecoratedBox(
                  position: DecorationPosition.foreground,
                  decoration: BoxDecoration(
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.22 * (1 - progress)),
                        blurRadius: 18,
                        offset: const Offset(6, 0),
                      ),
                    ],
                  ),
                  child: outgoingWidget,
                ),
              ),
            ),
          ],
        );
      } else {
        // Incoming slides in from left over stationary outgoing.
        final dx = -w * (1 - progress);
        return Stack(
          children: [
            Positioned.fill(child: outgoingWidget),
            Positioned.fill(
              child: Transform.translate(
                offset: Offset(dx, 0),
                child: DecoratedBox(
                  position: DecorationPosition.foreground,
                  decoration: BoxDecoration(
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.22 * (1 - progress)),
                        blurRadius: 18,
                        offset: const Offset(6, 0),
                      ),
                    ],
                  ),
                  child: incomingWidget,
                ),
              ),
            ),
          ],
        );
      }
    }

    // Default: crisp 60/120fps slide transition.
    final outDx = -direction * w * progress;
    final inDx = direction * w * (1 - progress);
    return Stack(
      children: [
        Positioned.fill(
          child: Transform.translate(
            offset: Offset(inDx, 0),
            child: incomingWidget,
          ),
        ),
        Positioned.fill(
          child: Transform.translate(
            offset: Offset(outDx, 0),
            child: outgoingWidget,
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_errorMessage != null) {
      return ColoredBox(
        color: _bgColor,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text(
              _errorMessage!,
              style: TextStyle(color: _fgColor),
            ),
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        _syncLayoutForSize(size);

        if (_loading || _currentSpread == null) {
          return ColoredBox(color: _bgColor);
        }

        return Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: _handlePointerDown,
          onPointerMove: _handlePointerMove,
          onPointerUp: (event) => _handlePointerUp(event, size),
          onPointerCancel: _handlePointerCancel,
          child: ClipRect(
            child: SizedBox.expand(
              child: _buildAnimatedPages(size),
            ),
          ),
        );
      },
    );
  }
}
