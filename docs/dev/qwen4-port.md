# Qwen4 MoE port (D-132)

Qwen4-35B-A3B (`model_type: qwen4_moe`, 56B total, 3B active, 256 experts, vision tower) is the
`qwen4_exp` architecture of Qwen3.8-Flash-Next. mlx-swift-lm (pinned `a390d50`, and `main` on
6 Dec) has `qwen4_exp` text only; Python mlx-lm has it in open PRs #2140 (text: alias,
`indexed_attention` → `full_attention`, FP8 and per-expert checkpoints) and #2141 (image input).

## Text (done, in MinionsMLX)

- `ModelTypes.register()` maps `qwen4_moe` to `Qwen4ExpModel` through the public
  `LLMModelFactory.shared.typeRegistry`, before every load.
- `Qwen4MoeTextModel` (a `ForwardingLanguageModel` from `MLXScriptedLM`) adds
  `model.vision_tower` to the excluded checkpoint namespaces: the MLX conversion stores the
  tower under that prefix, which the Flash-Next port doesn't skip.
- `CompatTokenizerLoader` + `ChatTemplateCompat` (MinionsEngine): Qwen4's template uses `call`
  as a loop variable; swift-jinja lexes `call` as a keyword everywhere. The tokenizer is read
  from a shadow folder in `~/Library/Caches/MLX-Minions/templates/<hash>` (links + the fixed
  template); the model folder is never written.

## Image input (done, D-135: `Qwen4VL.swift`; checked with check-vision --compare-text)

Reference: mlx-lm PR #2141 head `9e1accb7` (`qwen4_exp/{vision,layers,model,processor}.py`).

1. **Processor:** reuse `Qwen3VLProcessor` (public in MLXVLM) if its output matches: patch 16,
   merge 2, mean/std 0.5, smart_resize min 65536 / max 16777216 pixels, `<|image_pad|>` id
   248056. The Python model patchifies (C, H, W) itself in merge-block order with the frame
   repeated over T = 2, which is the HF processor's flattened layout, so flattened patches can
   go straight into `patch_embed`.
2. **Vision tower** (~140 lines Python): Qwen3-VL-style blocks (LayerNorm, qkv with bias, 2-D
   rotary on rows/cols, gelu_approx MLP), learned `pos_embed` resampled bilinear with corners
   aligned, `PatchMerger` (LayerNorm, fc1, gelu, fc2 to the text width). No deepstack. Conv3d
   patch weights become a Linear (`reshape(out, -1)`; mlx-vlm layout is transposed first).
   Not quantized.
3. **Text side with MRoPE:** our own copy of `Qwen4Exp.swift` (MIT, Apple; record provenance in
   NOTES) as a VLM model: `MRoPE` (sections from `rope_parameters.mrope_section`, default
   [11, 11, 10], axes interleaved) in full attention q/k and in the QSA indexer (query and
   pooled block keys at the block's first-token position); text after images continues one past
   the largest position (`Positions.offset`).
4. **Positions state:** the first full-attention layer's cache gains an `ArraysCache(1)` holding
   the last `block - 1` position deltas (`image_positions`), so prefill chunks and later turns
   continue correctly. `_image_deltas` is HF's `get_rope_index`.
5. **Glue:** register `qwen4_moe` in `VLMModelFactory`'s type and processor registries; add
   `qwen4_moe` to `VisionCheck.isVisionCapable`; check with `minions-mlx check-vision
   --compare-text` and a UI screenshot → code task, against LM Studio's output on the same image.
