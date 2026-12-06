import Foundation
import MinionsCore

/// The model MLX-Minions installs on first run (RT-003, BL-002): the user's tuned Qwen3.5-4B, MLX
/// 8-bit, public on Hugging Face (NOTES D-011). Pinned to one commit with every file's SHA-256.
/// To move to a new upload: `minions-mlx model manifest --hf-repo FiditeNemini/Qwen3.5-4B-thinking-mlx-8bit`
/// and paste the output here.
public enum DefaultModel {
    public static let manifestJSON = #"""
        {
          "files": [
            {
              "path": "README.md",
              "sha256": "c88ef7cd4a837f39187a9f203caddacd7578eff47653be2f8553aa5ac668661f",
              "size": 919
            },
            {
              "path": "chat_template.jinja",
              "sha256": "19b43ed4a381c5ff680a33611685df18c9af5f64c381878f0614b7f8f2cc5755",
              "size": 7967
            },
            {
              "path": "config.json",
              "sha256": "16e799a67f3b6ace0ddefc3054a8256ea1a16a3523a959052d7417ba9b0afe22",
              "size": 3168
            },
            {
              "path": "generation_config.json",
              "sha256": "0c35bb39fbaed1ac0656baabc4f4e9bda20214e12336d0e4e8755aac1f487c2e",
              "size": 115
            },
            {
              "path": "model.safetensors",
              "sha256": "d2a22db3482fc4b7b82fa62fcf874ed069a1acc1ed0be6013c32c831823b3fa0",
              "size": 5136694595
            },
            {
              "path": "model.safetensors.index.json",
              "sha256": "548c144165481f26b29b90155440e7dadecbeb68cd737f8cb350341389d539af",
              "size": 101984
            },
            {
              "path": "preprocessor_config.json",
              "sha256": "27225450ac9c6529872ee1924fcb0962ff5634834f817040f444118116f4e516",
              "size": 390
            },
            {
              "path": "processor_config.json",
              "sha256": "45fc17c8dd2474af6b493b52483c26c0584b0082d368c480f9fa611e73070040",
              "size": 991
            },
            {
              "path": "tokenizer.json",
              "sha256": "87a7830d63fcf43bf241c3c5242e96e62dd3fdc29224ca26fed8ea333db72de4",
              "size": 19989343
            },
            {
              "path": "tokenizer_config.json",
              "sha256": "c908cd42c5e6eac721445fb70841e45845a6a269c6ef2c595e97a578a9724671",
              "size": 1168
            },
            {
              "path": "video_preprocessor_config.json",
              "sha256": "7768af27c1fafa9cc9011c1dc20067e03f8915e03b63504550e11d5066986d13",
              "size": 385
            },
            {
              "path": "vocab.json",
              "sha256": "ce99b4cb2983d118806ce0a8b777a35b093e2000a503ebde25853284c9dfa003",
              "size": 6722759
            }
          ],
          "id": "Qwen3.5-4B-thinking-mlx-8bit",
          "mirrors": [
            "https://huggingface.co/FiditeNemini/Qwen3.5-4B-thinking-mlx-8bit/resolve/{revision}/{path}"
          ],
          "revision": "f7b61433a5b71ce97a2a71b6507dc9a9dc050cdf"
        }
        """#

    /// Decoded and validated like any other manifest; a bad literal fails the tests, not a user.
    public static var manifest: ModelManifest {
        // swift-format-ignore: NeverForceUnwrap
        try! ModelManifest.decode(Data(manifestJSON.utf8))
    }
}

extension DefaultModel {
    /// The model tasks use when their agent names none: the one the user chose, else the pinned
    /// default model when installed, else the first installed one. BUG-02/BUG-04: the app's model
    /// name used only the chosen one, so a fresh install (nothing chosen yet) reported "no model"
    /// and benchmark tasks asked for a model of that name.
    public static func effectiveID(chosen: String?, installed: [String]) -> String? {
        if let chosen { return chosen }
        return installed.contains(manifest.id) ? manifest.id : installed.first
    }
}
