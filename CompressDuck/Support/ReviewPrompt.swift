import StoreKit
import SwiftData
import UIKit

/// 评价引导：累计腾出超过 1GB 时请求评分（使用现代 AppStore.requestReview 与谓词查询）
enum ReviewPrompt {
    @MainActor
    static func maybeRequest(context: ModelContext) {
        let alreadyAsked = UserDefaults.standard.bool(forKey: "duck.review.asked")
        guard !alreadyAsked else { return }

        let doneRaw = JobStatus.done.rawValue
        let descriptor = FetchDescriptor<CompressionRecord>(
            predicate: #Predicate<CompressionRecord> { $0.statusRaw == doneRaw }
        )
        let done = (try? context.fetch(descriptor)) ?? []
        let freed = done.reduce(Int64(0)) { acc, r in acc + r.savedBytes }
        guard freed > 1_000_000_000 else { return }

        UserDefaults.standard.set(true, forKey: "duck.review.asked")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let scene = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
                ?? UIApplication.shared.connectedScenes
                    .compactMap { $0 as? UIWindowScene }
                    .first
            guard let windowScene = scene else { return }
            AppStore.requestReview(in: windowScene)
        }
    }
}
