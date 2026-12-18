import 'dart:async';

import 'package:flutter/material.dart';
import 'package:html/parser.dart' as html_parser;

import 'book_search.dart';
import 'catalog.dart';
import 'fanqie_api.dart';
import 'fanqie_font.dart';
import 'fanqie_ids.dart';
import 'offline_repository.dart';
import 'publication_catalog.dart';
import 'tag_catalogue.dart';

// 番茄小说内容源。
//
// 把 LegacyWenkuRepository 的空桩换成这一层，UI / 阅读器 / 听书 / 缓存
// 全都不用动 —— 它们只认 NovelRepository 这套接口。
//
// 数据来自网页版（见 fanqie_api.dart 的说明）。一句话概括能力边界：
//   · 能读：任意公开书籍的详情、完整目录、正文章节（含字体混淆还原）。
//   · 不能搜：网页版搜索接口对未登录请求返回 200 + 空 body。
//   · 不能互动：段评、书评、书荒广场、阅读时长同步都需要登录态与番茄的签名。
//
// 搜索框仍然有用：粘贴番茄书籍链接或纯数字书号可以直接打开那本书。

/// 一个频道。对应 NovelRepository 之外的 PublicationCatalog。
class FanqieChannel {
  const FanqieChannel(this.id, this.name);
  final int id;
  final String name;
}

/// 番茄内容源。
class FanqieRepository extends NovelRepository
    implements PublicationCatalog, ProgressiveTagCatalogue {
  FanqieRepository({FanqieApi? api, FanqieIdMap? ids})
    : api = api ?? FanqieApi(),
      ids = ids ?? FanqieIdMap();

  /// 对外的 api 实例。账号层要往它的 cookie 字段写登录态，所以是公开的。
  final FanqieApi api;

  /// 远程 bookId ↔ 本地标识的映射。
  ///
  /// 番茄的 bookId 有 19 位，直接当 Novel.id 会被上游的 isLocalBook 当成
  /// 「没导入的本地书」而全线报错，细节见 fanqie_ids.dart。
  final FanqieIdMap ids;

  /// 详情缓存。find() 与 detail() 都从这里读，避免同一本书重复请求。
  final Map<int, Novel> _known = {};

  /// 目录缓存。
  final Map<int, List<NovelChapter>> _chapters = {};

  /// 发现页的番茄筛选。番茄的推荐流没有排序参数 —— 能被筛选的只有分类
  /// 落地页（new_category/landing），它带 sort_by / book_status / sub_category
  /// 三个维度。所以用户在发现页选了任一项之后，就切到落地页取书。
  int filterCategoryId = 1;
  String filterCategoryName = '都市';
  String filterSortBy = '24';
  String filterBookStatus = '2';
  String filterSubCategory = '0';
  bool filterActive = false;

  /// 顶栏那行字（「最近更新」）是 `DiscoverPage` 这个 StatelessWidget 里算的，
  /// 筛完改的是 repository 的字段，父级不会自己重建。加一个计数器，让顶栏
  /// 挂在上头，筛完一次就跟着变一次。
  final ValueNotifier<int> filterRevision = ValueNotifier<int>(0);

  /// 落地页里带回来的筛选项（sort_by / book_status / sub_category 三组）。
  Map<String, Object?> filterFacets = const {};

  static const channels = <FanqieChannel>[
    FanqieChannel(1, '推荐'),
    FanqieChannel(2, '男生'),
    FanqieChannel(3, '女生'),
    FanqieChannel(4, '出版'),
  ];

  @override
  Future<List<Novel>> list() async => const [];

  @override
  Future<Novel?> find(int id) async {
    final cached = _known[id];
    if (cached != null) return cached;
    return _book(id);
  }

  /// 搜索。
  ///
  /// 两条路：输入像书号 / 书籍链接就直接开那本书（省一次搜索）；
  /// 否则走 App 网关的 `search/page/v/`。
  @override
  /// 一页给满 99 本。
  ///
  /// 基类的 `NovelPage.fromItems` 默认 `pageSize = 20`，而番茄这个接口一次
  /// 就能拿 99 条 —— 不调大等于把已经付过钱的请求丢掉四份。
  @override
  Future<NovelPage> searchPage(
    String query, {
    int page = 1,
    bool refresh = false,
  }) async => NovelPage.fromItems(await search(query), page, pageSize: 99);

  /// 作者页同理：搜索结果里同作者的书一次全给，不再每页 20 条慢慢翻。
  @override
  Future<NovelPage> authorPage(
    String author, {
    int page = 1,
    bool refresh = false,
  }) async => NovelPage.fromItems(
    (await search(author))
        .where((book) => sameNovelAuthor(book.author, author))
        .toList(),
    page,
    pageSize: 99,
  );

  Future<List<Novel>> search(String query) async {
    final word = query.trim();
    if (word.isEmpty) return const [];
    final remote = _bookIdFromInput(word);
    if (remote != null) {
      final key = '$remote';
      final localId = await ids.localIdFor(key);
      final novel = await _fetch(key, localId);
      return novel == null ? const [] : [novel];
    }
    // 一次能拿 99 条（服务端实际少给 1 条），比以前 10 条宽得多。
    final hits = await api.searchBooks(word, count: 99);
    final novels = await _novelsFromApp(hits);
    // 搜索词正好是某位作者的名字时，把这位作者自己的书提到最前面。
    // 番茄的搜索是「书名 + 作者 + 标签」混排，搜作者名会混进别人的书 ——
    // 不排序的话，看起来就像「搜作者出来的全是书、真要找的那位反而埋在后面」。
    final own = novels
        .where((book) => sameNovelAuthor(book.author, word))
        .toList();
    if (own.isEmpty || own.length == novels.length) return novels;
    return [
      ...own,
      ...novels.where((book) => !sameNovelAuthor(book.author, word)),
    ];
  }

  /// 搜索结果 / 分类列表都是 App 网关的 snake_case 书对象，统一在这里转。
  Future<List<Novel>> _novelsFromApp(List<Map<String, Object?>> raw) async {
    final out = <Novel>[];
    for (final entry in raw) {
      final book = FanqieBook.fromAppJson(entry);
      if (book == null) continue;
      final localId = await ids.localIdFor(book.id);
      out.add(_toNovel(book, localId));
    }
    return out;
  }

  /// 带分类的搜索。
  ///
  /// 上游默认实现会拿 `'${book.id}'` 去比对用户输入 —— 但番茄书的 id 是本地
  /// 映射后的小整数（0x40000000 起），跟 19 位 bookId 永远对不上，于是选「ID」
  /// 分类搜索必然过滤成空。这里直接忽略分类，直达结果原样返回。
  @override
  Future<NovelPage> searchFilteredPage(
    String query, {
    BookSearchField field = BookSearchField.all,
    int page = 1,
    bool refresh = false,
  }) async => NovelPage.fromItems(await search(query), page);

  @override
  Future<Novel> detail(Novel novel) async {
    final fresh = await _book(novel.id);
    return fresh ?? novel;
  }

  /// 取目录。
  ///
  /// 网页版的书页里已经带了完整目录（chapterListWithVolume），
  /// 所以这里不需要额外请求 —— 只在详情没缓存过时才打一次。
  /// 章节 id → 这一章每个「显示段落」对应的上游 `<p idx="N">`。
  ///
  /// 番茄的段评用 idx 定位段落，而阅读器是按去掉空段后的显示序号排的。
  /// 第一段常常是张图（`<p><img></p>`，text 为空被 `_toPlainText` 滤掉），
  /// 于是两边从第一段就错位，气泡一个都落不到正地方。
  final _paragraphIds = <int, List<int>>{};

  /// 某章第 n 个显示段落对应的上游 idx；没记到就退回 n。
  int? paragraphIdAt(int chapterId, int index) {
    final ids = _paragraphIds[chapterId];
    if (ids == null || index < 0 || index >= ids.length) return null;
    return ids[index];
  }

  @override
  Future<List<NovelChapter>> chapters(int id) async {
    final cached = _chapters[id];
    if (cached != null) return cached;
    await _book(id);
    return _chapters[id] ?? const [];
  }

  @override
  @override
  Future<String> chapterContent(int novelId, NovelChapter chapter) async {
    if (chapter.id == 0) {
      throw const FanqieException('这一章拿不到编号，试试退出重进这本书');
    }
    final text = await _loadChapterText(chapter);
    // 打开章节就顺手把进度报上去。失败不打断阅读 —— 番茄的阅读时长同步
    // 本来就允许漏报，为了一个上报把正文卡住是本末倒置。
    unawaited(_reportProgress(novelId, chapter));
    return text;
  }

  Future<String> _loadChapterText(NovelChapter chapter) async {
    final parsed = await _fetchParsed(chapter);
    return decodeFanqieGlyphs(parsed.text);
  }

  /// 取一章正文的 HTML 并就地解析，顺手把 idx 记下来。
  Future<({String text, List<int> ids})> _fetchParsed(
    NovelChapter chapter,
  ) async {
    final data = await api.fetchChapter('${chapter.id}');
    final raw = data['content'];
    var source = raw;
    if (source is! String || source.trim().isEmpty) {
      // 少数章节的正文在 content 之外的键里，试一遍常见别名。
      final fallback = data['chapterContent'] ?? data['txt'] ?? data['text'];
      if (fallback is! String || fallback.trim().isEmpty) {
        throw const FanqieException('这一章取不到正文，可能需要在番茄里登录后阅读');
      }
      source = fallback;
    }
    final parsed = _parseChapterText(source);
    _paragraphIds[chapter.id] = parsed.ids;
    return parsed;
  }

  /// 确保这一章的「显示段落 → 上游 idx」映射在手。
  ///
  /// 正文走的是 `OfflineNovelRepository`，它**先查磁盘缓存，命中就直接返回**，
  /// 于是 `_loadChapterText` 根本不执行，`_paragraphIds` 永远是空的 ——
  /// 老书早就缓存过，所以段评气泡一次都没落对位置。这里单独补一次：
  /// 只有缺映射时才拉 HTML（只为拿 idx，正文用不用无所谓）。
  /// 番茄书架（云端）。
  ///
  /// 接口回来的是 `data` 里某个数组，每项要么本身就是一本书，要么套一层
  /// `book_data:[{...}]` —— 两种都吃过（先按 `book_data` 拆，再退回自身）。
  /// 字段名沿用 `FanqieBook.fromAppJson` 那套（书架和搜索走同一个网关）。
  /// 未登录或服务端没给书时返回空表，不抛异常。
  Future<List<Novel>> shelfBooks() async {
    final data = await api.fetchShelf();
    if (data == null) return const [];
    final raw = _shelfListFrom(data);
    final out = <Novel>[];
    for (final item in raw) {
      final Object? entry;
      if (item is Map) {
        final nested = item['book_data'];
        if (nested is List && nested.isNotEmpty) {
          // 合并父级字段：书名/封面有时挂在外层，书本身在内层。
          entry = <String, Object?>{...item, ...(nested.first as Map)};
        } else if (nested is Map) {
          entry = <String, Object?>{...item, ...nested};
        } else {
          entry = item;
        }
      } else {
        entry = item;
      }
      final book = FanqieBook.fromAppJson(entry);
      if (book == null) continue;
      final localId = await ids.localIdFor(book.id);
      out.add(_toNovel(book, localId));
    }
    return out;
  }

  /// 书架的书藏在哪个键下，各版本不一样。
  ///
  /// 试了 `books` / `book_list` / `data_list` 等一串都不中，说明它至少嵌了
  /// 两三层。与其继续猜键名，直接按「长得像一本书」在整棵树上找：带
  /// `book_id`（或 `book_data` 数组）的对象就是书。
  List<Object?> _shelfListFrom(Map<String, Object?> data) {
    final found = _findBooks(data);
    return found.isEmpty ? const [] : found;
  }

  /// 在响应里找「像书的对象」。
  ///
  /// 遍历策略照 duongden/fqapp1 的 `parseMediaItems`：只沿官方那几个
  /// 容器键往下走（深度放到 14，音频推荐流真的嵌四层 cell_data），
  /// 身份字段认全（书/短剧/漫画/有声各一套），撞上就算一本书。
  /// 之前只认 `book_id` 且深度 6，书架里一本书都找不出来。
  List<Object?> _findBooks(Object? node, {int depth = 0}) {
    final out = <Object?>[];
    void visit(Object? value, int level) {
      if (level > 14 || value == null) return;
      if (value is List) {
        for (final child in value) {
          visit(child, level + 1);
        }
        return;
      }
      if (value is! Map) return;
      // 短剧模板卡把标题/封面放在 video_data[].video_detail，提上来再说。
      final videoData = value['video_data'];
      if (videoData is List && videoData.isNotEmpty) {
        for (final child in videoData) {
          if (child is Map) {
            final detail = child['video_detail'];
            out.add(<String, Object?>{
              ...value,
              if (detail is Map) ...detail,
              ...child,
            });
          }
        }
      }
      if (_looksLikeBook(value)) out.add(value);
      for (final key in const [
        'tab_item',
        'cell_data',
        'cell_view',
        'book_data',
        'search_tabs',
        'data',
        'items',
        'lists',
        'item_data_list',
        'recommend_list',
      ]) {
        if (value.containsKey(key)) visit(value[key], level + 1);
      }
    }

    visit(node, depth);
    return out;
  }

  bool _looksLikeBook(Object? node) {
    if (node is! Map) return false;
    const identityKeys = [
      'book_id',
      'bookId',
      'video_id',
      'vid',
      'series_id',
      'pseries_id',
      'manga_id',
      'comic_id',
      'audio_book_id',
      'audio_id',
      'id',
      'item_id',
    ];
    for (final key in identityKeys) {
      final value = node[key];
      if (value != null && '$value'.isNotEmpty) {
        // `id` / `item_id` 太泛，必须同时带书名才认。
        if (key == 'id' || key == 'item_id') {
          final hasTitle = node['book_name'] != null || node['title'] != null;
          if (!hasTitle) continue;
        }
        return true;
      }
    }
    return false;
  }

  Future<void> ensureParagraphIds(int chapterId) async {
    if (_paragraphIds.containsKey(chapterId)) return;
    final chapter = _chapterById(chapterId);
    if (chapter == null) return;
    try {
      await _fetchParsed(chapter);
    } on Object {
      // 拿不到就当没有；气泡本来就是附加信息。
    }
  }

  NovelChapter? _chapterById(int chapterId) {
    for (final list in _chapters.values) {
      for (final chapter in list) {
        if (chapter.id == chapterId) return chapter;
      }
    }
    return null;
  }

  Future<void> _reportProgress(int novelId, NovelChapter chapter) async {
    // 没登录就别发 —— 发了也是「请先登录」，白白多一次请求。
    if ((api.cookie ?? '').isEmpty) return;
    final remote = ids.remoteIdFor(novelId);
    if (remote == null) return;
    try {
      await api.pushReadingProgress(bookId: remote, itemId: '${chapter.id}');
    } on Object catch (failure) {
      // 进度上报是尽力而为：网络、登录、接口变更都不该冒泡到阅读界面。
      debugPrint('番茄进度上报失败：$failure');
    }
  }

  @override
  Future<List<PublicationLibrary>> publicationLibraries({
    bool refresh = false,
  }) async => [
    for (final channel in channels)
      PublicationLibrary(channel.id, channel.name),
  ];

  /// 「发现」页。
  ///
  /// 番茄首页 SSR 里带三组书单（编辑推荐 / 本周强推 / 最近更新），一次请求
  /// 全拿到。首页没有分页，第二页直接返回空 —— 别让 UI 一直转圈。
  @override
  Future<NovelPage> browse({
    NovelSort sort = NovelSort.lastUpdate,
    int page = 1,
    bool refresh = false,
  }) async {
    if (filterActive) return _browseCategory(page);
    final feed = await api.fetchHomeFeed(page: page);
    final items = <Novel>[];
    for (final entry in feed.books) {
      // 商城接口返回的字段和搜索一样是 snake_case，走同一个解析器。
      final book = FanqieBook.fromAppJson(entry);
      if (book == null) continue;
      final localId = await ids.localIdFor(book.id);
      items.add(_toNovel(book, localId));
    }
    // 这一页的 items 已经是第 page 页的切片，不能再交给 fromItems 切一遍
    // （那样第 2 页会被 skip 掉整页）。hasMore 由 totalPages > page 推出来。
    return NovelPage(
      items: List.unmodifiable(items),
      page: page,
      totalPages: items.isEmpty ? page : page + 1,
    );
  }

  /// 走分类落地页取书。`offset` 是条数不是页码（番茄那边就叫 offset）。
  Future<NovelPage> _browseCategory(int page) async {
    final data = await api.fetchCategory(
      categoryId: filterCategoryId,
      offset: (page - 1) * 100,
      filters: {
        'sort_by': filterSortBy,
        'book_status': filterBookStatus,
        if (filterSubCategory != '0') 'sub_category': filterSubCategory,
      },
    );
    // 同一份响应就带着筛选项，顺手存下来，省一次请求。
    final rule = data['rule'];
    if (rule is Map) filterFacets = Map<String, Object?>.from(rule);
    final raw = data['book_info'];
    if (raw is! List) return NovelPage(items: const [], page: page);
    final items = await _novelsFromApp([
      for (final entry in raw)
        if (entry is Map) Map<String, Object?>.from(entry),
    ]);
    final hasMore = data['has_more'] == true;
    return NovelPage(
      items: List.unmodifiable(items),
      page: page,
      totalPages: hasMore ? page + 1 : page,
    );
  }

  /// 只取筛选项，不改当前状态。用户点开筛选面板时先调这个。
  Future<Map<String, Object?>> loadFilterFacets(int categoryId) async {
    final data = await api.fetchCategory(categoryId: categoryId, limit: 20);
    final rule = data['rule'];
    if (rule is Map) filterFacets = Map<String, Object?>.from(rule);
    return filterFacets;
  }

  /// 套用筛选。三个参数都传当前值，`active` 由调用方决定。
  /// 顶栏那行要显示的名字 —— sort_by 是数字，得翻回来。
  String get filterSortLabel => switch (filterSortBy) {
    '24' => '热门',
    '76' => '最新',
    '12' => '评分',
    _ => '综合',
  };

  void applyFilter({
    int? categoryId,
    String? categoryName,
    String? sortBy,
    String? bookStatus,
    String? subCategory,
    bool? active,
  }) {
    if (categoryId != null) filterCategoryId = categoryId;
    if (categoryName != null) filterCategoryName = categoryName;
    if (sortBy != null) filterSortBy = sortBy;
    if (bookStatus != null) filterBookStatus = bookStatus;
    if (subCategory != null) filterSubCategory = subCategory;
    if (active != null) filterActive = active;
    filterRevision.value++;
  }

  @override
  Future<NovelPage> browsePublication(
    int libraryId, {
    int page = 1,
    bool refresh = false,
  }) async => const NovelPage(items: [], page: 1);

  /// 按题材大类翻页。
  ///
  /// `tag` 传的是分类 id（1..13），可以带 `#` 前缀 —— 搜索页把
  /// 「#现代都市」这种输入当标签用，这里把 `#` 剥掉再解析。
  /// 子分类（法医、斩神那种）没有独立的树，只有落地页里的单项，
  /// 所以认不出来的 tag 直接回空页，不猜。
  @override
  Future<NovelPage> tagPage(
    String tag, {
    int page = 1,
    bool refresh = false,
    bool Function()? current,
    TagProgressCallback? onProgress,
  }) async {
    final categoryId = int.tryParse(tag.replaceAll('#', '').trim());
    if (categoryId == null || categoryId <= 0) {
      return const NovelPage(items: [], page: 1);
    }
    final data = await api.fetchCategory(
      categoryId: categoryId,
      offset: (page - 1) * 100,
    );
    final raw = data['book_info'];
    if (raw is! List) return const NovelPage(items: [], page: 1);
    final items = await _novelsFromApp([
      for (final entry in raw)
        if (entry is Map) Map<String, Object?>.from(entry),
    ]);
    return NovelPage.fromItems(items, page);
  }

  /// 按本地标识取一本书的详情与目录，并写进缓存。
  ///
  /// 传进来的 `id` 是 Novel.id（本地标识），不是番茄的 bookId —— 两者的
  /// 区别见 fanqie_ids.dart。
  Future<Novel?> _book(int id) async {
    final remote = ids.remoteIdFor(id);
    if (remote == null) {
      // 没有映射：要么是上一版直接把原始 bookId 塞进 Novel.id 留下的旧记录，
      // 要么这个 id 根本不是番茄的书。按原始 id 试一次，不额外分配。
      return _fetch('$id', id);
    }
    return _fetch(remote, id);
  }

  /// 真正去抓书页并组装 Novel。
  Future<Novel?> _fetch(String remoteId, int localId) async {
    final raw = await api.fetchBookPage(remoteId);
    final book = FanqieBook.fromJson(raw);
    if (book == null) return null;
    final novel = _toNovel(book, localId);
    _known[localId] = novel;
    final chapters = _chaptersFrom(raw, localId);
    _chapters[localId] = chapters;
    if (chapters.isNotEmpty) {
      _known[localId] = _toNovel(book, localId, chapters: chapters);
    }
    return _known[localId];
  }

  /// 把 `chapterListWithVolume` 摊平成章节列表。
  ///
  /// 结构是「卷 → 章节数组」，每卷自己可能叫 item_list 或直接是数组。
  /// 卷名写进 volumeTitle，volumeId 用卷名的哈希保证同一卷内一致。
  List<NovelChapter> _chaptersFrom(Map<String, Object?> page, int novelId) {
    final raw = page['chapterListWithVolume'];
    if (raw is! List) return const [];
    final result = <NovelChapter>[];

    // 番茄的 chapterListWithVolume 有两种形态，都要认：
    //   1) List<List<章节>>                     —— 2026-11-13 实测，卷名挂在每章的
    //                                              volume_name 上，外层只是分组
    //   2) List<{volume_name, item_list}>       —— 老版/别的入口的写法
    // 之前只认第二种，导致整本目录被当成「不是 Map」全部跳过、目录永远是空的。
    void take(List<Object?> items, String fallbackVolume) {
      for (final item in items) {
        final parsed = FanqieTocItem.fromJson(item, volume: fallbackVolume);
        if (parsed == null) continue;
        final chapterId = int.tryParse(parsed.id) ?? 0;
        if (chapterId == 0) continue;
        final title = parsed.volume.isEmpty ? fallbackVolume : parsed.volume;
        result.add(
          NovelChapter(
            parsed.title,
            '',
            id: chapterId,
            volumeId: title.isEmpty ? 0 : title.hashCode,
            volumeTitle: title,
          ),
        );
      }
    }

    for (final volume in raw) {
      if (volume is List) {
        take(volume, '');
      } else if (volume is Map) {
        final volumeTitle = _text(volume['volume_name']) ?? '';
        final items =
            volume['item_list'] ?? volume['chapterList'] ?? volume['list'];
        if (items is List) take(items, volumeTitle);
      }
    }
    return result;
  }

  Novel _toNovel(
    FanqieBook book,
    int id, {
    List<NovelChapter> chapters = const [],
  }) => Novel(
    id: id,
    title: book.title,
    author: book.author,
    genre: book.category,
    summary: book.summary,
    colors: _colorsFor(id),
    chapters: chapters,
    isComplete: book.completed,
    coverUrl: book.coverUrl.isEmpty ? null : book.coverUrl,
    lastUpdate: book.lastChapterTitle.isEmpty ? null : book.lastChapterTitle,
    chapterCount: book.chapterCount,
    score: book.score,
    reviewCount: book.reviewCount,
  );

  /// 从用户输入里认出一个 bookId。
  ///
  /// 接受三种写法：
  ///   7280435908500324388
  ///   https://fanqienovel.com/page/7280435908500324388
  ///   fanqienovel.com/page/7280435908500324388?enter_from=search
  static int? _bookIdFromInput(String input) {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return null;
    final digits = RegExp(r'\d{8,20}').firstMatch(trimmed);
    if (digits == null) return null;
    final value = int.tryParse(digits.group(0)!);
    if (value == null || value <= 0) return null;
    return value;
  }

  /// 封面还没加载时，用书号稳定地取两个色做占位底。
  static List<Color> _colorsFor(int id) {
    final hue = (id % 360).toDouble();
    return [
      HSLColor.fromAHSL(1, hue, 0.42, 0.58).toColor(),
      HSLColor.fromAHSL(1, (hue + 24) % 360, 0.38, 0.28).toColor(),
    ];
  }

  /// 番茄正文是 HTML 片段，阅读器要的是段落纯文本。
  ///
  /// 混淆码位已经由 decodeFanqieGlyphs 还原，这里只处理标签。
  /// 把正文 HTML 拆成段落，**同时**记下每段的上游 `idx`。
  ///
  /// 只有带文字的段落会进 [ids]；空段落（多半是插图）不产生显示段落，
  /// 但它在 `<p idx>` 里占的号不能丢 —— 段评是按 idx 定位的。
  static ({String text, List<int> ids}) _parseChapterText(String raw) {
    // RainAPI 的正文只有 `</p>` 没有 `<p>`，末尾还挂着一句「免费用户请
    // 不要下书」。不预处理的话 html 解析器一个 <p> 都找不到，只能把
    // 整章当一段。
    if (!raw.contains('<p') && raw.contains('</p>')) {
      raw = '<p>${raw.replaceAll('</p>', '</p><p>')}';
    }
    raw = raw.replaceAll(RegExp(r'\n?\s*为保证服务质量[^\n]*'), '');
    if (!raw.contains('<')) {
      final body = raw.trim();
      // 没有 HTML 时只能按空行切，idx 就是显示序号。
      final parts = body
          .split(RegExp(r'\n\s*\n'))
          .map((part) => part.trim())
          .where((part) => part.isNotEmpty)
          .toList();
      return (text: body, ids: [for (var i = 0; i < parts.length; i++) i]);
    }
    final document = html_parser.parse(raw);
    for (final node in document.querySelectorAll('script, style')) {
      node.remove();
    }
    final blocks = document.querySelectorAll('p');
    if (blocks.isEmpty) {
      final body = document.body?.text.trim() ?? raw.trim();
      return (text: body, ids: [0]);
    }
    final texts = <String>[];
    final ids = <int>[];
    var ordinal = 0;
    for (final element in blocks) {
      final text = element.text.trim();
      final attr = element.attributes['idx'];
      final id = attr == null ? ordinal : (int.tryParse(attr) ?? ordinal);
      ordinal++;
      if (text.isEmpty) continue;
      texts.add(text);
      ids.add(id);
    }
    return (text: texts.join('\n\n'), ids: ids);
  }

  static String? _text(Object? value) {
    if (value is String) return value.isEmpty ? null : value;
    if (value is num) return '$value';
    return null;
  }
}

/// 从任意一层仓库里找出能查番茄作者的那个 api。
///
/// 搜索页拿到的通常是 `OfflineNovelRepository`（外面套了离线缓存），
/// 真正联网的是它的 `remote`，所以往下剥一层再判断。
Future<List<FanqieAuthor>> Function(String query)? fanqieAuthorLookup(
  NovelRepository repository,
) {
  if (repository is FanqieRepository) return repository.api.searchAuthors;
  if (repository is OfflineNovelRepository) {
    return fanqieAuthorLookup(repository.remote);
  }
  return null;
}

/// 从仓库链上扒出番茄实现。发现页拿到的是套了离线缓存的
/// `OfflineNovelRepository`，筛选面板要知道自己面对的是番茄还是文库。
FanqieRepository? fanqieRepositoryOf(NovelRepository repository) {
  if (repository is FanqieRepository) return repository;
  if (repository is OfflineNovelRepository) {
    return fanqieRepositoryOf(repository.remote);
  }
  return null;
}
