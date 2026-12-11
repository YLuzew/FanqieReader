import 'dart:io';

import 'fanqie_api.dart';
import 'listening/cache.dart';
import 'listening/models.dart';

/// 把番茄的「整章一条 CENC 音轨」包装成上游听书体系认的音频源。
///
/// 上游模型是「一句一段、每段一个 TTS 文件」；番茄是「一章一个 MP4」。
/// 这里不去改那套模型，而是：
///   1. 由调用方注入一个「整章 = 单段」的 `segmenter`（见 ListeningController）；
///   2. 本类收到那唯一一段时，返回这一章解密后的 MP4。
/// 于是 `ListeningPanel`、走带控件、倍速、定时关闭全部原样复用。
class FanqieSpeechAudioSource implements SpeechAudioSource {
  FanqieSpeechAudioSource({
    required this.api,
    required this.bookId,
    required Directory cacheDirectory,
    this.toneId = 74,
  }) : _cacheDirectory = cacheDirectory;

  final FanqieApi api;
  final String bookId;
  final Directory _cacheDirectory;
  final int toneId;

  /// 当前要播的章节 id。页面换章时改这个值，下一次 `prepare` 就会拿到
  /// 新的那一章。整章单段模式下 controller 不会预取别的章节，所以这里
  /// 一个可变字段够用。
  String currentItemId = '';

  @override
  Future<File> prepare(
    SpeechSegment segment,
    SpeechVoice voice,
    SpeechCancellation cancellation,
  ) async {
    if (currentItemId.isEmpty) {
      throw const SpeechFailure('还没选好要听的章节');
    }
    cancellation.check();
    final file = await api.fetchChapterAudio(
      bookId,
      currentItemId,
      toneId: toneId,
      cacheDirectory: _cacheDirectory,
    );
    if (file == null) {
      throw const SpeechFailure('这一章没有可用的音轨', kind: SpeechFailureKind.content);
    }
    cancellation.check();
    return file;
  }

  /// 番茄的音轨在云端，没有离线音色可言。
  @override
  Future<List<SpeechVoice>> offlineVoices() async => const [];

  @override
  Future<List<SpeechVoice>> onlineVoices() async => const [
    SpeechVoice(
      id: '74',
      label: '番茄自然音',
      locale: 'zh-CN',
      source: ListeningSource.edge,
    ),
  ];

  // 文件缓存由 `fetchChapterAudio` 自己按 bookId/itemId-tone 管理，
  // 这里不参与淘汰，四个钩子留空即可。
  @override
  void protect(File file) {}

  @override
  void unprotect(File file) {}

  @override
  Future<void> invalidate(File file) async {}

  @override
  Future<void> trim() async {}
}

/// 「整章 = 单段」的切分器，喂给 `ListeningController.segmenter`。
///
/// 段文本用章节标题，这样面板上那行「当前语段」显示的是书名章节而不是
/// 一大段正文；`start/end` 给 0/1 是占位，整章模式下没有偏移意义。
List<SpeechSegment> fanqieWholeChapterSegment(List<String> paragraphs) {
  final title = paragraphs.isEmpty
      ? '本章'
      : paragraphs.firstWhere(
          (line) => line.trim().isNotEmpty,
          orElse: () => '本章',
        );
  return [SpeechSegment(0, 0, 1, title.trim().isEmpty ? '本章' : title.trim())];
}
