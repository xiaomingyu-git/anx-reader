import 'dart:math' as math;

import 'package:anx_reader/page/book_player/native_reader/native_chapter_paginator.dart';
import 'package:anx_reader/service/book_content/xml_dom.dart';
import 'package:flutter/painting.dart';
import 'package:path/path.dart' as p;

/// Parses chapter XHTML/HTML markup into a rich [NativeChapterDocument]
/// supporting headings, inline formatting (bold, italic, underline,
/// strikethrough, code, sup/sub), links & footnote references, blockquotes,
/// lists, code blocks, horizontal rules, embedded images, and tables.
class NativeMarkupParser {
  static const Set<String> _ignoredTags = {
    'head',
    'title',
    'meta',
    'link',
    'style',
    'script',
    'noscript',
    'template',
  };

  static const Set<String> _headingTags = {'h1', 'h2', 'h3', 'h4', 'h5', 'h6'};

  static const Set<String> _containerBlockTags = {
    'html',
    'body',
    'main',
    'article',
    'section',
    'div',
    'header',
    'footer',
    'nav',
    'aside',
    'figure',
    'dl',
    'ul',
    'ol',
  };

  static const Set<String> _leafBlockTags = {
    'p',
    'h1',
    'h2',
    'h3',
    'h4',
    'h5',
    'h6',
    'li',
    'dt',
    'dd',
    'figcaption',
    'pre',
    'address',
  };

  static const int _maxSingleParagraphChars = 1200;

  static NativeChapterDocument parse({
    required int spineIndex,
    required String title,
    required String href,
    required String rawMarkup,
    required String fallbackPlainText,
    bool preferHtml = false,
  }) {
    if (rawMarkup.trim().isEmpty) {
      return NativeChapterDocument.fromPlainText(
        spineIndex: spineIndex,
        title: title,
        href: href,
        plainText: fallbackPlainText,
      );
    }

    try {
      final doc = XmlDoc.parseXhtmlOrHtml(rawMarkup, preferHtml: preferHtml);
      final body =
          doc.documentElement.firstDescendantByName('body') ?? doc.documentElement;
      final builder = _ChapterDomBuilder(
        spineIndex: spineIndex,
        title: title,
        chapterHref: href,
      );
      builder.walkNode(body, const _WalkContext());
      builder.flushInlineBuffer(const _WalkContext());
      final result = builder.build();
      if (result.paragraphs.isNotEmpty) {
        return result;
      }
    } catch (_) {
      // Fall back to plain text on malformed markup.
    }

    return NativeChapterDocument.fromPlainText(
      spineIndex: spineIndex,
      title: title,
      href: href,
      plainText: fallbackPlainText,
    );
  }

  /// Extracts plain text for a specific element `#id` inside [rawMarkup]
  /// (used for cross-chapter footnote resolution).
  static String? extractElementTextById(
    String rawMarkup,
    String targetId, {
    bool preferHtml = false,
  }) {
    if (rawMarkup.trim().isEmpty || targetId.trim().isEmpty) return null;
    try {
      final doc = XmlDoc.parseXhtmlOrHtml(rawMarkup, preferHtml: preferHtml);
      final el = _findElementById(doc.documentElement, targetId.trim());
      if (el == null) return null;
      final text = _cleanText(el.textContent);
      return text.isEmpty ? null : text;
    } catch (_) {
      return null;
    }
  }

  static XmlEl? _findElementById(XmlEl root, String id) {
    if (root.id == id) return root;
    for (final child in root.childElements) {
      final found = _findElementById(child, id);
      if (found != null) return found;
    }
    return null;
  }

  static String _cleanText(String raw) {
    return raw.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  /// Resolves a relative [rawRef] (image `src` or anchor `href`) against
  /// [chapterHref] using POSIX path rules.
  static String resolveRelativeHref(String chapterHref, String rawRef) {
    final trimmed = rawRef.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.startsWith('#') ||
        trimmed.startsWith('data:') ||
        trimmed.startsWith('http://') ||
        trimmed.startsWith('https://') ||
        trimmed.startsWith('mailto:') ||
        trimmed.startsWith('recindex:')) {
      return trimmed;
    }
    if (trimmed.startsWith('/')) {
      return trimmed.replaceFirst(RegExp(r'^/+'), '');
    }
    final cleanChapter = chapterHref.split('#').first.split('?').first;
    final baseDir = p.posix.dirname(cleanChapter);
    if (baseDir == '.' || baseDir.isEmpty) {
      return p.posix.normalize(trimmed);
    }
    return p.posix.normalize(p.posix.join(baseDir, trimmed));
  }
}

class _InlineFlags {
  const _InlineFlags({
    this.bold = false,
    this.italic = false,
    this.underline = false,
    this.strikethrough = false,
    this.code = false,
    this.superscript = false,
    this.subscript = false,
    this.href,
    this.isFootnoteRef = false,
  });

  final bool bold;
  final bool italic;
  final bool underline;
  final bool strikethrough;
  final bool code;
  final bool superscript;
  final bool subscript;
  final String? href;
  final bool isFootnoteRef;

  bool get hasAnyStyle =>
      bold ||
      italic ||
      underline ||
      strikethrough ||
      code ||
      superscript ||
      subscript ||
      (href != null && href!.isNotEmpty) ||
      isFootnoteRef;

  _InlineFlags copyWith({
    bool? bold,
    bool? italic,
    bool? underline,
    bool? strikethrough,
    bool? code,
    bool? superscript,
    bool? subscript,
    String? href,
    bool? isFootnoteRef,
  }) {
    return _InlineFlags(
      bold: bold ?? this.bold,
      italic: italic ?? this.italic,
      underline: underline ?? this.underline,
      strikethrough: strikethrough ?? this.strikethrough,
      code: code ?? this.code,
      superscript: superscript ?? this.superscript,
      subscript: subscript ?? this.subscript,
      href: href ?? this.href,
      isFootnoteRef: isFootnoteRef ?? this.isFootnoteRef,
    );
  }
}

class _WalkContext {
  const _WalkContext({
    this.inBlockquote = false,
    this.inPre = false,
    this.inAsideFootnote = false,
    this.textAlign,
    this.inline = const _InlineFlags(),
    this.listPrefix,
  });

  final bool inBlockquote;
  final bool inPre;
  final bool inAsideFootnote;
  final TextAlign? textAlign;
  final _InlineFlags inline;
  final String? listPrefix;

  _WalkContext copyWith({
    bool? inBlockquote,
    bool? inPre,
    bool? inAsideFootnote,
    TextAlign? textAlign,
    _InlineFlags? inline,
    String? listPrefix,
    bool clearListPrefix = false,
  }) {
    return _WalkContext(
      inBlockquote: inBlockquote ?? this.inBlockquote,
      inPre: inPre ?? this.inPre,
      inAsideFootnote: inAsideFootnote ?? this.inAsideFootnote,
      textAlign: textAlign ?? this.textAlign,
      inline: inline ?? this.inline,
      listPrefix: clearListPrefix ? null : (listPrefix ?? this.listPrefix),
    );
  }
}

class _PendingSpan {
  const _PendingSpan({
    required this.start,
    required this.end,
    required this.flags,
  });

  final int start;
  final int end;
  final _InlineFlags flags;
}

class _ChapterDomBuilder {
  _ChapterDomBuilder({
    required this.spineIndex,
    required this.title,
    required this.chapterHref,
  });

  final int spineIndex;
  final String title;
  final String chapterHref;

  final List<NativeParagraph> _paragraphs = [];
  final Map<String, int> _anchorOffsets = {};
  final Map<String, String> _footnotes = {};
  final Set<String> _referencedLocalIds = {};
  final Map<String, String> _idTextMap = {};

  int _cursor = 0;

  // Pending inline buffer for text/spans not wrapped in a leaf block.
  final StringBuffer _inlineBuf = StringBuffer();
  final List<_PendingSpan> _inlineSpans = [];
  _WalkContext _inlineBufCtx = const _WalkContext();
  final List<String> _pendingIds = [];

  void walkNode(XmlNode node, _WalkContext ctx) {
    if (node is XmlText || node is XmlCdata) {
      _appendText(node.textContent, ctx);
      return;
    }
    if (node is! XmlEl) return;

    final tag = node.localName.toLowerCase();
    if (NativeMarkupParser._ignoredTags.contains(tag)) return;

    // Record id for anchor jumping and potential footnote resolution.
    final elId = node.id;
    if (elId != null && elId.isNotEmpty) {
      _pendingIds.add(elId);
      final rawText = NativeMarkupParser._cleanText(node.textContent);
      if (rawText.isNotEmpty && rawText.length <= 4000) {
        _idTextMap.putIfAbsent(elId, () => rawText);
        if (_isFootnoteContainer(node, tag)) {
          _footnotes[elId] = rawText;
        }
      }
    }

    // Horizontal rule.
    if (tag == 'hr') {
      flushInlineBuffer(ctx);
      _emitAtomicBlock(kind: NativeBlockKind.horizontalRule);
      return;
    }

    // Line break.
    if (tag == 'br') {
      if (ctx.inPre) {
        _appendText('\n', ctx);
      } else {
        flushInlineBuffer(ctx);
      }
      return;
    }

    // Image or SVG image.
    if (tag == 'img' || tag == 'image') {
      final rawSrc = node.getAttribute('src') ??
          node.getAttribute('xlink:href') ??
          node.getAttribute('href') ??
          node.getAttribute('recindex');
      if (rawSrc != null && rawSrc.trim().isNotEmpty) {
        final normalizedSrc = rawSrc.trim().startsWith('recindex:') ||
                node.getAttribute('recindex') != null &&
                    node.getAttribute('src') == null
            ? (rawSrc.trim().startsWith('recindex:')
                ? rawSrc.trim()
                : 'recindex:${rawSrc.trim()}')
            : NativeMarkupParser.resolveRelativeHref(chapterHref, rawSrc);
        final alt = (node.getAttribute('alt') ?? '').trim();
        flushInlineBuffer(ctx);
        _emitAtomicBlock(
          kind: NativeBlockKind.image,
          imageSrc: normalizedSrc,
          imageAlt: alt.isEmpty ? null : alt,
        );
      }
      return;
    }

    if (tag == 'svg') {
      final imgEl = node.firstDescendantByName('image');
      if (imgEl != null) {
        walkNode(imgEl, ctx);
      }
      return;
    }

    // Table.
    if (tag == 'table') {
      flushInlineBuffer(ctx);
      final tableData = _parseTable(node);
      if (tableData != null && tableData.rows.isNotEmpty) {
        _emitAtomicBlock(
          kind: NativeBlockKind.table,
          tableData: tableData,
        );
      }
      return;
    }

    // Extract alignment hint from align attribute or inline style.
    final nextAlign = _extractTextAlign(node) ?? ctx.textAlign;

    // Blockquote.
    if (tag == 'blockquote') {
      flushInlineBuffer(ctx);
      final childCtx = ctx.copyWith(
        inBlockquote: true,
        textAlign: nextAlign,
      );
      for (final child in node.children) {
        walkNode(child, childCtx);
      }
      flushInlineBuffer(childCtx);
      return;
    }

    // Ordered / unordered lists.
    if (tag == 'ul' || tag == 'ol') {
      flushInlineBuffer(ctx);
      var itemIdx = 1;
      for (final child in node.children) {
        if (child is XmlEl && child.localName.toLowerCase() == 'li') {
          final prefix = tag == 'ol' ? '$itemIdx. ' : '• ';
          itemIdx++;
          _emitLeafBlock(
            child,
            ctx.copyWith(
              textAlign: nextAlign,
              listPrefix: prefix,
            ),
            kind: NativeBlockKind.listItem,
          );
        } else {
          walkNode(child, ctx.copyWith(textAlign: nextAlign));
        }
      }
      flushInlineBuffer(ctx);
      return;
    }

    // Preformatted code block.
    if (tag == 'pre') {
      flushInlineBuffer(ctx);
      final preText = node.textContent.replaceAll('\r\n', '\n').trimRight();
      if (preText.trim().isNotEmpty) {
        _emitTextBlock(
          text: preText,
          spans: const [],
          kind: NativeBlockKind.codeBlock,
          textAlign: TextAlign.left,
        );
      }
      return;
    }

    // Headings.
    if (NativeMarkupParser._headingTags.contains(tag)) {
      flushInlineBuffer(ctx);
      final level = int.tryParse(tag.substring(1)) ?? 2;
      _emitLeafBlock(
        node,
        ctx.copyWith(textAlign: nextAlign),
        kind: NativeBlockKind.heading,
        headingLevel: level,
      );
      return;
    }

    // Footnote aside containers: record footnote text and skip rendering
    // inline if hidden or epub:type="footnote" (still accessible via popup!).
    if (tag == 'aside' && _isFootnoteContainer(node, tag)) {
      flushInlineBuffer(ctx);
      if (elId != null && elId.isNotEmpty) {
        final noteText = NativeMarkupParser._cleanText(node.textContent);
        if (noteText.isNotEmpty) {
          _footnotes[elId] = noteText;
        }
      }
      // Also check nested elements with ids inside the aside.
      void collectAsideIds(XmlEl parent) {
        for (final desc in parent.childElements) {
          if (desc.id != null && desc.id!.isNotEmpty) {
            final t = NativeMarkupParser._cleanText(desc.textContent);
            if (t.isNotEmpty) {
              _footnotes[desc.id!] = t;
            }
          }
          collectAsideIds(desc);
        }
      }
      collectAsideIds(node);
      // Hide epub:type="footnote" asides from main reading flow (standard
      // foliate-js / Apple Books behavior) while keeping them in popups.
      return;
    }

    // Leaf blocks (p, li, figcaption, dt, dd, address).
    if (NativeMarkupParser._leafBlockTags.contains(tag)) {
      flushInlineBuffer(ctx);
      // If a <p> wraps a standalone <img> or <table>, walk children directly so
      // images/tables emit cleanly alongside any surrounding caption text.
      if (_containsAtomicChild(node)) {
        final childCtx = ctx.copyWith(textAlign: nextAlign);
        for (final child in node.children) {
          walkNode(child, childCtx);
        }
        flushInlineBuffer(childCtx);
        return;
      }
      _emitLeafBlock(
        node,
        ctx.copyWith(textAlign: nextAlign),
        kind: ctx.inBlockquote
            ? NativeBlockKind.blockquote
            : (tag == 'li'
                ? NativeBlockKind.listItem
                : NativeBlockKind.paragraph),
      );
      return;
    }

    // Container blocks (div, section, article, etc.).
    if (NativeMarkupParser._containerBlockTags.contains(tag)) {
      flushInlineBuffer(ctx);
      final childCtx = ctx.copyWith(textAlign: nextAlign);
      for (final child in node.children) {
        walkNode(child, childCtx);
      }
      flushInlineBuffer(childCtx);
      return;
    }

    // Inline elements (strong, b, em, i, u, s, del, code, sup, sub, a, span).
    final nextInline = _applyInlineTag(node, tag, ctx.inline);
    if (nextInline.isFootnoteRef &&
        nextInline.href != null &&
        nextInline.href!.startsWith('#')) {
      _referencedLocalIds.add(nextInline.href!.substring(1));
    }
    final childCtx = ctx.copyWith(
      textAlign: nextAlign,
      inline: nextInline,
    );
    for (final child in node.children) {
      walkNode(child, childCtx);
    }
  }

  bool _containsAtomicChild(XmlEl el) {
    for (final child in el.childElements) {
      final t = child.localName.toLowerCase();
      if (t == 'img' ||
          t == 'image' ||
          t == 'svg' ||
          t == 'table' ||
          t == 'hr') {
        return true;
      }
      if (_containsAtomicChild(child)) return true;
    }
    return false;
  }

  _InlineFlags _applyInlineTag(XmlEl el, String tag, _InlineFlags current) {
    switch (tag) {
      case 'strong':
      case 'b':
        return current.copyWith(bold: true);
      case 'em':
      case 'i':
      case 'cite':
        return current.copyWith(italic: true);
      case 'u':
      case 'ins':
        return current.copyWith(underline: true);
      case 's':
      case 'strike':
      case 'del':
        return current.copyWith(strikethrough: true);
      case 'code':
      case 'kbd':
      case 'samp':
      case 'tt':
        return current.copyWith(code: true);
      case 'sup':
        return current.copyWith(superscript: true);
      case 'sub':
        return current.copyWith(subscript: true);
      case 'a':
        final rawHref = el.getAttribute('href') ?? '';
        final resolved = rawHref.trim().isEmpty
            ? null
            : NativeMarkupParser.resolveRelativeHref(chapterHref, rawHref);
        final isNote = _isFootnoteRef(el, current);
        return current.copyWith(
          href: resolved,
          isFootnoteRef: isNote,
          superscript: isNote ? true : current.superscript,
        );
      default:
        // Check inline style hints on <span> etc.
        final style = (el.getAttribute('style') ?? '').toLowerCase();
        var next = current;
        if (style.contains('font-weight') &&
            (style.contains('bold') ||
                style.contains('600') ||
                style.contains('700'))) {
          next = next.copyWith(bold: true);
        }
        if (style.contains('font-style') && style.contains('italic')) {
          next = next.copyWith(italic: true);
        }
        if (style.contains('text-decoration') && style.contains('underline')) {
          next = next.copyWith(underline: true);
        }
        if (style.contains('line-through')) {
          next = next.copyWith(strikethrough: true);
        }
        return next;
    }
  }

  bool _isFootnoteRef(XmlEl aEl, _InlineFlags parentInline) {
    final epubType =
        (aEl.getAttribute('epub:type') ?? aEl.getAttribute('type') ?? '')
            .toLowerCase();
    if (epubType.contains('noteref') || epubType.contains('footnote')) {
      return true;
    }
    final role = (aEl.getAttribute('role') ?? '').toLowerCase();
    if (role.contains('noteref') || role.contains('footnote')) {
      return true;
    }
    final cls = (aEl.getAttribute('class') ?? '').toLowerCase();
    if (cls.contains('noteref') ||
        cls.contains('footnote') ||
        cls.contains('note-ref') ||
        cls.contains('fnref')) {
      return true;
    }
    // <sup><a href="#...">1</a></sup> or <a href="#fn1"><sup>1</sup></a>
    final rawHref = (aEl.getAttribute('href') ?? '').trim();
    if (rawHref.contains('#')) {
      if (parentInline.superscript) return true;
      if (aEl.firstDescendantByName('sup') != null) return true;
      final label = aEl.textContent.trim();
      if (RegExp(r'^[\[\(]?\d{1,3}[\]\)]?$').hasMatch(label) ||
          label == '*' ||
          label == '†' ||
          label == '‡' ||
          label.startsWith('注')) {
        return true;
      }
    }
    return false;
  }

  bool _isFootnoteContainer(XmlEl el, String tag) {
    final epubType =
        (el.getAttribute('epub:type') ?? el.getAttribute('type') ?? '')
            .toLowerCase();
    if (epubType.contains('footnote') ||
        epubType.contains('endnote') ||
        epubType.contains('rearnote')) {
      return true;
    }
    final role = (el.getAttribute('role') ?? '').toLowerCase();
    if (role.contains('footnote') || role.contains('endnote')) {
      return true;
    }
    if (tag == 'aside') {
      final cls = (el.getAttribute('class') ?? '').toLowerCase();
      if (cls.contains('footnote') || cls.contains('note')) return true;
    }
    return false;
  }

  TextAlign? _extractTextAlign(XmlEl el) {
    final alignAttr = (el.getAttribute('align') ?? '').trim().toLowerCase();
    final align = _parseAlignValue(alignAttr);
    if (align != null) return align;

    final style = (el.getAttribute('style') ?? '').toLowerCase();
    final match = RegExp(r'text-align\s*:\s*([a-z-]+)').firstMatch(style);
    if (match != null) {
      return _parseAlignValue(match.group(1)!);
    }

    final cls = (el.getAttribute('class') ?? '').toLowerCase();
    if (cls.contains('center') || cls.contains('title')) {
      return TextAlign.center;
    }
    return null;
  }

  TextAlign? _parseAlignValue(String value) {
    return switch (value) {
      'center' => TextAlign.center,
      'right' || 'end' => TextAlign.right,
      'left' || 'start' => TextAlign.left,
      'justify' => TextAlign.justify,
      _ => null,
    };
  }

  void _emitLeafBlock(
    XmlEl el,
    _WalkContext ctx, {
    required NativeBlockKind kind,
    int headingLevel = 0,
  }) {
    final buf = StringBuffer();
    final spans = <_PendingSpan>[];

    if (kind == NativeBlockKind.listItem &&
        ctx.listPrefix != null &&
        ctx.listPrefix!.isNotEmpty) {
      buf.write(ctx.listPrefix);
    }

    void collectInline(XmlNode node, _InlineFlags flags) {
      if (node is XmlText || node is XmlCdata) {
        _writeNormalizedText(buf, spans, node.textContent, flags, ctx.inPre);
        return;
      }
      if (node is! XmlEl) return;
      final tag = node.localName.toLowerCase();
      if (NativeMarkupParser._ignoredTags.contains(tag)) return;
      final id = node.id;
      if (id != null && id.isNotEmpty) {
        _pendingIds.add(id);
        final t = NativeMarkupParser._cleanText(node.textContent);
        if (t.isNotEmpty && t.length <= 4000) {
          _idTextMap.putIfAbsent(id, () => t);
        }
      }
      if (tag == 'br') {
        buf.write('\n');
        return;
      }
      final next = _applyInlineTag(node, tag, flags);
      if (next.isFootnoteRef &&
          next.href != null &&
          next.href!.startsWith('#')) {
        _referencedLocalIds.add(next.href!.substring(1));
      }
      for (final child in node.children) {
        collectInline(child, next);
      }
    }

    for (final child in el.children) {
      collectInline(child, ctx.inline);
    }

    final raw = buf.toString();
    final trimmedLeft = raw.trimLeft();
    final leadingTrimmed = raw.length - trimmedLeft.length;
    final trimmed = trimmedLeft.trimRight();
    if (trimmed.isEmpty) return;

    final adjustedSpans = _shiftAndTrimSpans(
      spans,
      shift: -leadingTrimmed,
      maxLen: trimmed.length,
    );

    _emitTextBlock(
      text: trimmed,
      spans: adjustedSpans,
      kind: kind,
      headingLevel: headingLevel,
      textAlign: ctx.textAlign,
    );
  }

  void _appendText(String raw, _WalkContext ctx) {
    if (_inlineBuf.isEmpty) {
      _inlineBufCtx = ctx;
    }
    _writeNormalizedText(_inlineBuf, _inlineSpans, raw, ctx.inline, ctx.inPre);
  }

  void _writeNormalizedText(
    StringBuffer buf,
    List<_PendingSpan> spans,
    String raw,
    _InlineFlags flags,
    bool preserveWhitespace,
  ) {
    if (raw.isEmpty) return;
    final String text;
    if (preserveWhitespace) {
      text = raw.replaceAll('\r\n', '\n');
    } else {
      final collapsed = raw.replaceAll(RegExp(r'\s+'), ' ');
      if (collapsed == ' ' &&
          (buf.isEmpty || buf.toString().endsWith(' ') || buf.toString().endsWith('\n'))) {
        return;
      }
      text = collapsed;
    }
    if (text.isEmpty) return;
    final start = buf.length;
    buf.write(text);
    final end = buf.length;
    if (flags.hasAnyStyle && end > start) {
      spans.add(_PendingSpan(start: start, end: end, flags: flags));
    }
  }

  void flushInlineBuffer(_WalkContext fallbackCtx) {
    if (_inlineBuf.isEmpty) return;
    final raw = _inlineBuf.toString();
    final trimmedLeft = raw.trimLeft();
    final leadingTrimmed = raw.length - trimmedLeft.length;
    final trimmed = trimmedLeft.trimRight();
    final spans = List<_PendingSpan>.from(_inlineSpans);
    final ctx = _inlineBufCtx;
    _inlineBuf.clear();
    _inlineSpans.clear();

    if (trimmed.isEmpty) return;

    final adjustedSpans = _shiftAndTrimSpans(
      spans,
      shift: -leadingTrimmed,
      maxLen: trimmed.length,
    );
    _emitTextBlock(
      text: trimmed,
      spans: adjustedSpans,
      kind: ctx.inBlockquote
          ? NativeBlockKind.blockquote
          : NativeBlockKind.paragraph,
      textAlign: ctx.textAlign ?? fallbackCtx.textAlign,
    );
  }

  List<NativeInlineSpan> _shiftAndTrimSpans(
    List<_PendingSpan> spans, {
    required int shift,
    required int maxLen,
  }) {
    if (spans.isEmpty || maxLen <= 0) return const [];
    final out = <NativeInlineSpan>[];
    for (final s in spans) {
      final start = (s.start + shift).clamp(0, maxLen);
      final end = (s.end + shift).clamp(0, maxLen);
      if (end <= start) continue;
      out.add(
        NativeInlineSpan(
          start: start,
          end: end,
          bold: s.flags.bold,
          italic: s.flags.italic,
          underline: s.flags.underline,
          strikethrough: s.flags.strikethrough,
          code: s.flags.code,
          superscript: s.flags.superscript,
          subscript: s.flags.subscript,
          href: s.flags.href,
          isFootnoteRef: s.flags.isFootnoteRef,
        ),
      );
    }
    return out;
  }

  void _bindPendingIds(int offset) {
    if (_pendingIds.isEmpty) return;
    for (final id in _pendingIds) {
      _anchorOffsets.putIfAbsent(id, () => offset);
    }
    _pendingIds.clear();
  }

  void _emitAtomicBlock({
    required NativeBlockKind kind,
    String? imageSrc,
    String? imageAlt,
    NativeTableData? tableData,
  }) {
    _bindPendingIds(_cursor);
    _paragraphs.add(
      NativeParagraph(
        index: _paragraphs.length,
        text: '\uFFFC',
        startOffset: _cursor,
        endOffset: _cursor + 1,
        kind: kind,
        imageSrc: imageSrc,
        imageAlt: imageAlt,
        tableData: tableData,
      ),
    );
    _cursor += 2;
  }

  void _emitTextBlock({
    required String text,
    required List<NativeInlineSpan> spans,
    required NativeBlockKind kind,
    int headingLevel = 0,
    TextAlign? textAlign,
  }) {
    _bindPendingIds(_cursor);
    if (text.length <= NativeMarkupParser._maxSingleParagraphChars ||
        kind == NativeBlockKind.codeBlock) {
      _paragraphs.add(
        NativeParagraph(
          index: _paragraphs.length,
          text: text,
          startOffset: _cursor,
          endOffset: _cursor + text.length,
          kind: kind,
          headingLevel: headingLevel,
          textAlign: textAlign,
          inlineSpans: spans,
        ),
      );
      _cursor += text.length + 1;
      return;
    }

    // Split megabyte single-line paragraphs while preserving inline spans.
    var pos = 0;
    while (pos < text.length) {
      var end = math.min(
        pos + NativeMarkupParser._maxSingleParagraphChars,
        text.length,
      );
      if (end < text.length) {
        final breakIdx = _findSentenceBreak(text, pos, end);
        if (breakIdx > pos) end = breakIdx;
      }
      final chunk = text.substring(pos, end);
      final chunkSpans = <NativeInlineSpan>[];
      for (final sp in spans) {
        if (sp.end <= pos || sp.start >= end) continue;
        chunkSpans.add(
          sp.copyWithRange(
            start: math.max(0, sp.start - pos),
            end: math.min(chunk.length, sp.end - pos),
          ),
        );
      }
      _paragraphs.add(
        NativeParagraph(
          index: _paragraphs.length,
          text: chunk,
          startOffset: _cursor,
          endOffset: _cursor + chunk.length,
          kind: kind,
          headingLevel: headingLevel,
          textAlign: textAlign,
          inlineSpans: chunkSpans,
        ),
      );
      _cursor += chunk.length + 1;
      pos = end;
    }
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

  NativeTableData? _parseTable(XmlEl tableEl) {
    final rows = <NativeTableRow>[];
    var maxCols = 0;

    void walkSection(XmlEl container, {required bool inThead}) {
      for (final child in container.childElements) {
        final tag = child.localName.toLowerCase();
        if (tag == 'thead') {
          walkSection(child, inThead: true);
        } else if (tag == 'tbody' || tag == 'tfoot') {
          walkSection(child, inThead: false);
        } else if (tag == 'tr') {
          final cells = <NativeTableCell>[];
          var colCount = 0;
          var allHeader = true;
          for (final cellEl in child.childElements) {
            final cTag = cellEl.localName.toLowerCase();
            if (cTag != 'td' && cTag != 'th') continue;
            final isHeader = inThead || cTag == 'th';
            if (!isHeader) allHeader = false;
            final colSpan =
                int.tryParse(cellEl.getAttribute('colspan') ?? '')?.clamp(1, 12) ??
                    1;
            cells.add(
              NativeTableCell(
                text: NativeMarkupParser._cleanText(cellEl.textContent),
                isHeader: isHeader,
                colSpan: colSpan,
              ),
            );
            colCount += colSpan;
          }
          if (cells.isNotEmpty) {
            maxCols = math.max(maxCols, colCount);
            rows.add(
              NativeTableRow(
                cells: cells,
                isHeaderRow: inThead || allHeader,
              ),
            );
          }
        }
      }
    }

    walkSection(tableEl, inThead: false);
    if (rows.isEmpty || maxCols == 0) return null;
    return NativeTableData(rows: rows, columnCount: maxCols);
  }

  NativeChapterDocument build() {
    // Populate footnote map for any local #id referenced by a noteref link.
    for (final id in _referencedLocalIds) {
      if (!_footnotes.containsKey(id)) {
        final text = _idTextMap[id];
        if (text != null && text.isNotEmpty) {
          _footnotes[id] = text;
        }
      }
    }
    return NativeChapterDocument.fromParsedBlocks(
      spineIndex: spineIndex,
      title: title.trim(),
      href: chapterHref,
      paragraphs: _paragraphs,
      totalChars: math.max(_cursor, 1),
      anchorOffsets: _anchorOffsets,
      footnotes: _footnotes,
    );
  }
}
