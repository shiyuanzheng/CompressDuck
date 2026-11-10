import StoreKit
import SwiftData

/// 评价引导：累计腾出超过 1GB 时请求评分（用户最爽的时刻）
enum ReviewPrompt {
    static func maybeRequest(context: ModelContext) {
        let done = (try? context.fetch(FetchDescriptor<CompressionRecord>()))?.filter { $0.status == .done } ?? []
        let freed = done.reduce(Int64(0)) { acc, r in acc + r.savedBytes }
        let alreadyAsked = UserDefaults.standard.bool(forKey: "duck.review.asked")
        guard freed > 1_000_000_000, !alreadyAsked else { return }
        UserDefaults.standard.set(true, forKey: "duck.review.asked")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            let scene = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first
            guard let windowScene = scene else { return }
            SKStoreReviewController.requestReview(in: windowScene)
        }
    }
}
