import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/text_alignment.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/book_style.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/page/book_player/native_reader/native_book_reader_view.dart';
import 'package:anx_reader/page/book_player/native_reader/native_chapter_paginator.dart';
import 'package:anx_reader/page/book_player/native_reader/native_page_widgets.dart';
import 'package:anx_reader/service/book_content/book_content.dart';
import 'package:anx_reader/widgets/reading_page/style_widget.dart';
import 'package:archive/archive.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../service/book_test_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('native_book_reader_test_');
    SharedPreferences.setMockInitialValues({'useNativeBookEngine': true});
    await Prefs().initPrefs();
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('NativeChapterPaginator paginates forward/backward and stays fast on 500KB chapter',
      () {
    final hugeBuffer = StringBuffer('Giant Chapter\n');
    for (var i = 0; i < 4000; i++) {
      hugeBuffer.writeln(
        '第$i段：这是一段用于测试纯 Flutter 原生分页引擎性能的中文样例文本，验证百万字单章也能毫秒级按页渲染。',
      );
    }
    final doc = NativeChapterDocument.fromPlainText(
      spineIndex: 0,
      title: 'Giant Chapter',
      href: 'ch0.xhtml',
      plainText: hugeBuffer.toString(),
    );
    expect(doc.paragraphs.length, 4001);

    final spec = NativePageLayoutSpec.fromBookStyle(
      style: BookStyle(fontSize: 1.4, lineHeight: 1.6),
      columnWidth: 500,
      columnHeight: 600,
      alignment: TextAlignmentEnum.left,
    );
    final paginator = NativeChapterPaginator(document: doc, spec: spec);

    final sw = Stopwatch()..start();
    final page1 = paginator.layoutPageForward(0);
    final page2 = paginator.layoutPageForward(page1.endCharOffset);
    final midOffset = doc.totalChars ~/ 2;
    final midPage = paginator.layoutPageForward(midOffset);
    final prevFromMid = paginator.layoutPageBackward(midPage.startCharOffset);
    sw.stop();

    expect(page1.isEmpty, isFalse);
    expect(page2.startCharOffset, page1.endCharOffset);
    expect(page2.endCharOffset, greaterThan(page2.startCharOffset));
    expect(midPage.isEmpty, isFalse);
    expect(prevFromMid, isNotNull);
    expect(prevFromMid!.startCharOffset, lessThan(midPage.startCharOffset));
    expect(prevFromMid.endCharOffset, equals(midPage.startCharOffset));
    // Even on a 500KB single-chapter document, 4 page layouts must finish quickly.
    expect(sw.elapsedMilliseconds, lessThan(2000));
  });

  test('exact viewport pagination preserves every character and keeps totalPages constant',
      () {
    final paras = List.generate(
      35,
      (i) => '第${i + 1}段：这是一段中文与English混合的测试段落，用来验证按视口精确分页不会丢字或重字。',
    );
    final doc = NativeChapterDocument.fromPlainText(
      spineIndex: 0,
      title: 'Exact Chapter',
      href: 'exact.xhtml',
      plainText: paras.join('\n'),
    );
    final spec = NativePageLayoutSpec.fromBookStyle(
      style: BookStyle(fontSize: 1.4, lineHeight: 1.6),
      columnWidth: 360,
      columnHeight: 420,
      alignment: TextAlignmentEnum.left,
    );
    final paginator = NativeChapterPaginator(document: doc, spec: spec);
    final pages = paginator.paginateAll();
    expect(paginator.isExactComplete, isTrue);
    expect(pages.length, greaterThan(3));

    final fixedTotal = paginator.totalPages;
    expect(fixedTotal, pages.length);

    // Reconstruct every paragraph from the paginated segments and confirm
    // zero dropped or duplicated characters.
    final reconstructedByPara = <int, StringBuffer>{};
    for (var i = 0; i < pages.length; i++) {
      expect(paginator.totalPages, fixedTotal);
      expect(paginator.pageNumberForOffset(pages[i].startCharOffset), i + 1);
      for (final seg in pages[i].segments) {
        reconstructedByPara
            .putIfAbsent(seg.paragraphIndex, StringBuffer.new)
            .write(seg.text);
      }
    }

    expect(reconstructedByPara.length, doc.paragraphs.length);
    for (final para in doc.paragraphs) {
      expect(reconstructedByPara[para.index].toString(), para.text);
    }
  });

  testWidgets('NativeBookReaderView renders EPUB, turns pages, and jumps chapters',
      (tester) async {
    final longParagraphs = List.generate(
      40,
      (i) => 'Paragraph $i in chapter one with plenty of words to span multiple pages.',
    ).join('\n');
    final epub = createTestEpub(
      tempDir,
      fileName: 'native.epub',
      chapters: [
        ('Chapter One', longParagraphs),
        ('Chapter Two', 'Second chapter content appears right here.'),
      ],
    );

    final controller = NativeBookReaderController();
    final tocEvents = <List<TocItem>>[];
    final locations = <NativeReadingLocation>[];
    var loadEnded = false;

    await tester.pumpWidget(
      MaterialApp(
        home: SizedBox(
          width: 1000,
          height: 700,
          child: NativeBookReaderView(
            bookRef: BookRef(path: epub.path, format: BookFormat.epub),
            controller: controller,
            backgroundColor: Colors.white,
            textColor: Colors.black,
            bookStyle: BookStyle(fontSize: 1.4, lineHeight: 1.6),
            pageTurnStyle: PageTurn.slide,
            engine: DefaultBookContentEngine(useIsolate: false),
            onTocLoaded: tocEvents.add,
            onRelocated: locations.add,
            onLoadEnd: () => loadEnded = true,
            onError: (e) => fail('NativeBookReaderView error: $e'),
          ),
        ),
      ),
    );

    for (var i = 0; i < 15 && !loadEnded; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(loadEnded, isTrue);
    expect(tocEvents, isNotEmpty);
    expect(tocEvents.last.length, 2);
    expect(locations, isNotEmpty);
    expect(locations.last.spineIndex, 0);

    final initialOffset = locations.last.charOffset;
    await controller.nextPage();
    await tester.pumpAndSettle();
    expect(locations.last.charOffset, greaterThan(initialOffset));

    await controller.prevPage();
    await tester.pumpAndSettle();
    expect(locations.last.charOffset, initialOffset);

    await tester.runAsync(() => controller.nextChapter());
    await tester.pumpAndSettle();
    expect(locations.last.spineIndex, 1);
    expect(locations.last.chapterTitle, 'Chapter Two');

    // Jumping by CFI + charOffset + highlightText lands on the exact target page.
    await tester.runAsync(
      () => controller.goToCfi(
        'epubcfi(/6/2!)',
        spineIndex: 0,
        charOffset: longParagraphs.indexOf('Paragraph 30'),
        highlightText: 'Paragraph 30',
      ),
    );
    await tester.pumpAndSettle();
    expect(locations.last.spineIndex, 0);
    expect(locations.last.charOffset, greaterThan(0));
  });

  test('NativeChapterDocument.fromMarkup parses rich text, images, tables, and footnotes',
      () {
    const markup = '''
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <body>
    <h1 align="center">Rich Chapter</h1>
    <p>Normal <strong>bold</strong> and <em>italic</em> and <code>code()</code> with
      <a epub:type="noteref" href="#fn1">1</a>.</p>
    <blockquote><p>Quoted wisdom line.</p></blockquote>
    <ul><li>Item alpha</li><li>Item beta</li></ul>
    <hr/>
    <p><img src="../images/fig1.png" alt="Figure 1"/></p>
    <table>
      <thead><tr><th>Col A</th><th>Col B</th></tr></thead>
      <tbody><tr><td>Val 1</td><td>Val 2</td></tr></tbody>
    </table>
    <aside epub:type="footnote" id="fn1"><p>This is footnote one.</p></aside>
  </body>
</html>
''';

    final doc = NativeChapterDocument.fromMarkup(
      spineIndex: 0,
      title: 'Rich Chapter',
      href: 'OEBPS/text/ch1.xhtml',
      rawMarkup: markup,
      fallbackPlainText: '',
    );

    expect(
      doc.paragraphs.map((p) => p.kind).toList(),
      containsAll([
        NativeBlockKind.heading,
        NativeBlockKind.paragraph,
        NativeBlockKind.blockquote,
        NativeBlockKind.listItem,
        NativeBlockKind.horizontalRule,
        NativeBlockKind.image,
        NativeBlockKind.table,
      ]),
    );

    final heading = doc.paragraphs.first;
    expect(heading.headingLevel, 1);
    expect(heading.textAlign, TextAlign.center);

    final richPara = doc.paragraphs[1];
    expect(richPara.inlineSpans.any((s) => s.bold), isTrue);
    expect(richPara.inlineSpans.any((s) => s.italic), isTrue);
    expect(richPara.inlineSpans.any((s) => s.code), isTrue);
    expect(
      richPara.inlineSpans.any((s) => s.isFootnoteRef && s.href == '#fn1'),
      isTrue,
    );

    final imageBlock =
        doc.paragraphs.firstWhere((p) => p.kind == NativeBlockKind.image);
    expect(imageBlock.imageSrc, 'OEBPS/images/fig1.png');
    expect(imageBlock.imageAlt, 'Figure 1');

    final tableBlock =
        doc.paragraphs.firstWhere((p) => p.kind == NativeBlockKind.table);
    expect(tableBlock.tableData, isNotNull);
    expect(tableBlock.tableData!.columnCount, 2);
    expect(tableBlock.tableData!.rows.length, 2);
    expect(tableBlock.tableData!.rows.first.isHeaderRow, isTrue);

    expect(doc.footnotes['fn1'], 'This is footnote one.');

    // Paginate rich chapter and verify all blocks fit cleanly.
    final spec = NativePageLayoutSpec.fromBookStyle(
      style: BookStyle(fontSize: 1.2, lineHeight: 1.5),
      columnWidth: 420,
      columnHeight: 640,
      alignment: TextAlignmentEnum.left,
    );
    final paginator = NativeChapterPaginator(document: doc, spec: spec);
    final pages = paginator.paginateAll();
    expect(pages, isNotEmpty);
    final allKinds =
        pages.expand((p) => p.segments).map((s) => s.kind).toSet();
    expect(allKinds, contains(NativeBlockKind.image));
    expect(allKinds, contains(NativeBlockKind.table));
    expect(allKinds, contains(NativeBlockKind.horizontalRule));
  });

  testWidgets('NativeBookReaderView renders embedded image, table, and annotations from EPUB',
      (tester) async {
    // Minimal 1x1 transparent PNG.
    final pngBytes = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8/5+hHgAHggJ/PchI7wAAAABJRU5ErkJggg==',
    );
    final archive = Archive();
    void addStr(String name, String content) {
      final data = utf8.encode(content);
      archive.addFile(ArchiveFile(name, data.length, data));
    }

    addStr('mimetype', 'application/epub+zip');
    addStr(
      'META-INF/container.xml',
      '''<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>''',
    );
    addStr(
      'OEBPS/content.opf',
      '''<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>Rich Test Book</dc:title>
  </metadata>
  <manifest>
    <item id="ch1" href="text/ch1.xhtml" media-type="application/xhtml+xml"/>
    <item id="pic" href="images/pic.png" media-type="image/png"/>
  </manifest>
  <spine><itemref idref="ch1"/></spine>
</package>''',
    );
    addStr(
      'OEBPS/text/ch1.xhtml',
      '''<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <body>
    <h1>Rich Book Heading</h1>
    <p>Highlight target phrase appears inside this paragraph.<a epub:type="noteref" href="#fn1">1</a></p>
    <p><img src="../images/pic.png" alt="Sample Pic"/></p>
    <table>
      <thead><tr><th>Name</th><th>Score</th></tr></thead>
      <tbody><tr><td>Alice</td><td>99</td></tr></tbody>
    </table>
    <aside epub:type="footnote" id="fn1"><p>Footnote explanation here.</p></aside>
  </body>
</html>''',
    );
    archive.addFile(ArchiveFile('OEBPS/images/pic.png', pngBytes.length, pngBytes));

    final epubFile = File('${tempDir.path}/rich_book.epub')
      ..writeAsBytesSync(ZipEncoder().encode(archive)!);

    final engine = DefaultBookContentEngine(useIsolate: false);
    final bookRef = BookRef(path: epubFile.path, format: BookFormat.epub);

    // Verify BookContentEngine.readResource loads the embedded PNG bytes.
    final loadedBytes = await tester.runAsync(
      () => engine.readResource(bookRef, 'OEBPS/images/pic.png'),
    );
    expect(loadedBytes, equals(pngBytes));

    final savedNote = BookNote(
      id: 42,
      bookId: 1,
      content: 'Highlight target phrase',
      cfi: 'epubcfi(/6/2!/4/2/1:0,/4/2/1:23)',
      chapter: 'Rich Book Heading',
      type: 'highlight',
      color: 'FFD54F',
      createTime: DateTime.now(),
      updateTime: DateTime.now(),
    );

    final controller = NativeBookReaderController();
    var loadEnded = false;

    await tester.pumpWidget(
      MaterialApp(
        home: SizedBox(
          width: 800,
          height: 900,
          child: NativeBookReaderView(
            bookRef: bookRef,
            controller: controller,
            backgroundColor: Colors.white,
            textColor: Colors.black,
            bookStyle: BookStyle(fontSize: 1.2, lineHeight: 1.5),
            pageTurnStyle: PageTurn.noAnimation,
            engine: engine,
            initialAnnotations: [savedNote],
            onLoadEnd: () => loadEnded = true,
            onError: (e) => fail('NativeBookReaderView error: $e'),
          ),
        ),
      ),
    );

    for (var i = 0; i < 20 && (!loadEnded || find.byType(Image).evaluate().isEmpty); i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 50));

    expect(loadEnded, isTrue);
    expect(find.byType(Table), findsOneWidget);
    expect(find.byType(Image), findsOneWidget);
    expect(find.text('Alice'), findsOneWidget);

    // Adding & removing annotations dynamically updates without throwing.
    controller.addAnnotation(
      BookNote(
        id: 43,
        bookId: 1,
        content: 'this paragraph',
        cfi: 'epubcfi(/6/2!/4/2/1:30,/4/2/1:44)',
        chapter: 'Rich Book Heading',
        type: 'underline',
        color: '66BB6A',
        createTime: DateTime.now(),
        updateTime: DateTime.now(),
      ),
    );
    await tester.pump();
    controller.removeAnnotation(savedNote.cfi);
    await tester.pump();
  });

  testWidgets('Mouse click turns pages and mouse drag selects text without conflict',
      (tester) async {
    final longParagraphs = List.generate(
      40,
      (i) =>
          'Paragraph $i: selectable English words for mouse drag selection and click page turn testing.',
    ).join('\n');
    final epub = createTestEpub(
      tempDir,
      fileName: 'mouse_interaction.epub',
      chapters: [('Mouse Test Chapter', longParagraphs)],
    );

    final controller = NativeBookReaderController();
    final locations = <NativeReadingLocation>[];
    final selections = <NativeTextSelection>[];
    var menuToggled = 0;
    var overlayOpen = false;
    var loadEnded = false;

    await tester.pumpWidget(
      MaterialApp(
        home: SizedBox(
          width: 800,
          height: 600,
          child: NativeBookReaderView(
            bookRef: BookRef(path: epub.path, format: BookFormat.epub),
            controller: controller,
            backgroundColor: Colors.white,
            textColor: Colors.black,
            bookStyle: BookStyle(fontSize: 1.3, lineHeight: 1.5),
            pageTurnStyle: PageTurn.noAnimation,
            engine: DefaultBookContentEngine(useIsolate: false),
            onRelocated: locations.add,
            onToggleMenu: () => menuToggled++,
            onTextSelected: (sel) {
              selections.add(sel);
              overlayOpen = true;
            },
            onSelectionCleared: () {
              final wasOpen = overlayOpen;
              overlayOpen = false;
              return wasOpen;
            },
            onLoadEnd: () => loadEnded = true,
            onError: (e) => fail('NativeBookReaderView error: $e'),
          ),
        ),
      ),
    );

    for (var i = 0; i < 15 && !loadEnded; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await tester.pump();

    expect(loadEnded, isTrue);
    final page1Offset = locations.last.charOffset;

    // 1. Mouse click on right 20% turns to next page.
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(720, 300));
    await mouse.down(const Offset(720, 300));
    await mouse.up();
    await tester.pump();
    await tester.pump();
    expect(locations.last.charOffset, greaterThan(page1Offset));

    // 2. Mouse click on left 20% turns back to page 1.
    await mouse.moveTo(const Offset(80, 300));
    await mouse.down(const Offset(80, 300));
    await mouse.up();
    await tester.pump();
    await tester.pump();
    expect(locations.last.charOffset, equals(page1Offset));

    // 3. Mouse click in center toggles menu.
    await tester.pump(const Duration(seconds: 1));
    await mouse.moveTo(const Offset(400, 300));
    await mouse.down(const Offset(400, 300));
    await mouse.up();
    await tester.pump();
    await tester.pump();
    expect(menuToggled, equals(1));

    // 4. Mouse drag across the first rendered text block selects text and does NOT turn page.
    await tester.pump(const Duration(seconds: 1));
    final firstTextRect = tester.getRect(find.byType(RichText).first);
    final startPt = Offset(firstTextRect.left + 8, firstTextRect.top + 10);
    final endPt = Offset(
      (firstTextRect.left + 180).clamp(startPt.dx + 40, firstTextRect.right - 4),
      firstTextRect.top + 10,
    );
    await mouse.moveTo(startPt);
    await mouse.down(startPt);
    for (var step = 1; step <= 5; step++) {
      final t = step / 5.0;
      await mouse.moveTo(Offset.lerp(startPt, endPt, t)!);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await mouse.up();
    await tester.pump();
    await tester.pump();
    expect(selections, isNotEmpty);
    expect(selections.last.text.trim(), isNotEmpty);
    // Standard 2-comma EPUB range CFI must parse back to spine 0.
    expect(
      EpubCfiBuilder.toSpineIndex(EpubCfiBuilder.parse(selections.last.cfi)),
      equals(0),
    );
    expect(overlayOpen, isTrue);
    expect(locations.last.charOffset, equals(page1Offset));

    // 5. Adding highlight for the selected range renders colored TextSpan background.
    controller.addAnnotation(
      BookNote(
        id: 101,
        bookId: 1,
        content: selections.last.text,
        cfi: selections.last.cfi,
        chapter: 'Mouse Test Chapter',
        type: 'highlight',
        color: 'FFD700',
        createTime: DateTime.now(),
        updateTime: DateTime.now(),
      ),
    );
    await tester.pump();

    bool spanHasBg(InlineSpan span) {
      if (span is TextSpan) {
        if (span.style?.backgroundColor != null) return true;
        if (span.children != null) {
          for (final child in span.children!) {
            if (spanHasBg(child)) return true;
          }
        }
      }
      return false;
    }

    bool hasColoredHighlightSpan() {
      for (final widget in tester.widgetList<RichText>(find.byType(RichText))) {
        if (spanHasBg(widget.text)) return true;
      }
      return false;
    }

    expect(hasColoredHighlightSpan(), isTrue);

    // 6. Clicking outside clears selection and dismisses the context menu overlay
    // without accidentally turning the page.
    await tester.pump(const Duration(seconds: 1));
    await mouse.moveTo(const Offset(720, 300));
    await mouse.down(const Offset(720, 300));
    await mouse.up();
    await tester.pump();
    await tester.pump();
    expect(overlayOpen, isFalse);
    expect(locations.last.charOffset, equals(page1Offset));

    await mouse.removePointer();
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('Two-column mode highlights only the right column when duplicate text exists in both columns',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // Repeat the same phrase across many paragraphs so both left & right
    // columns contain identical words.
    final repeated = List.generate(
      40,
      (i) => 'SharedPhrase appears in paragraph $i with enough filler text to fill two columns nicely.',
    ).join('\n');
    final epub = createTestEpub(
      tempDir,
      fileName: 'two_col_highlight.epub',
      chapters: [('Two Column Chapter', repeated)],
    );

    final controller = NativeBookReaderController();
    final selections = <NativeTextSelection>[];
    var loadEnded = false;

    await tester.pumpWidget(
      MaterialApp(
        home: SizedBox(
          width: 1200,
          height: 700,
          child: NativeBookReaderView(
            bookRef: BookRef(path: epub.path, format: BookFormat.epub),
            controller: controller,
            backgroundColor: Colors.white,
            textColor: Colors.black,
            bookStyle: BookStyle(
              fontSize: 1.3,
              lineHeight: 1.5,
              maxColumnCount: 2,
            ),
            pageTurnStyle: PageTurn.noAnimation,
            engine: DefaultBookContentEngine(useIsolate: false),
            onTextSelected: selections.add,
            onLoadEnd: () => loadEnded = true,
            onError: (e) => fail('NativeBookReaderView error: $e'),
          ),
        ),
      ),
    );

    for (var i = 0; i < 15 && !loadEnded; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await tester.pump();

    expect(loadEnded, isTrue);
    final columns = find.byType(NativePageColumn);
    expect(columns, findsNWidgets(2));

    final leftColWidget = tester.widget<NativePageColumn>(columns.at(0));
    final rightColWidget = tester.widget<NativePageColumn>(columns.at(1));
    expect(rightColWidget.slice.startCharOffset,
        greaterThan(leftColWidget.slice.startCharOffset));

    // Drag-select text inside the RIGHT column.
    final rightRect = tester.getRect(columns.at(1));
    final startPt = Offset(rightRect.left + 8, rightRect.top + 12);
    final endPt = Offset(rightRect.left + 140, rightRect.top + 12);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: startPt);
    await mouse.down(startPt);
    for (var step = 1; step <= 5; step++) {
      await mouse.moveTo(Offset.lerp(startPt, endPt, step / 5.0)!);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await mouse.up();
    await tester.pump();
    await tester.pump();

    expect(selections, isNotEmpty);
    // Selection offset MUST land inside the RIGHT column, never the LEFT column.
    expect(
      selections.last.startOffset,
      greaterThanOrEqualTo(rightColWidget.slice.startCharOffset),
    );

    // Add highlight and verify ONLY the right column renders the highlight.
    controller.addAnnotation(
      BookNote(
        id: 202,
        bookId: 1,
        content: selections.last.text,
        cfi: selections.last.cfi,
        chapter: 'Two Column Chapter',
        type: 'highlight',
        color: 'FFD700',
        createTime: DateTime.now(),
        updateTime: DateTime.now(),
      ),
    );
    await tester.pump();

    bool subtreeHasHighlightBg(Finder root) {
      bool spanHasBg(InlineSpan span) {
        if (span is TextSpan) {
          if (span.style?.backgroundColor != null) return true;
          if (span.children != null) {
            for (final c in span.children!) {
              if (spanHasBg(c)) return true;
            }
          }
        }
        return false;
      }

      for (final rt in tester.widgetList<RichText>(
        find.descendant(of: root, matching: find.byType(RichText)),
      )) {
        if (spanHasBg(rt.text)) return true;
      }
      return false;
    }

    expect(subtreeHasHighlightBg(columns.at(0)), isFalse);
    expect(subtreeHasHighlightBg(columns.at(1)), isTrue);

    await mouse.removePointer();
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
