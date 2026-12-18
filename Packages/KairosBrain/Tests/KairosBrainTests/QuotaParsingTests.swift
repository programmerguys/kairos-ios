import Foundation
import Testing
@testable import KairosBrain

@Suite("ChatGPT & Gemini Quota Parsing")
struct QuotaParsingTests {
    @Test("Parses ChatGPT wham/usage secondary_window (weekly) and primary_window (5h)")
    func parseChatGPTWeeklyUsage() {
        let now = Date(timeIntervalSince1970: 1_766_100_000)
        let resetEpoch = 1_766_448_000
        let json = """
        {
          "plan_type": "plus",
          "rate_limit": {
            "allowed": true,
            "limit_reached": false,
            "primary_window": {
              "used_percent": 15,
              "reset_after_seconds": 3600
            },
            "secondary_window": {
              "used_percent": 18,
              "reset_at": \(resetEpoch)
            }
          }
        }
        """
        let quota = ChatGPTUsageQuota.parse(from: Data(json.utf8), now: now)
        #expect(quota != nil)
        #expect(quota?.weeklyRemainingPercent == 82)
        #expect(quota?.shortWindowRemainingPercent == 85)
        #expect(quota?.planType == "plus")
        #expect(quota?.weeklyResetAt == Date(timeIntervalSince1970: Double(resetEpoch)))
        #expect(quota?.isLow == false)
    }

    @Test("Falls back to primary_window and flags low quota when remaining < 20%")
    func parseChatGPTPrimaryFallbackAndLowFlag() {
        let now = Date(timeIntervalSince1970: 1_766_100_000)
        let json = """
        {
          "rate_limit": {
            "primary_window": {
              "used_percent": 86.4,
              "reset_after_seconds": 7200
            }
          }
        }
        """
        let quota = ChatGPTUsageQuota.parse(from: Data(json.utf8), now: now)
        #expect(quota?.weeklyRemainingPercent == 14)
        #expect(quota?.shortWindowRemainingPercent == nil)
        #expect(quota?.isLow == true)
        #expect(quota?.weeklyResetAt == now.addingTimeInterval(7200))
    }

    @Test("Parses Gemini API key probe HTTP status and rate-limit headers")
    func parseGeminiProbeResponses() {
        let ok = GeminiQuotaProbe.parseResponse(
            statusCode: 200,
            headers: [
                "X-RateLimit-Remaining-Requests": "58",
                "X-RateLimit-Limit-Requests": "60"
            ]
        )
        #expect(ok == .verified(rateLimitRemaining: 58, rateLimitLimit: 60))
        #expect(ok.badgeLabel == "已校验 · 58/60")

        let invalid = GeminiQuotaProbe.parseResponse(statusCode: 403, headers: [:])
        #expect(invalid == .invalidKey)

        let limited = GeminiQuotaProbe.parseResponse(statusCode: 429, headers: ["Retry-After": "30"])
        #expect(limited == .rateLimited(retryAfterSeconds: 30))
    }

    @Test("GeminiQuotaLedger accumulates real usageMetadata tokens and USD spend")
    func geminiLedgerTokenAccumulation() async {
        let ledger = GeminiQuotaLedger(initialCreditUSD: 100.0)
        let snap = await ledger.recordUsage(promptTokens: 100_000, candidatesTokens: 25_000, totalTokens: 125_000)
        #expect(snap.promptTokens == 100_000)
        #expect(snap.candidatesTokens == 25_000)
        #expect(snap.totalTokens == 125_000)
        // 0.1M * $0.50 + 0.025M * $2.00 = $0.05 + $0.05 = $0.10
        #expect(abs(snap.usedUSD - 0.10) < 0.0001)
    }
}
