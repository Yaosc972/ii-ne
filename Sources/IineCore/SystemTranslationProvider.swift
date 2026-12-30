import Foundation
import Translation

/// 系统自带翻译。本 SDK 的直连会话 init 在 macOS 26 起可用，低版本走 .unavailable。
public struct SystemTranslationProvider: TranslationProvider {
    public init() {}

    public func translate(_ text: String, to targetLanguage: String) async throws -> String {
        try Task.checkCancellation()
        guard #available(macOS 26.0, *) else {
            throw TranslationError.unavailable("系统翻译需要 macOS 26 及以上")
        }
        return try await translateWithDetectedSource(text, target: Locale.Language(identifier: targetLanguage))
    }

    @available(macOS 26.0, *)
    private func translateWithDetectedSource(_ text: String, target: Locale.Language) async throws -> String {
        guard let detected = TranslationTargetResolver.detectedSourceLanguage(text) else {
            throw TranslationError.unavailable("无法识别选区文字的源语言")
        }
        let source = Locale.Language(identifier: detected)
        guard source.languageCode != target.languageCode else {
            throw TranslationError.unavailable("原文和目标语言相同，请更换目标语言或选择自动")
        }
        let downloadHint = "请在系统设置的「通用 → 语言与地区 → 翻译语言」下载所需语言后重试"
        let status = await LanguageAvailability().status(from: source, to: target)
        try Task.checkCancellation()
        switch status {
        case .installed: break
        case .supported: throw TranslationError.unavailable(downloadHint)
        case .unsupported: throw TranslationError.unavailable("系统翻译不支持这组语言，请更换目标语言或翻译服务")
        @unknown default: break
        }
        let session = TranslationSession(installedSource: source, target: target)
        do {
            try await session.prepareTranslation()
            try Task.checkCancellation()
            let response = try await session.translate(text)
            try Task.checkCancellation()
            return response.targetText
        } catch Translation.TranslationError.notInstalled {
            throw TranslationError.unavailable(downloadHint)
        } catch let error as Translation.TranslationError {
            throw TranslationError.unavailable(error.failureReason ?? error.errorDescription ?? "系统翻译不可用")
        }
    }
}
