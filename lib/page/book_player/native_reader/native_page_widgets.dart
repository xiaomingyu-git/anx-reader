import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/page/book_player/native_reader/native_chapter_paginator.dart';
import 'package:anx_reader/service/book_content/book_content.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

/// Resolved character range for a saved [BookNote] inside a chapter.
class NativeAnnotationRange {
  const NativeAnnotationRange({
    required this.note,
    required this.spineIndex,
    required this.startOffset,
    required this.endOffset,
    required this.color,
  });

  final BookNote note;
  final int spineIndex;
  final int startOffset;
  final int endOffset;
  final Color color;
}

/// Payload emitted when the user selects text in [NativeBookReaderView].
class NativeTextSelection {
  const NativeTextSelection({
    required this.text,
    required this.cfi,
    required this.spineIndex,
    required this.startOffset,
    required this.endOffset,
    required this.normalizedRect,
    this.contextText,
  });

  final String text;
  final String cfi;
  final int spineIndex;
  final int startOffset;
  final int endOffset;
  final Rect normalizedRect;
  final String? contextText;
}

/// Renders one paginated column of rich blocks (paragraphs, headings,
/// blockquotes, lists, code blocks, horizontal rules, embedded images, tables)
/// with inline formatting, footnote/link taps, saved annotations, and
/// TTS/search highlights.
class NativePageColumn extends StatefulWidget {
  const NativePageColumn({
    super.key,
    required this.slice,
    required this.spec,
    required this.textColor,
    required this.backgroundColor,
    required this.bookRef,
    required this.engine,
    this.highlightRange,
    this.annotations = const [],
    this.onFootnoteTap,
    this.onLinkTap,
    this.onAnnotationTap,
    this.onImageTap,
  });

  final NativePageSlice slice;
  final NativePageLayoutSpec spec;
  final Color textColor;
  final Color backgroundColor;
  final BookRef bookRef;
  final BookContentEngine engine;
  final (int, int)? highlightRange;
  final List<NativeAnnotationRange> annotations;
  final void Function(String href, Offset globalPos)? onFootnoteTap;
  final ValueChanged<String>? onLinkTap;
  final void Function(BookNote note, Offset globalPos)? onAnnotationTap;
  final VoidCallback? onImageTap;

  @override
  State<NativePageColumn> createState() => _NativePageColumnState();
}

class _NativePageColumnState extends State<NativePageColumn> {
  final List<TapGestureRecognizer> _recognizers = [];

  @override
  void dispose() {
    _disposeRecognizers();
    super.dispose();
  }

  void _disposeRecognizers() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
  }

  TapGestureRecognizer _registerTap(void Function(TapUpDetails details) onTap) {
    final rec = TapGestureRecognizer()..onTapUp = onTap;
    _recognizers.add(rec);
    return rec;
  }

  @override
  Widget build(BuildContext context) {
    _disposeRecognizers();
    final bodyStyle = widget.spec.bodyStyle(widget.textColor);
    final accentColor = Theme.of(context).colorScheme.primary;
    final highlightBg = accentColor.withValues(alpha: 0.24);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < widget.slice.segments.length; i++)
          _buildSegment(
            context,
            widget.slice.segments[i],
            bodyStyle: bodyStyle,
            accentColor: accentColor,
            highlightBg: highlightBg,
            isLast: i == widget.slice.segments.length - 1,
          ),
      ],
    );
  }

  Widget _buildSegment(
    BuildContext context,
    NativePageSegment seg, {
    required TextStyle bodyStyle,
    required Color accentColor,
    required Color highlightBg,
    required bool isLast,
  }) {
    final bottomSpace = (isLast || !seg.isParagraphEnd)
        ? 0.0
        : (seg.isHeading
            ? math.max(widget.spec.paragraphSpacing, widget.spec.fontSize * 0.9)
            : (seg.isAtomicBlock
                ? math.max(widget.spec.paragraphSpacing, 12.0)
                : widget.spec.paragraphSpacing));

    if (seg.kind == NativeBlockKind.horizontalRule) {
      return Padding(
        padding: EdgeInsets.only(bottom: bottomSpace),
        child: SizedBox(
          height: seg.allocatedHeight ?? 24.0,
          child: Center(
            child: Divider(
              height: 1,
              thickness: 1,
              color: widget.textColor.withValues(alpha: 0.22),
            ),
          ),
        ),
      );
    }

    if (seg.kind == NativeBlockKind.image && seg.imageSrc != null) {
      return Padding(
        padding: EdgeInsets.only(bottom: bottomSpace),
        child: _NativeEmbeddedImageBlock(
          bookRef: widget.bookRef,
          engine: widget.engine,
          imageSrc: seg.imageSrc!,
          imageAlt: seg.imageAlt,
          maxHeight: seg.allocatedHeight ?? 220.0,
          textColor: widget.textColor,
          backgroundColor: widget.backgroundColor,
          onImageTap: widget.onImageTap,
        ),
      );
    }

    if (seg.kind == NativeBlockKind.table && seg.tableData != null) {
      return Padding(
        padding: EdgeInsets.only(bottom: bottomSpace),
        child: _NativeTableBlock(
          tableData: seg.tableData!,
          spec: widget.spec,
          textColor: widget.textColor,
          maxHeight: seg.allocatedHeight ?? widget.spec.columnHeight,
        ),
      );
    }

    final allowIndent = seg.kind == NativeBlockKind.paragraph &&
        seg.textAlign != TextAlign.center &&
        seg.isParagraphStart &&
        widget.spec.indentChars >= 0.5;
    final indent = allowIndent ? '\u3000' * widget.spec.indentChars.round() : '';

    final baseStyle = switch (seg.kind) {
      NativeBlockKind.heading =>
        widget.spec.headingStyle(widget.textColor, level: seg.headingLevel),
      NativeBlockKind.blockquote => widget.spec.blockquoteStyle(widget.textColor),
      NativeBlockKind.codeBlock => widget.spec.codeBlockStyle(widget.textColor),
      _ => bodyStyle,
    };

    final effectiveAlign = seg.textAlign ??
        (seg.isHeading || seg.kind == NativeBlockKind.codeBlock
            ? TextAlign.left
            : widget.spec.textAlign);

    final textSpan = _composeRichTextSpan(
      seg: seg,
      indent: indent,
      baseStyle: baseStyle,
      accentColor: accentColor,
      highlightBg: highlightBg,
    );

    Widget textWidget = Text.rich(
      textSpan,
      textAlign: effectiveAlign,
    );

    if (seg.kind == NativeBlockKind.blockquote) {
      textWidget = Container(
        padding: const EdgeInsets.only(left: 12, top: 3, bottom: 3, right: 4),
        decoration: BoxDecoration(
          border: Border(
            left: BorderSide(
              color: widget.textColor.withValues(alpha: 0.32),
              width: 3,
            ),
          ),
        ),
        child: textWidget,
      );
    } else if (seg.kind == NativeBlockKind.codeBlock) {
      textWidget = Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: widget.textColor.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(6),
        ),
        child: textWidget,
      );
    } else if (seg.kind == NativeBlockKind.listItem) {
      textWidget = Padding(
        padding: const EdgeInsets.only(left: 12),
        child: textWidget,
      );
    }

    return Padding(
      padding: EdgeInsets.only(bottom: bottomSpace),
      child: textWidget,
    );
  }

  TextSpan _composeRichTextSpan({
    required NativePageSegment seg,
    required String indent,
    required TextStyle baseStyle,
    required Color accentColor,
    required Color highlightBg,
  }) {
    final len = seg.text.length;
    if (len == 0) {
      return TextSpan(text: indent, style: baseStyle);
    }

    // Collect overlapping annotations & highlight range for this segment.
    final overlappingNotes = <NativeAnnotationRange>[];
    for (final note in widget.annotations) {
      if (note.endOffset > seg.globalStart && note.startOffset < seg.globalEnd) {
        overlappingNotes.add(note);
      }
    }

    final hl = widget.highlightRange;
    final hasHl =
        hl != null && hl.$2 > seg.globalStart && hl.$1 < seg.globalEnd;

    // Fast path: plain text with no inline styles, annotations, or highlight.
    if (seg.inlineSpans.isEmpty && overlappingNotes.isEmpty && !hasHl) {
      return TextSpan(text: '$indent${seg.text}', style: baseStyle);
    }

    // Collect sorted split boundaries in [0, len].
    final points = <int>{0, len};
    for (final sp in seg.inlineSpans) {
      points.add(sp.start.clamp(0, len));
      points.add(sp.end.clamp(0, len));
    }
    for (final note in overlappingNotes) {
      points.add((note.startOffset - seg.globalStart).clamp(0, len));
      points.add((note.endOffset - seg.globalStart).clamp(0, len));
    }
    if (hasHl) {
      points.add((hl.$1 - seg.globalStart).clamp(0, len));
      points.add((hl.$2 - seg.globalStart).clamp(0, len));
    }
    final sorted = points.toList()..sort();

    final children = <InlineSpan>[];
    if (indent.isNotEmpty) {
      children.add(TextSpan(text: indent, style: baseStyle));
    }

    for (var i = 0; i < sorted.length - 1; i++) {
      final s = sorted[i];
      final e = sorted[i + 1];
      if (e <= s) continue;

      var runStyle = baseStyle;
      NativeInlineSpan? activeInline;
      for (final sp in seg.inlineSpans) {
        if (sp.start <= s && sp.end >= e) {
          runStyle = widget.spec.styleForInline(runStyle, sp, accentColor);
          activeInline = sp;
        }
      }

      NativeAnnotationRange? activeNote;
      for (final note in overlappingNotes) {
        final ns = (note.startOffset - seg.globalStart).clamp(0, len);
        final ne = (note.endOffset - seg.globalStart).clamp(0, len);
        if (ns <= s && ne >= e) {
          activeNote = note;
          if (note.note.type == 'underline') {
            runStyle = runStyle.copyWith(
              decoration: TextDecoration.underline,
              decorationColor: note.color,
              decorationThickness: 2.5,
            );
          } else {
            runStyle = runStyle.copyWith(
              backgroundColor: note.color.withValues(alpha: 0.42),
            );
          }
        }
      }

      if (hasHl) {
        final hs = (hl.$1 - seg.globalStart).clamp(0, len);
        final he = (hl.$2 - seg.globalStart).clamp(0, len);
        if (hs <= s && he >= e) {
          runStyle = runStyle.copyWith(backgroundColor: highlightBg);
        }
      }

      TapGestureRecognizer? recognizer;
      if (activeInline != null &&
          activeInline.isFootnoteRef &&
          activeInline.href != null &&
          widget.onFootnoteTap != null) {
        final targetHref = activeInline.href!;
        recognizer = _registerTap(
          (details) => widget.onFootnoteTap!(targetHref, details.globalPosition),
        );
      } else if (activeInline != null &&
          activeInline.href != null &&
          !activeInline.isFootnoteRef &&
          widget.onLinkTap != null) {
        final targetHref = activeInline.href!;
        recognizer = _registerTap((_) => widget.onLinkTap!(targetHref));
      } else if (activeNote != null && widget.onAnnotationTap != null) {
        final tappedNote = activeNote.note;
        recognizer = _registerTap(
          (details) =>
              widget.onAnnotationTap!(tappedNote, details.globalPosition),
        );
      }

      children.add(
        TextSpan(
          text: seg.text.substring(s, e),
          style: runStyle,
          recognizer: recognizer,
        ),
      );
    }

    return TextSpan(style: baseStyle, children: children);
  }
}

class _NativeEmbeddedImageBlock extends StatefulWidget {
  const _NativeEmbeddedImageBlock({
    required this.bookRef,
    required this.engine,
    required this.imageSrc,
    required this.maxHeight,
    required this.textColor,
    required this.backgroundColor,
    this.imageAlt,
    this.onImageTap,
  });

  final BookRef bookRef;
  final BookContentEngine engine;
  final String imageSrc;
  final String? imageAlt;
  final double maxHeight;
  final Color textColor;
  final Color backgroundColor;
  final VoidCallback? onImageTap;

  @override
  State<_NativeEmbeddedImageBlock> createState() =>
      _NativeEmbeddedImageBlockState();
}

class _NativeEmbeddedImageBlockState extends State<_NativeEmbeddedImageBlock> {
  static final Map<String, Uint8List?> _memoryImageCache = {};
  Uint8List? _bytes;
  bool _loaded = false;

  String get _cacheKey => '${widget.bookRef.path}|${widget.imageSrc}';

  @override
  void initState() {
    super.initState();
    _loadImage();
  }

  @override
  void didUpdateWidget(covariant _NativeEmbeddedImageBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.imageSrc != widget.imageSrc ||
        oldWidget.bookRef != widget.bookRef) {
      _loadImage();
    }
  }

  Future<void> _loadImage() async {
    final key = _cacheKey;
    if (_memoryImageCache.containsKey(key)) {
      if (mounted) {
        setState(() {
          _bytes = _memoryImageCache[key];
          _loaded = true;
        });
      }
      return;
    }

    try {
      final bytes =
          await widget.engine.readResource(widget.bookRef, widget.imageSrc);
      if (_memoryImageCache.length > 48) {
        _memoryImageCache.remove(_memoryImageCache.keys.first);
      }
      _memoryImageCache[key] = bytes;
      if (mounted && _cacheKey == key) {
        setState(() {
          _bytes = bytes;
          _loaded = true;
        });
      }
    } catch (_) {
      if (mounted && _cacheKey == key) {
        setState(() {
          _bytes = null;
          _loaded = true;
        });
      }
    }
  }

  void _openLightbox(BuildContext context, Uint8List bytes) {
    unawaited(
      showDialog<void>(
        context: context,
        barrierColor: Colors.black87,
        builder: (dialogCtx) {
          return GestureDetector(
            onTap: () => Navigator.of(dialogCtx).pop(),
            child: Stack(
              children: [
                Center(
                  child: InteractiveViewer(
                    minScale: 0.5,
                    maxScale: 5.0,
                    child: Image.memory(bytes, fit: BoxFit.contain),
                  ),
                ),
                Positioned(
                  top: 16,
                  right: 16,
                  child: IconButton(
                    icon: const Icon(Icons.close, color: Colors.white),
                    onPressed: () => Navigator.of(dialogCtx).pop(),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final hasAlt = widget.imageAlt != null && widget.imageAlt!.isNotEmpty;
    final imgHeight = math.max(60.0, widget.maxHeight - (hasAlt ? 24.0 : 0.0));

    Widget content;
    if (!_loaded) {
      content = SizedBox(
        height: imgHeight,
        child: Center(
          child: SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: widget.textColor.withValues(alpha: 0.4),
            ),
          ),
        ),
      );
    } else if (_bytes == null || _bytes!.isEmpty) {
      content = Container(
        height: math.min(imgHeight, 80),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          border: Border.all(color: widget.textColor.withValues(alpha: 0.2)),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.broken_image_outlined,
              size: 18,
              color: widget.textColor.withValues(alpha: 0.5),
            ),
            if (hasAlt) ...[
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  widget.imageAlt!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: widget.textColor.withValues(alpha: 0.6),
                  ),
                ),
              ),
            ],
          ],
        ),
      );
    } else {
      content = GestureDetector(
        onTap: () {
          widget.onImageTap?.call();
          _openLightbox(context, _bytes!);
        },
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: imgHeight),
          child: Center(
            child: Image.memory(
              _bytes!,
              fit: BoxFit.contain,
              gaplessPlayback: true,
              errorBuilder: (_, __, ___) => Icon(
                Icons.broken_image_outlined,
                color: widget.textColor.withValues(alpha: 0.5),
              ),
            ),
          ),
        ),
      );
    }

    return SizedBox(
      height: widget.maxHeight,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Flexible(child: content),
          if (hasAlt && _bytes != null && _bytes!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                widget.imageAlt!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12,
                  color: widget.textColor.withValues(alpha: 0.65),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _NativeTableBlock extends StatelessWidget {
  const _NativeTableBlock({
    required this.tableData,
    required this.spec,
    required this.textColor,
    required this.maxHeight,
  });

  final NativeTableData tableData;
  final NativePageLayoutSpec spec;
  final Color textColor;
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    final borderColor = textColor.withValues(alpha: 0.22);
    final headerBg = textColor.withValues(alpha: 0.07);
    final cellFontSize = math.max(11.0, spec.fontSize * 0.85);
    final cols = math.max(1, tableData.columnCount);

    final tableRows = <TableRow>[];
    for (final row in tableData.rows) {
      final expandedCells = <Widget>[];
      for (final cell in row.cells) {
        final cellWidget = Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
          child: Text(
            cell.text,
            style: TextStyle(
              color: textColor,
              fontSize: cellFontSize,
              height: 1.35,
              fontWeight: cell.isHeader ? FontWeight.w700 : FontWeight.normal,
              fontFamily: spec.fontFamily,
            ),
          ),
        );
        expandedCells.add(cellWidget);
        for (var extra = 1; extra < cell.colSpan; extra++) {
          if (expandedCells.length < cols) {
            expandedCells.add(const SizedBox.shrink());
          }
        }
      }
      while (expandedCells.length < cols) {
        expandedCells.add(const SizedBox.shrink());
      }
      tableRows.add(
        TableRow(
          decoration: row.isHeaderRow ? BoxDecoration(color: headerBg) : null,
          children: expandedCells.take(cols).toList(),
        ),
      );
    }

    final tableWidget = Table(
      border: TableBorder.all(color: borderColor, width: 0.8),
      defaultVerticalAlignment: TableCellVerticalAlignment.middle,
      children: tableRows,
    );

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: SingleChildScrollView(
        physics: const ClampingScrollPhysics(),
        child: cols >= 5
            ? SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SizedBox(
                  width: math.max(spec.columnWidth, cols * 84.0),
                  child: tableWidget,
                ),
              )
            : tableWidget,
      ),
    );
  }
}
