import MinionsCore
import Testing

/// D-139: suggested settings per model family and kind of work.
struct RecommendedProfilesTests {
    @Test func qwen4CodeIsCoolerThanGeneral() throws {
        let general = try #require(
            RecommendedProfiles.recommendation(for: "Qwen4-35B-A3B-MLX-8bit", type: .general)
        )
        let code = try #require(
            RecommendedProfiles.recommendation(for: "Qwen4-35B-A3B-MLX-8bit", type: .code)
        )
        #expect(general.settings.temperature == 1.0)
        #expect(general.settings.topP == 0.95)
        #expect(general.settings.topK == 20)
        #expect(code.settings.temperature == 0.6)
        #expect(code.settings.thinking == true)
        #expect(!general.source.isEmpty)
    }

    @Test func qwen4WritingTurnsThinkingOff() throws {
        let writing = try #require(
            RecommendedProfiles.recommendation(for: "qwen4-35b-a3b-mlx-8bit", type: .writing)
        )
        #expect(writing.settings.thinking == false)
        #expect(writing.settings.temperature == 0.7)
        #expect(writing.settings.topP == 0.8)
    }

    @Test func everyKnownFamilyCoversEveryKindOfWorkAndValidates() throws {
        for id in [
            "Qwen4-35B-A3B-MLX-8bit", "Qwen3.5-4B-MLX-8bit", "Inkling-2-Mini-MLX-8bit",
            "Ornith-1.5-9B-MLX-8bit",
        ] {
            for type in TaskType.allCases {
                let rec = try #require(
                    RecommendedProfiles.recommendation(for: id, type: type),
                    "\(id) \(type)"
                )
                try rec.settings.validate()
            }
        }
    }

    @Test func unknownModelHasNone() {
        #expect(RecommendedProfiles.recommendation(for: "Some-Other-Model", type: .general) == nil)
    }

    @Test func maximumTokensStayWithinHalfTheContextLimit() throws {
        let rec = try #require(
            RecommendedProfiles.recommendation(
                for: "Qwen4-35B-A3B-MLX-8bit",
                type: .code,
                contextLimit: 16_384
            )
        )
        #expect(rec.settings.maxTokens == 8_192)
        let roomy = try #require(
            RecommendedProfiles.recommendation(
                for: "Qwen4-35B-A3B-MLX-8bit",
                type: .code,
                contextLimit: 262_144
            )
        )
        #expect(roomy.settings.maxTokens == 16_384)
    }
}
