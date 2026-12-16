/// 非丨剪联网能力。
///
/// * [resolveVideoSource]：抖音、B站、快手、微博、小红书、皮皮搞笑、皮皮虾分享链接解析；
/// * [SmartVideoDownloader]：先 yt-dlp，失败再按解析出的直链下载；图集保存成图片文件夹；
/// * [LlmClient]、[SkillRunner]：调用用户自己配置的模型（OpenAI 兼容接口或本机 Codex / Claude Code）执行技能包。
///
/// 全部移植自 4.0 的 `subtitle_tab.py` 与 `multi_platform_downloader.py`。
library;

export 'src/cli_setup.dart';
export 'src/downloader.dart';
export 'src/http_fetcher.dart';
export 'src/llm_client.dart';
export 'src/parsers.dart';
export 'src/proofreader.dart';
export 'src/yt_dlp.dart';
