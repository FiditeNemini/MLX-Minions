import Foundation
import MinionsEngine
import Testing

// D-141: an optional recurrent-depth loop per model (Settings ▸ Models), off by default. A depth
// is offered only when its sidecar bundle sits in the model's `loops/default_t<N>` folder.

@Suite struct DepthLoopTests {
    private func modelFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("depth-loop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func addBundle(_ passes: Int, to model: URL, declared: Int? = nil, weights: Bool = true) throws {
        let folder = model.appending(path: "loops/default_t\(passes)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"format":"x","num_passes":\#(declared ?? passes)}"#.utf8)
            .write(to: folder.appending(path: "loop_adapter_mlx.json"))
        if weights { try Data([0]).write(to: folder.appending(path: "loop_adapter_mlx.safetensors")) }
    }

    @Test func aModelWithoutBundlesOffersNoDepths() throws {
        #expect(DepthLoop.availablePasses(in: try modelFolder()) == [])
    }

    @Test func bundlesInTheModelFolderAreOfferedInOrder() throws {
        let model = try modelFolder()
        try addBundle(3, to: model)
        try addBundle(2, to: model)
        #expect(DepthLoop.availablePasses(in: model) == [2, 3])
        #expect(DepthLoop.bundle(in: model, passes: 3)?.lastPathComponent == "default_t3")
    }

    @Test func aBundleMissingWeightsOrDeclaringAnotherDepthIsIgnored() throws {
        let model = try modelFolder()
        try addBundle(2, to: model, weights: false)
        try addBundle(3, to: model, declared: 2)
        #expect(DepthLoop.availablePasses(in: model) == [])
        #expect(DepthLoop.bundle(in: model, passes: 2) == nil)
    }

    @Test func onlyQwen4ModelsTakeALoop() throws {
        let qwen4 = try modelFolder()
        try Data(#"{"model_type":"qwen4_moe"}"#.utf8).write(to: qwen4.appending(path: "config.json"))
        let other = try modelFolder()
        try Data(#"{"model_type":"qwen3_5"}"#.utf8).write(to: other.appending(path: "config.json"))
        #expect(DepthLoop.supports(model: qwen4))
        #expect(!DepthLoop.supports(model: other))
        #expect(!DepthLoop.supports(model: try modelFolder()))
    }

    @Test func onlyTwoOrThreePassesAreKeptAsChoices() {
        #expect(DepthLoop.sanitized(["a": 1, "b": 2, "c": 3, "d": 4, "e": 0]) == ["b": 2, "c": 3])
    }

    @Test func offOrAMissingBundleMeansNoLoop() throws {
        let model = try modelFolder()
        try addBundle(3, to: model)
        #expect(DepthLoop.resolve(model: model, chosen: nil) == nil)
        #expect(DepthLoop.resolve(model: model, chosen: 1) == nil)
        #expect(DepthLoop.resolve(model: model, chosen: 2) == nil)
        #expect(DepthLoop.resolve(model: model, chosen: 3)?.passes == 3)
    }
}
