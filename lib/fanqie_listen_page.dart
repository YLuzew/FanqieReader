import 'dart:async';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_language.dart';
import 'app_ui.dart';
import 'archive_design.dart';
import 'catalog.dart';
import 'fanqie_repository.dart';
import 'feature_pages.dart';
import 'fanqie_speech_source.dart';
import 'listening/audio_output.dart';
import 'listening/controller.dart';
import 'listening/models.dart';
import 'listening/store.dart';
import 'listening/widgets.dart';

/// 番茄听书。
///
/// 界面和控制器**就是**上游那套 `ListeningPanel` + `ListeningController`，
/// 不另画一套。番茄的特殊之处只有两点，都藏在注入里：
///   · 音频源换成 [FanqieSpeechAudioSource]（整章一条 CENC 音轨，解完落盘）；
///   · 段落切分换成 [fanqieWholeChapterSegment]（整章当作一段）。
/// 于是走带控件、倍速、定时关闭、音色面板全部原样复用。
class FanqieListenPage extends StatefulWidget {
  const FanqieListenPage({
    super.key,
    required this.book,
    required this.startChapter,
    required this.repository,
    this.reduceMotion = false,
  });

  final Novel book;
  final int startChapter;
  final FanqieRepository repository;
  final bool reduceMotion;

  @override
  State<FanqieListenPage> createState() => _FanqieListenPageState();
}

class _FanqieListenPageState extends State<FanqieListenPage> {
  ListeningController? _controller;
  FanqieSpeechAudioSource? _source;
  Object? _error;
  late int _chapter = widget.startChapter.clamp(
    0,
    widget.book.chapters.length - 1,
  );

  @override
  void initState() {
    super.initState();
    unawaited(_boot());
  }

  Future<void> _boot() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final temp = await getTemporaryDirectory();
      final source = FanqieSpeechAudioSource(
        api: widget.repository.api,
        bookId: widget.repository.ids.remoteIdFor(widget.book.id) ?? '',
        cacheDirectory: Directory('${temp.path}/fanqie-listen'),
      );
      source.currentItemId = '${widget.book.chapters[_chapter].id}';
      final controller = ListeningController(
        repository: widget.repository,
        audio: source,
        store: ListeningStore(preferences),
        outputFactory: createListeningOutput,
        // 整章一条音轨，切分必须跟着变；否则 controller 会按句切成上百段，
        // 每段都去拉一次整章，等于把同一章下载几百遍。
        segmenter: fanqieWholeChapterSegment,
      );
      if (!mounted) {
        await controller.dispose();
        return;
      }
      setState(() {
        _source = source;
        _controller = controller;
      });
      await controller.start(
        widget.book,
        chapter: _chapter,
        paragraph: 0,
        autoplay: true,
      );
    } on Object catch (failure) {
      if (mounted) setState(() => _error = failure);
    }
  }

  @override
  void dispose() {
    final controller = _controller;
    if (controller != null) unawaited(controller.dispose());
    super.dispose();
  }

  Future<void> _switchChapter(int delta) async {
    final next = _chapter + delta;
    if (next < 0 || next >= widget.book.chapters.length) return;
    _chapter = next;
    _source?.currentItemId = '${widget.book.chapters[next].id}';
    await _controller?.start(
      widget.book,
      chapter: next,
      paragraph: 0,
      autoplay: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return ArchiveFeaturePage(
      title: '听书',
      code: 'TOMATO / AUDIO',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: switch ((controller, _error)) {
              (null, final Object error?) => Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 32),
                  child: AppText('听书打不开：$error', textAlign: TextAlign.center),
                ),
              ),
              (null, _) => const Center(child: CupertinoActivityIndicator()),
              (final ListeningController ready, _) => ListeningPanel(
                controller: ready,
                novel: widget.book,
                chapter: _chapter,
                paragraph: 0,
                embedded: true,
              ),
            },
          ),
          // 章节切换留在面板外：番茄是「一章一条音轨」，换章等于换整条源，
          // 这不是上游那个「下一语段」能表达的，所以单独给一行。
          if (controller != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 20),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  GlassTextButton(
                    key: const ValueKey('fanqie-audio-prev'),
                    onPressed: _chapter > 0 ? () => _switchChapter(-1) : null,
                    child: const AppText('上一章'),
                  ),
                  GlassTextButton(
                    key: const ValueKey('fanqie-audio-next'),
                    onPressed: _chapter + 1 < widget.book.chapters.length
                        ? () => _switchChapter(1)
                        : null,
                    child: const AppText('下一章'),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
