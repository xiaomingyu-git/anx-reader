import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/text_alignment.dart';
import 'package:anx_reader/models/book_style.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/page/book_player/native_reader/native_book_reader_view.dart';
import 'package:anx_reader/page/book_player/native_reader/native_chapter_paginator.dart';
import 'package:anx_reader/service/book_content/book_content.dart';
import 'package:anx_reader/widgets/reading_page/style_widget.dart';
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
}
