import Foundation
import MinionsCore

/// The team's recommended models (D-132, hf-onboarding): MLX 8-bit folders in the private
/// Hugging Face repo `FiditeNemini/mlx-minions`, each pinned by manifest to commit 62bdf53.
/// Setup lists them with what each is for and how much memory it wants; downloading needs a
/// Hugging Face read token with access to the repo (Keychain, `RecommendedModels.tokenKey`).
/// Regenerate the manifests after a new upload (docs/dev/recommended-models.md).
public enum RecommendedModels {
    public static let repo = "FiditeNemini/mlx-minions"
    /// The Keychain entry of the Hugging Face read token.
    public static let tokenKey = "huggingface.token"

    public struct Entry: Sendable, Identifiable, Hashable {
        public var id: String { manifest.id }
        public let title: String
        public let role: String
        /// Unified memory below which the model is likely too big to run comfortably.
        public let suggestedMemoryGB: Int
        public let seesImages: Bool
        public let manifest: ModelManifest
    }

    public static let all: [Entry] = {
        let manifests =
            (try? JSONDecoder().decode([ModelManifest].self, from: Data(manifestsJSON.utf8))) ?? []
        let byID = Dictionary(uniqueKeysWithValues: manifests.map { ($0.id, $0) })
        let entries: [(String, String, String, Int, Bool)] = [
            ("Qwen4-35B-A3B-MLX-8bit", "Qwen4 35B-A3B", "General work and coding", 96, true),
            ("Inkling-2-Mini-MLX-8bit", "Inkling 2 Mini", "Research and writing", 32, true),
            ("Ornith-1.5-9B-MLX-8bit", "Ornith 1.5 9B", "Starter default", 16, true),
            ("Qwen3.5-4B-MLX-8bit", "Qwen3.5 4B", "Starter default, smallest", 16, true),
        ]
        return entries.compactMap { id, title, role, memory, images in
            byID[id].map {
                Entry(title: title, role: role, suggestedMemoryGB: memory, seesImages: images, manifest: $0)
            }
        }
    }()

    static let manifestsJSON = #"""
        [
          {
            "files": [
              {
                "path": "chat_template.jinja",
                "sha256": "33d8fe1cbc49b3320af4afe54b00b9cb14dbf26745e2284fa601bbf46eb958e0",
                "size": 11897
              },
              {
                "path": "config.json",
                "sha256": "e6d60019df2479b700341c2b0d953ff3dee36fecf6e41824a4a239489341c123",
                "size": 4766
              },
              {
                "path": "encoding_qwen4.py",
                "sha256": "65b904c1196040fce39387469b9c94a80d005a031eef441fdcdc282f2ee50ad7",
                "size": 32745
              },
              {
                "path": "generation_config.json",
                "sha256": "fd7aeda4b1c5c23c80381ab32a06bde66a1da9a0266a3ae75eff7395c83a09fc",
                "size": 201
              },
              {
                "path": "model-00001-of-00012.safetensors",
                "sha256": "a40d1a4ef6a8092b474c8d601afa6afaebc39a44eb31118604e18c9742a98f2f",
                "size": 5061161657
              },
              {
                "path": "model-00002-of-00012.safetensors",
                "sha256": "2147eb95028082f7a38794d85e4062a6da003c9bfb6887d1bb0d1f3fe6509dd7",
                "size": 5360068814
              },
              {
                "path": "model-00003-of-00012.safetensors",
                "sha256": "88c5bb210059ff8428d9e90965fe6c5f32a14d9853f94d45b4944d1831f48553",
                "size": 4160081679
              },
              {
                "path": "model-00004-of-00012.safetensors",
                "sha256": "c295412a4d02d1eeecbf94aaac3a4626de0a01c3ccb15f553381aa846bd8c46f",
                "size": 5360133961
              },
              {
                "path": "model-00005-of-00012.safetensors",
                "sha256": "24a338ed113b7b0cbe0b60cfe5f591edb8a71ec7be794aa9582c607b5e056e71",
                "size": 5127864945
              },
              {
                "path": "model-00006-of-00012.safetensors",
                "sha256": "fd7881f1a3f97ca7005ee56bdaba4cf0fef6cc9af24b5b2b94b8c6973bc2f990",
                "size": 5366304773
              },
              {
                "path": "model-00007-of-00012.safetensors",
                "sha256": "11e95b7d30fc454fc8f965861134981e18d184fc87ea0eed57a64ab077514939",
                "size": 5147140382
              },
              {
                "path": "model-00008-of-00012.safetensors",
                "sha256": "40ab908fe6450844a006a40d38e0c7d0b014b571220dc42adf3c47bae1fc2179",
                "size": 5133256121
              },
              {
                "path": "model-00009-of-00012.safetensors",
                "sha256": "9bac9476281c5e45fccf89c60055fcc7067a4d1a67cfdad249fa0913bc3a00ff",
                "size": 5138751542
              },
              {
                "path": "model-00010-of-00012.safetensors",
                "sha256": "22747549bf6c1e8a1a0af66a09a098c9d70f8f406c7f740a386186c7d657bed8",
                "size": 5360809485
              },
              {
                "path": "model-00011-of-00012.safetensors",
                "sha256": "44773dc1520ff5ea080d6baa002aecafdb12fc8a021c7a8e1f21009b7d16ec0c",
                "size": 5147140456
              },
              {
                "path": "model-00012-of-00012.safetensors",
                "sha256": "f9100dae97b268fafeb91f4c16e4cb0ef557ed4f30e3939aa2ebbf64273678ab",
                "size": 3539901042
              },
              {
                "path": "model.safetensors.index.json",
                "sha256": "4c5bd49fb9007a363c8230a65d63995f1b2c7de6490f5ac498994a76e0a1b891",
                "size": 251324
              },
              {
                "path": "preprocessor_config.json",
                "sha256": "87f21cf5bc2c54d3932ae6f9c1a7a7bae4fa08f622a78b92242ff291f1aaad3b",
                "size": 476
              },
              {
                "path": "processing_qwen4.py",
                "sha256": "8dc71255f89c3011b1b5ff58fc273b924c758a7cc08b80655a319d41b582bef8",
                "size": 31336
              },
              {
                "path": "processor_config.json",
                "sha256": "7d9a7834fe6f1b1510142f99002d51cef1654761976925642f08997b4dc276af",
                "size": 132
              },
              {
                "path": "qwen4_detector.py",
                "sha256": "c2d6667ed07497bda43030ad7e5b971d5248dd36a1e95f85fa2d80c8f42c3e05",
                "size": 7781
              },
              {
                "path": "tiktoken.model",
                "sha256": "0962a705e31bbe4a227efd28017240ad97378a5aeb16ea0fa0b818048dda7315",
                "size": 4827458
              },
              {
                "path": "tokenization_qwen4.py",
                "sha256": "ce4252e2cbc736892abbb28b20270c3aa72246c42699367d926de1128e6eaa18",
                "size": 14766
              },
              {
                "path": "tokenizer.json",
                "sha256": "ace7a7a7676bbabae8abf8bc45f26e52588a685a01b3f0b2f28393fd66fb243b",
                "size": 33006252
              },
              {
                "path": "tokenizer_config.json",
                "sha256": "862ed6fd7cc98efdcc1b38a15b3203744b4573151537f34fbd6521b4a8769b62",
                "size": 1665
              },
              {
                "path": "video_preprocessor_config.json",
                "sha256": "c84e9c5e79d3d05b7cdd19362a03d9b41cc1cc1af4c41b7ddabe399c1628a85a",
                "size": 471
              }
            ],
            "id": "Qwen4-35B-A3B-MLX-8bit",
            "mirrors": [
              "https://huggingface.co/FiditeNemini/mlx-minions/resolve/{revision}/Qwen4-35B-A3B-MLX-8bit/{path}"
            ],
            "revision": "62bdf53ffc971a8fbf6eabada47ab2d6335841be"
          },
          {
            "files": [
              {
                "path": "INJECTED.txt",
                "sha256": "a6612927a6fc0fefb886c9b1e2867f843252c50d6a7104806a84ce1bdeb04b71",
                "size": 4578
              },
              {
                "path": "VERIFY.md",
                "sha256": "eaf622ed8a7ac67d475a829d5ec5aefad907fa317cf98003704cedecd8c0ee8b",
                "size": 7638
              },
              {
                "path": "chat_template.jinja",
                "sha256": "53a9035f3255945704b5857657cfb00c1165090c0641c4f782a0cbf268cc16dc",
                "size": 6868
              },
              {
                "path": "config.json",
                "sha256": "3033b6041ac74f38929544d2d7870e1b810d6d0c673045e8246fa5908e259dea",
                "size": 2742
              },
              {
                "path": "generation_config.json",
                "sha256": "a08737c07a65a8fdf69f7cf086576210e5aad4b241437090b26d7b0c4f7905f7",
                "size": 98
              },
              {
                "path": "model-00001-of-00004.safetensors",
                "sha256": "56297410571c1483f9cc0883bb4c3f64a9482cbe887b27f97502331a5a9d55d7",
                "size": 5265144050
              },
              {
                "path": "model-00002-of-00004.safetensors",
                "sha256": "6b357ced349c11d17b99ee085a807183119e6de04c459b49381a39961fb9b53c",
                "size": 5070089082
              },
              {
                "path": "model-00003-of-00004.safetensors",
                "sha256": "b1aecbffa6c714f65419b2df12028152c4a18616506783a27edee567f068e50c",
                "size": 5314456813
              },
              {
                "path": "model-00004-of-00004.safetensors",
                "sha256": "0cb75db7f3c9af05cf7b7248fc6db1b7be5678264b18b9a2cc63c65ff8ac43cf",
                "size": 2444797964
              },
              {
                "path": "model.safetensors.index.json",
                "sha256": "6280a78342c6b765c41340e037d53acbc061b75fa7389c0bbb72f82988d8e64c",
                "size": 154405
              },
              {
                "path": "mtp.safetensors",
                "sha256": "7c3b651317f01f73bcf4e1dceba66ef8b7e1a1eac6bc171e882e690a4b10a1d2",
                "size": 635801416
              },
              {
                "path": "processor_config.json",
                "sha256": "d7350adce18c8be4b607f261c8f0f7eabbf720bb7aaf648a43d4f8372bbacc2d",
                "size": 461
              },
              {
                "path": "special_tokens_map.json",
                "sha256": "c16f44b3594563d82743ddb0417a2be1bfe3e2000dfad2da4b8f32554593e1a0",
                "size": 529
              },
              {
                "path": "tokenizer.json",
                "sha256": "7f332727f9a3f093dd452a39cc978e6757627e5dad1b0673aa4e75174f236dd6",
                "size": 26178678
              },
              {
                "path": "tokenizer_config.json",
                "sha256": "bf09342d285139fd37ce10c70878af1d52cb390e9901e10248654293a80ee636",
                "size": 13235
              }
            ],
            "id": "Inkling-2-Mini-MLX-8bit",
            "mirrors": [
              "https://huggingface.co/FiditeNemini/mlx-minions/resolve/{revision}/Inkling-2-Mini-MLX-8bit/{path}"
            ],
            "revision": "62bdf53ffc971a8fbf6eabada47ab2d6335841be"
          },
          {
            "files": [
              {
                "path": "chat_template.jinja",
                "sha256": "9dd2fbd270feaa1fbef2d4f634d7887c9c506e3bde140f8e7351c8944e8fd235",
                "size": 7593
              },
              {
                "path": "config.json",
                "sha256": "7165abc1c47d037e3a4a8737f65ec42a2656dc2ad8dd5ad793a50b3f5c55adc1",
                "size": 3608
              },
              {
                "path": "model-00001-of-00002.safetensors",
                "sha256": "9f386b3c333244b334291f5f7c805a1f995401add044369af6c8f6bef6842c27",
                "size": 5339521769
              },
              {
                "path": "model-00002-of-00002.safetensors",
                "sha256": "95dbd2b97103b48ac5317c00863314aec22e77aa1230efd732cbf3059d27f9a0",
                "size": 5087069142
              },
              {
                "path": "model.safetensors.index.json",
                "sha256": "d5f988b19a21f9799d71bad1610be045d597204148d65e25dc1f2a8f8fe53cdf",
                "size": 123593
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
                "sha256": "06b9509352d2af50381ab2247e083b80d32d5c0aba91c272ca9ff729b6a0e523",
                "size": 19989325
              },
              {
                "path": "tokenizer_config.json",
                "sha256": "792fa3f0cb88b111e54ef3134c873531008c4df471d108da17903426e308aa7b",
                "size": 1165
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
            "id": "Ornith-1.5-9B-MLX-8bit",
            "mirrors": [
              "https://huggingface.co/FiditeNemini/mlx-minions/resolve/{revision}/Ornith-1.5-9B-MLX-8bit/{path}"
            ],
            "revision": "62bdf53ffc971a8fbf6eabada47ab2d6335841be"
          },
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
            "id": "Qwen3.5-4B-MLX-8bit",
            "mirrors": [
              "https://huggingface.co/FiditeNemini/mlx-minions/resolve/{revision}/Qwen3.5-4B-MLX-8bit/{path}"
            ],
            "revision": "62bdf53ffc971a8fbf6eabada47ab2d6335841be"
          }
        ]
        """#
}
