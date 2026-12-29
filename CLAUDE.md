# CLAUDE.md — Zakkoku (made from genmai-ime)

Zakkoku is made from Genmai (https://github.com/subdiox/genmai-ime): the live conversion, the typo correction, the
mixed Japanese / English input and the other parts marked "not in Genmai" or described in `AGENTS.md` are added.
What the user sees and what identifies the installation is "Zakkoku": the product name (`GenmaiConst.kProductPrefix`),
`Zakkoku.app` with the executable `ZakkokuIME`, the bundle id `io.github.kanatami.zakkoku.inputmethod.Japanese`, the
profile `~/Library/Application Support/Zakkoku`, the caches, the IMK connection name (`<bundle id>_Connection`, also in
`Tools/GenmaiIME.entitlements`; macOS 27 does not start an input method with another name on demand and sandboxed
applications cannot reach it), and the update check (`Kanatami/zakkoku`). It has no application icon. The names inside the code
are Genmai's and stay so that its changes can be merged: modules and types (`GenmaiClient`, …), SwiftPM products
(`GenmaiIME`, `genmai-cli`), `genmai.data`, the `GENMAI_*` environment variables, the model (`genmai-90M`). Below,
"Genmai" and "genmai" mean this code.

genmai is a Japanese input method for macOS and iOS: a conversion engine ported to Swift from Mozc
(https://github.com/google/mozc, 3.35.6354) plus optional on-device AI conversion with the genmai language model
(Core ML). Runtime, UI and data generation are all Swift; the C++ Mozc in `Vendor/mozc` is only the source of the
dictionary data and the reference ("oracle") for parity tests. User-facing overview: `README.md`. Per-file
porting state: `PORTING_STATUS.md`. Handover notes of this modified version (rules, where the user's data is, how to
take over the history of another input method; in Japanese): `AGENTS.md`.

Code, comments and docs are in English.

## Reference

- `Vendor/mozc` — git submodule, google/mozc pinned at **0136c35 (3.35.6354)**. Port from this exact revision.
- **Data sets are built natively**: `Tools/build_data.sh [--oss|--mock] [--verify]` runs `genmai-datagen` (Swift
  ports of every upstream data generator, `Sources/GenmaiDataGen`) and writes `Data/genmai.data` /
  `Data/mock_genmai.data` (git-ignored), byte-identical to the upstream Bazel outputs. The zip code CSVs and the
  usage dictionary are downloaded (pinned, sha256-checked) into `Data/external/` (git-ignored).
- **Bundled data set: `Data/genmai_optimized.data`** (not in Mozc), the set the IME and the iOS app bundle
  (`Tools/make_ime_bundle.sh`, `Tools/make_ios_project.sh`, release workflow): the extended set's sources, optimized
  for conversion accuracy, built outside this repository and published on the Hugging Face dataset
  [subdiox/genmai-dictionary](https://huggingface.co/datasets/subdiox/genmai-dictionary) (release tags vX.Y.Z,
  `NOTICE.html` = Mozc's + SudachiDict's notices). `Tools/fetch_dictionary.sh` downloads it at the tag and SHA-256
  pinned in the script (a new dictionary: upload, tag, update both); the bundle scripts call it.
  `DATA_SET=<file> Tools/make_ime_bundle.sh` bundles another set (e.g. the extended one or Mozc's) to compare.
  Its source text is not kept: `genmai-datagen dump-dictionary --data FILE.data --output-dir DIR [--connection]`
  writes any data set's system and suffix dictionaries in Mozc's dictionary format (and the connection matrix),
  with the costs the engine uses (the codec stores some costs without their low 8 bits), e.g. for the training side.
  `genmai-datagen build-dictionary --base BASE.data --dictionary FILE[,FILE...] [--suffix FILE] --output FILE.data`
  goes back: BASE.data with its system (and suffix) dictionary rebuilt from the edited text; every other section
  (connection matrix, POS data, rewriter data) is the base's, so the text uses its ids. A dump rebuilt on its base
  is byte-identical to it (`DictionaryText`, `DictionaryTextTests`). A new dictionary release: dump, edit,
  build-dictionary on the current set, then upload and pin it (`Tools/fetch_dictionary.sh`).
- **Extended data set (not in Mozc)**: `Tools/build_data.sh --extended` also writes `Data/genmai_extended.data`
  (formerly the bundled set): the OSS set + an extra dictionary
  (`genmai-datagen extra-dictionary`, `GenExtraDictionary.swift`; ~67k proper nouns the OSS dictionary lacks:
  municipality / town names of KEN_ALL.CSV, SudachiDict 20261015 small_lex + core_lex proper nouns (person names
  from small_lex only; core's ~180k mostly rare names flood common readings), no addresses (prefecture / city +
  more), Mozc proper noun ids, cost = the OSS dictionary's 90th percentile for the id). `Data/genmai.data` stays
  Mozc's (parity tests). SudachiDict is Apache 2.0: `Tools/assets/credits_extended.html` is added to the bundled
  credits. Foundation's NFKC leaves half-width voiced kana decomposed (ﾍﾞ → ヘ + U+3099): NFC after it.
- `Tools/build_oracle.sh` builds the reference C++ tools (converter_main, immutable_converter_main) and the Bazel
  data sets with bazelisk (`Tools/bin/`, git-ignored). Only needed to regenerate parity fixtures.
- `Tools/oracle.sh [flags] < commands` runs the C++ converter_main (`s <reading>` = start conversion,
  `p <reading>` = prediction, `suggest`, `commit`, `resize`, ...; see `converter/converter_main.cc`). Its output
  (segments, candidates with cost / scost / wcost / lid / rid / attributes / segbdd) is the parity target: the
  Swift CLI `genmai-engine` must print the same text for the same commands.

## Package layout

The upstream engine directories reference each other (converter ↔ prediction / rewriter / engine, data_manager →
converter headers, dictionary → request), so they share one module with a subfolder per upstream directory.
Layers: GenmaiProtocol / GenmaiBase / GenmaiStorage → GenmaiCore → GenmaiSession → app.

| Swift module (folder) | upstream source | notes |
|---|---|---|
| GenmaiProtocol | protocol/*.proto, data_manager/dataset.proto, prediction/user_history_predictor.proto | generated by protoc-gen-swift (see its README.md), then renamed (`Genmai_Commands_*`, package `genmai.*`); do not edit by hand |
| GenmaiBase | base/ | platform code (win32, android, process spawning) replaced by Foundation |
| GenmaiStorage | storage/ | |
| GenmaiCore/DataManager | data_manager/ | reads `Data/genmai.data` (memory-mapped; the data format and its magic number are upstream's) |
| GenmaiCore/Config, Request, Composer, Transliteration, Dictionary, Converter, Rewriter (all 31), Prediction, Engine | same names | |
| GenmaiSession | session/, usage_stats/ | |
| genmai-engine | converter_main | CLI printing the oracle's format, for parity |
| GenmaiClient, GenmaiRenderer, GenmaiGUI, GenmaiMac, GenmaiIME, GenmaiApp, GenmaiUninstaller | client/, renderer/, gui/, mac/ | InputMethodKit app; SwiftUI UI |
| GenmaiAI, genmai-cli | — | the genmai model on Core ML; independent of GenmaiCore |
| GenmaiIOS | ios/ios_engine | iOS keyboard logic (`IosEngine`, `KeyboardController`); builds and is tested on macOS |
| GenmaiIOSKeyboard, GenmaiIOSApp | — | iOS-only UI of the keyboard extension and the app; `iOS/` holds the XcodeGen project |
| GenmaiClient/AIConversion, GenmaiAIClient | — | the IME's AI conversion hook and its genmai augmenter |

Naming: every module and type is "Genmai" (the user-visible name is "Zakkoku", see the top). Upstream names remain where they identify upstream
things: `Vendor/mozc` paths, Bazel targets and output names, the data set magic number, and `// Port of
mozc/src/...` provenance comments.

## Porting rules

1. **Faithful port, not a rewrite.** Same algorithms, constants, thresholds, iteration order and tie-breaking as
   the C++ code, so outputs match the oracle bit for bit. One Swift file per C++ .cc/.h pair, same base name in
   UpperCamelCase (`immutable_converter.cc` → `ImmutableConverter.swift`), starting with
   `// Port of mozc/src/converter/immutable_converter.{h,cc} (3.35.6354).` Keep upstream comments that explain
   behavior. C++ `CamelCase` methods → Swift `lowerCamelCase`; enums and constants keep their meaning.
2. **Strings and byte offsets.** The C++ uses UTF-8 `std::string` and many algorithms index by **byte** (lattice
   positions, key lengths, `substr`). Use Swift `String` for values but compute positions with `.utf8` counts and
   slice via UTF-8 (helpers in GenmaiBase). Never replace a byte offset with a Character count. Binary data
   (dictionary, connection matrix, LOUDS, serialized arrays) is read through `Span<UInt8>` of a memory-mapped
   `Data` (`data.span`; `loadLittleEndian(_:at:)` etc. in GenmaiBase/ByteSpan.swift); no copies of big sections.
8. **Safe Swift only.** No unsafe APIs (`Unsafe*Pointer`, `withUnsafe*`, `unsafeBitCast`, `nonisolated(unsafe)`,
   `@unchecked Sendable`, `assumingMemoryBound`) where a safe alternative exists: `Span` / `RawSpan` /
   `MutableSpan`, `Mutex`, Sendable value types. No force unwrapping (`!`, `try!`, `as!`, implicitly unwrapped
   optionals). Swift `Regex`, not `NSRegularExpression`. Prefer the latest Swift / Apple APIs. Where an unsafe API
   is unavoidable (C APIs such as mmap or Authorization Services), keep it to one small wrapper with a comment.
3. **absl / std replacements.** `absl::flat_hash_map` → `Dictionary` only where iteration order does not affect
   output; `std::sort` is not stable — where ties matter, match what the C++ produces. `absl::Status(Or)` →
   `throws`. Fingerprint / hash functions must be bit-exact (user history keys are persisted).
4. **Swift 6, strict concurrency, macOS 15+.** No `DispatchQueue`; use `async/await`, actors or `Mutex`. Locks are
   **`Mutex` only** (`import Synchronization`, preferably `Mutex<State>`); no `NSLock` / `NSRecursiveLock` /
   `OSAllocatedUnfairLock`, no `_unsafeLock`. `Mutex` is not recursive. **No thread-blocking waits**
   (`NSCondition`, semaphores, sleep-polling): a C++ `Wait()` becomes `async` and awaits the background work
   (GenmaiBase `TaskManager`, an actor on its own executor); synchronous paths such as
   `SessionHandler.evalCommand` never wait. `ExistentialAny` is enabled. C++ interfaces become protocols; mocks become test doubles.
   **Pitfall:** if a protocol requirement has a default in an extension and a base class does not implement it, a
   subclass's method is not called through `any Protocol`. In callback hierarchies the base class implements every
   requirement and subclasses `override`.
5. **Tests.** Swift Testing. Port the C++ `*_test.cc` of every ported file (same names in lowerCamelCase). Test
   data lives in `Vendor/mozc/src/data/test/...`; locate the repository root from `#filePath`. Tests that need
   `Data/genmai.data` or the AI model skip with a clear message when it is missing.
6. **Parity tests** (converter and above): oracle outputs are stored under `Tests/Fixtures/oracle/` so tests run
   without Bazel.
7. Parallel work: give each worker its own folders and its own build directory (`--build-path .build-<name>`).

## AI conversion (GenmaiAI)

Genmai downloads a single dictionary-aware model from `subdiox/genmai-90M`. The `zenzlc-dict1` prompt includes
proper nouns from the dictionary. `GenmaiConstraint` intersects the byte-level vocabulary and the spelling lattice
for each chunk, including draft verification. The exact pass applies the self-LM scores from config.json.

- `GenmaiTokenizer` (byte-level BPE from tokenizer.json, ids identical to the HF GPT2Tokenizer; fixtures in
  `Tests/Fixtures/genmai/`), `GenmaiPrompt` (format `zenzlc`: left context first, up to 500 characters, then the
  katakana reading; lengths in **Unicode scalars**), `GenmaiCoreMLModel` (the decoder, below), the shared beam
  search (GenmaiSearch.swift: `genBatch` / `extend` / `convert` / `split` at 40-character chunks,
  `score`), `GenmaiConverter` (actor owning the model; `workLock` serializes and measures the work of all
  converters), `GenmaiIncrementalConverter` (converts finished chunks while typing).
- The model is downloaded separately. `GenmaiModelRelease.latest(repository:)`
  (GenmaiClient/AIConversion) asks the Hugging Face API for the repository's tags (`/api/models/<repository>/refs`),
  takes the vX.Y.Z tags newest first and returns the first whose config.json this IME can run (`isCompatible`: gpt2,
  `genmai_prompt_format` zenzlc-dict1) and that has config.json, tokenizer.json and `model-coreml.zip`, with
  their sizes and checksums from `/api/models/.../tree/<tag>` (LFS sha256 for the archive, git blob sha1 for the
  small files). **Nothing about a release is hard-coded**: publishing a new tag is enough, unless it needs decoder
  changes (then give it another prompt format / model type, or another archive name for a Core ML format older IMEs
  cannot run, so they skip it). `AIModelInstaller.install(release)` downloads the files (kept in
  `~/Library/Caches/Zakkoku/download/<repo>@<tag>` until the install succeeds), verifies the checksums and the config,
  extracts the archive (`ZipArchive`: central directory + stored / deflated entries inflated with the Compression
  framework; Foundation has no zip API and iOS cannot run `ditto`), checks the format in `genmai_coreml.json`, compiles each package (`MLModel.compileModel`),
  replaces config.json / tokenizer.json / `genmai*.mlmodelc` / `genmai_coreml.json` / `genmai_model.json` (installed
  repository and release) one at a time (other files are left alone) and then loads the installed functions once on
  the Neural Engine (phase `preparing`): the first ANE load compiles the model (~20 s for genmai-310M) and the system
  caches that **per path** (another process loads it in 0.3 s; a copied or moved model compiles again), so it must
  happen at the final path. The default directory is `~/Library/Application Support/Zakkoku/models/genmai-90M`.
  Install via the AI tab, welcome window or `genmai-cli install [--tag vX.Y.Z]`. Tests respect `GENMAI_MODEL_DIR`.
- **New model release:** convert the fp32 checkpoint with `Tools/coreml/genmai_coreml.py` (below; it writes
  `model-coreml.zip`), check it (`genmai-cli eval --model <out dir>`, `GENMAI_MODEL_DIR=<out dir> swift test --filter
  GenmaiAITests`), upload `model-coreml.zip` next to config.json, tokenizer.json and model.safetensors, and tag.
- `genmai-cli`: `install`, `convert`, `eval [--incremental] [--every-key] [--draft] [--no-kv-reuse]` (per-item latency
  and the process footprint), `compare`, `session-eval` (below); `--model DIR` and `--units ane|cpu|gpu|all` pick the
  model and Core ML's compute units. `propose`: see "Dictionary in the AI conversion".

### Core ML decoder (Neural Engine)

`GenmaiCoreMLModel` does the model calls in `genBatch` and `logProbs`; `gen` /
`extend` / `convert` / `score`, the drafts (`GenmaiDraftStore`: verification `accept`, only single-context searches
store a draft), max_new, truncation and the result lists (`GenmaiSearch`) are shared code. Compared with the MLX
decoder it replaced (genmai-90M, M4 Pro): top-1 identical 101/101 daily, 199/200 AJIMEE, 27/28 hard (n-best lists
64–82 % identical: fp16).

- Model directory: `genmai.mlpackage` (or compiled `genmai.mlmodelc`; `genmai_0` / `genmai_1` with chunks),
  `genmai_coreml.json` (format `genmai-coreml-1`; static shapes: prompt slots P, output steps S, rows B, prefill chunk
  C; optional `chunks`), tokenizer.json, config.json. A multifunction package, functions `prefill` (C prompt tokens at
  a slot offset; log-probs after each) and `decode` (B rows, one token each), sharing one `MLState`: prompt KV (P
  slots, the last prompt; a new prompt prefills from its first differing token) and output KV (S × B slots, row r's
  step-t token at t·B + r; rows attend to their ancestors through a mask, so beam reordering copies nothing). The
  decode step writes its output slots by a blend (`state * keep + onehot @ k`): a dynamic slice update of a state runs
  on the CPU and splits the ANE graph (6.8 vs 3.3 ms per step). Every function must use every state (prefill reads
  the output states × 0), or conversion fails. Drafts are prefilled after the prompt; the accepted tokens' KV stays in
  the prompt slots. `logProbs` (scoring a given output) prefills the prompt + the text and reads the rows.
- **Chunks:** a package with the weights of more than ~12 layers of genmai-310M (≥ ~200 MB) fails to load on the
  Neural Engine, with a misleading error ("`functionName` must be nil unless the model type is ML Program"; the same
  package loads on the CPU). Not the number or size of states (merged K/V states, smaller P / S: same failure), and
  splitting the functions inside one package does not help. genmai-310M is therefore split into `chunks` = 2
  packages `genmai_0` / `genmai_1` (layers 0–11 / 12–23), each with `prefill` / `decode` for its layers and its own
  state; chunk 0 takes the tokens, chunk 1 the `hidden` output (fp16), the last returns the log-probs.
- **fp16 range:** genmai-310M's residual stream reaches ~81k and one head of layer 1 has attention logits up to
  ~500k (an attention sink), beyond fp16 (65504): NaN. The converter reparametrizes exactly: `--residual-scale 0.25`
  (embeddings and attention / MLP output projections × 0.25, layer norm eps × 1/16; layer norms are scale-invariant,
  the head keeps the unscaled embeddings) and `--score-scale 256` (logits computed / 256 via the query weights, row
  max subtracted, × 256 before the softmax). **Layer norms** divide their input by its maximum magnitude first
  (`LayerNorm` in the converter; eps / max²): an attention sink puts ~5000 (genmai-90M) / ~20k (genmai-310M, scaled)
  at the first token, and macOS 26's Core ML computes a `layer_norm` op's variance in fp16 (the square overflows:
  garbage on the CPU and the ANE; macOS 27 was fine). Models v1.0.0 have the plain op.
- The B rows hold one search, so `genBatch` searches its contexts one after another. `extend` passes a
  `GenmaiSearchBound` (hypothesis texts / scores, beams): a search stops once all its rows are below the `beams`-th best
  distinct text found so far, which does not change the result (log-probs only decrease). Drafts with several contexts
  are verified for all first (the accepted prefix is the minimum), then the searches run.
- The packages are made by `Tools/coreml/genmai_coreml.py <HF dir> <out dir> [--chunks N] [--residual-scale R]
  [--score-scale C]` (coremltools 9, torch GPT-2 with per-layer `(H, slots, D)` fp16 states, int8 per-channel linear
  weights, iOS 18 target; pinned versions in `Tools/coreml/requirements.txt`); genmai-90M without options,
  genmai-310M with `--chunks 2 --residual-scale 0.25 --score-scale 256`; it also writes `model-coreml.zip`
  (`genmai_coreml.json` + the packages). P = 256, S = 64, B = 5, C = 32. genmai-90M: 82 MB archive, decode 4 ms per
  step on the ANE, footprint 46–90 MB, first load compiles for the ANE (~18 s, cached by the system). genmai-310M:
  283 MB archive, footprint 80–140 MB, first load ~22 s; plain conversion daily median 113 ms; conversion key with
  every-key speculation + drafts (`eval --incremental --every-key --draft`) median 30 / 39 ms, p90 102 / 156 ms
  (daily / AJIMEE; the MLX decoder: 19 / 21, 51 / 90 ms); `eval` top-1 daily 94.1 / AJIMEE 93.0 / hard 78.6 %. The same
  package gave garbage on `.cpuAndGPU` (unexplained); ANE and CPU are correct.
- Tests: `GenmaiSearchTests` (shared helpers), `GenmaiConverterTests` / `GenmaiCoreMLModelTests` (need a Core ML
  model in `$GENMAI_MODEL_DIR` or the IME's model directory).

### AI conversion in the IME

Optional and **off by default**; off, the IME converts exactly like the engine alone (all parity fixtures
unchanged; the hook only forwards). GenmaiCore and GenmaiSession contain no AI code.

- **Hook points (GenmaiClient/AIConversion):** `SessionHandlerBackend(aiHook:)` wraps the engine in
  `AugmentedEngine`, whose converter is `AugmentingConverter`: it forwards `ConverterInterface` and calls
  `AIConversionHook.augmentConversion` after `startConversion`, `augmentSuggestion` after `startPrediction` /
  `startPredictionWithPreviousSuggestion`, and reports commits from `finishConversion`. `evalCommand` calls
  `willEvaluate` / `didEvaluate` around `SessionHandler.evalCommand` (active session, left context, background
  conversion of the composition).
- **The conversion key never blocks.** `augmentConversion` only uses a result that is already there
  (`ConversionAugmenter.readyResult`). A result still in flight is awaited *before* the key is evaluated:
  `AIConversionHook.conversionWait(for:)` waits for the current result with a five-second stall guard.
  The evaluation CLI can override this for diagnostics. `GenmaiInputController.aiConversionGate` queues
  keys until completion and sends them in order. Other converter requests first flush the queue.
  In-process clients use `hook.sendKey(_:via:)`.
- **Background conversion (`GenmaiAugmenter`)** runs the full conversion once per composition.
  With dictionary support and a sentence verification model, chunk decoding runs only on fallback.
  Other models pre-convert finished chunks while typing. Suggestions and SPACE share the same task and result. A new
  composition cancels superseded work. A dictionary that arrives or changes meanwhile (startup, a word learned from
  a correction) starts the conversion in flight again, and whoever waits for it gets the new result
  (`State.successor`; not in Genmai 1.3.0, where that conversion was lost). The only delayed second step (not in Genmai) is the search for a typing error
  after a pause of `typo_delay_ms` (default 50; below, "Typing errors").
  Results are cached (8). The reading is the preedit without pending romaji letters (full-width in the default
  preedit form: かいｓ → かい); a pending ｎ counts as ん, like the engine's conversion query.
- **Decoding speed-ups (`GenmaiCoreMLModel`):** *prompt KV reuse* — the KV of the last prompt stays in the prompt
  slots and a new prompt prefills from its first differing token, so only the new kana are prefilled.
  Sentence verification can use spare slots in the same tree to predict the next correction from a previous
  reading. The new prompt is evaluated in full. A second call is skipped only if the independently computed
  correction matches that branch token for token and uses the same tree width. Beam fallback can reuse the
  first log-probability row for an identical prompt on the same tree. Neither cache publishes a suggestion.
  The separate decoder draft-and-verify option is available for experiments only.
  `warmup` runs one conversion at load time.
- **Memory:** the model's packages are memory-mapped by Core ML; the IME's footprint grows by about 90 MB (small) /
  150 MB (medium) at most while converting. Turning AI conversion off releases the converter.
- **Readings and forms:** the model gets the conversion key in the *preedit* character form ("？", "（", as in its
  training data); its output gets the *conversion* character form (`CharacterFormManager`).
- **Merging (`AIConversionMerger`, `AIConversionAligner`):** if the AI top-1 differs from the engine's top, the AI
  text is aligned with the engine's segments by reading (kana and symbols are anchors; kanji / digit / Latin runs
  read 1–8 characters each), cut at the segment boundaries (preferring the engine's segments, pieces that are
  engine candidates, early kana); segments whose boundary falls inside a kanji run are merged with
  `resizeSegments` (the boundary is not learned). Each AI piece goes to the top of its segment (description "AI",
  POS ids from an engine candidate with the same functional suffix, RERANKED so that committing it is learned like a
  user choice); the AI alternatives follow. The AI top wins over learned tops (user segment history; the learned
  value stays right below it); only a piece the user replaced after an AI conversion (`rejected`) keeps the
  engine's top. **User dictionary words win over the AI:** an AI piece that does not contain one of the user
  dictionary candidates of its segments is not used; those segments keep Mozc's result with the user's word on top
  (`keptUserWords` in the debug log).
- **AI result in the suggestion window:** `augmentSuggestion` computes what the conversion key would show (an
  engine conversion of a copy of the segments + the same merge) and puts it first, so the first suggestion equals
  the conversion result. While the model works, controllers update the preedit immediately and
  withhold the provisional suggestion list. On completion, MOVE_CURSOR refreshes only the list for
  the unchanged composition. A failure reveals the original dictionary suggestions.
- **Candidate window stability:** size and position change in one `setFrame`; `CandidatePlacement.keepSide` keeps
  the window above the preedit for the rest of a composition once it went there; unchanged lists are not redrawn.
- **Suggestions kept by the conversion key (setting `suggestions_in_conversion`, default on, no UI; not in
  Mozc):** in Mozc the conversion key gives the candidates with the reading typed and the suggestions (which
  complete it: 梅林 for うめ) are reached with TAB only. Here the suggestion window of the composition is
  remembered (`noteShownSuggestions`, at most 8 rows, none for a part of the composition) and
  `addShownSuggestions` puts its rows after the first candidate of the conversion, in the order shown, before the
  other candidates (a row the conversion has anyway moves there). Only for a conversion of one segment. The first
  candidate stays what the conversion key gives. A suggestion that completes the composition keeps its own
  reading: Mozc learns it with that reading, and it does not count as a replacement of the AI text
  (`willFinishConversion`) or as a correction (`learnChoices`).
- **Typing errors (setting `typo_correction`, default on, no UI; not in Mozc — Mozc's own typing correction needs
  a supplemental model that is not open):** a composition with one mistyped key (つｋって, しりょをつくる, いきまう。)
  is converted as the reading the user most likely meant, in the first row of the suggestion window and in the
  live conversion. The conversion key converts what was typed.
  - *The dictionary's say (`AITypoCorrector`):* the reading is turned back into keys with the romaji table
    (`AIRomajiTable`, the other spellings of a kana — si / shi — are tried too), every reading one key away is made
    (a key removed, a key added, the key next to it, two keys swapped; a reading with a letter left over only if
    the reading typed has more of them) and priced with the cheapest path through Mozc's lattice
    (`AIDictionaryScorer`'s words and connection costs, the user's words included). The lattice of the reading
    typed is searched once (costs to and from every position); a candidate costs only the words that touch the kana
    that changed (`Search.cost(of:)`, exact; a word that starts before the change is looked up only where a word
    can go on, `hasLongerKey`). `gain` = cost typed − cost candidate. Readings up to 40 kana.
  - *The model's say (`GenmaiAugmenter`, after the typing pause `typo_delay_ms`):* the best
    candidate with gain ≥ 4000 (and the next one within 2000 of it) is converted, and it is taken if
    gain / 500 + `rating`(its conversion) − `rating`(the conversion of the reading typed) ≥ 16.
    `GenmaiConverter.rating` is the conversion score plus the model's score of the text as language, as `rerank`
    weighs it; the language score is what tells an error (median +10.6 for a right correction; the conversion score
    alone +0.8, and with it alone the same thresholds correct 174 instead of 245 of 400).
  - *Only after an error that is followed by at least one kana (`minTail` 1):* the end of a composition being typed
    is an unfinished word, which a "correction" would complete (おんがくをうつく → おんがくをつく). So an error in the
    last kana is corrected when the next kana is typed, and not at all if Enter follows it. Letters still being
    typed at the end are not part of the reading.
  - *A correction taken holds (`GenmaiAugmenter.State.corrections`):* a composition that begins with the kana typed
    up to the error is converted as the corrected beginning and what follows, without the pause, so the
    text does not go back to the conversion of the error at each keystroke; the next error is searched after it.
    It ends when the user deletes into it. `readyResult` stays the conversion of the reading typed;
    `correction(reading:context:maxResults:)` gives the other one.
  - *In the hook:* `suggestCorrection` converts the corrected reading with Mozc, merges the AI result as usual and
    promotes the text (marked no-learning: Mozc would learn it with the reading of the error); nothing is learned
    from committing it (`shown` is cleared). ESC shows the kana as typed, like any live conversion.
  - *Measured (`genmai-cli typo-eval`, sets made by `Tools/make_typos.py`: one error per reading, 30% a key
    missing, 30% the key next to it, 20% swapped, 20% doubled; thresholds chosen on these sets):* 400 readings
    with an error (Wikipedia fragments, 14 kana on average): the reading meant is the dictionary's first candidate
    for 312 and among the first three for 352; with the rule above 245 are corrected to the reading meant, 32 to
    another reading, and none of 1000 readings typed correctly (400 fragments, AJIMEE 200, HardBench 400) or of
    their 2113 beginnings (every length from 3 kana, 150 items of two sets) is changed. Without `minTail` 69 of the
    2113 beginnings were changed at the threshold 12. The model's own first text reads as the reading meant for
    only 28 of the 400 (that was the first idea: offer what the reading check drops).
  - *Typed in real time (`genmai-cli live-eval`, 120 ms per kana, Enter right after the last kana, the first 100
    items of each set, Genmai 1.3.0's conversion):* readings with an error: 53 right (0 of 100 without the
    correction; the fragments are short, so many errors are in the last kana, and a letter left at the end is not
    part of the reading), Enter waits median 226 / p90 338 ms (126 / 164 without). Readings typed correctly: 88
    right with and without the correction, Enter waits median 163 / p90 209 ms (92 / 135 without: the pause
    `typo_delay_ms` and the search, 8 + 26 ms for 14 kana and 37 + 100 ms for 35, `typo-eval --profile`).
    `--no-typo-correction` switches it off.
  - *Not done:* an error in the last kana before Enter; two errors next to each other; kana input. (AJIMEE and
    HardBench typed in real time with the correction on: under "Live conversion".)
- **Reading check (`AIReadingChecker`):** before merging (conversion and suggestion), AI candidates that cannot be
  read as the conversion key are dropped; the order is kept and if none passes the first stays. Lenient by design
  (one possible reading suffices; an exact reverse-conversion check lost correct answers): both sides are folded
  (NFKC, katakana → hiragana, voicing marks removed, small kana enlarged, ー / 〜 removed) and a DP reads the text
  with system dictionary words (reverse lookup on a second `SystemDictionary` built with the reverse lookup index in
  the background when AI is enabled, from `Engine.getDataManager()`), their one-character entries for single kanji,
  kana / symbols as themselves, wildcards for digit / Latin runs (+ one counter kanji) and kanji without entries, and
  one か / の / つ between two kanji. ~0.2 ms per candidate (release), results cached. Setting `reading_check`
  (default on, no UI); `session-eval --no-reading-check` compares; the debug log notes `unreadable=[...]`.
- **Live conversion (setting `live_conversion`, default off; not in Mozc):** while typing, the composition shows
  what the conversion key would give now instead of the kana. `AIConversionHook.liveConversionText(for:)` returns
  the text (the AI result merged into Mozc's conversion, as in the suggestion window; until the result of the last
  keystrokes arrives, the last result followed by the kana typed since) and `GenmaiInputController` sets it as the
  marked text; a result that arrives later updates it like the suggestion refresh. Enter commits the text shown:
  SUBMIT_CANDIDATE when it is a suggestion candidate (Mozc learns it and the commit can be undone), otherwise the
  text is inserted and the composition reverted (`noteLiveCommit` keeps it as left context). Before Enter is
  evaluated the result in flight is awaited (`liveCommitWait`, `live_commit_wait_ms`, default 600: AJIMEE's 200
  sentences typed at 120 ms per kana on an M2 Pro, Enter right after the last kana, had the conversion of the whole
  sentence within 100 ms for 129, 200 ms for 164, 400 ms for 191 and 600 ms for 198). The search for a typing
  error that follows the conversion is awaited as well. Typed at 120 ms per
  kana on an M2 Pro with Genmai 1.3.0's conversion, Enter right after the last kana: 305 of HardBench's 400 readings
  right (wait: median 135, p90 179 ms) and 192 of AJIMEE's 200 sentences (median 153, p90 276, max 565 ms); 192
  as well when Enter follows 0.7 s later. (With 1.2.3's fast conversion followed by an exact one: 305, 191 and 192,
  the conversion on screen 33-53 instead of 56-76 ms after a key at the median.) `live_commit_wait_ms` 0 switches the wait off. ESC shows the
  kana again (a second ESC cancels), SPACE converts as usual, `commitComposition` (input source switched, focus
  lost) commits the text shown. Nothing changes in a password field (the session commits without converting).
  Evaluation: `genmai-cli live-eval [--typing-ms N[,N]] [--enter-delay-ms N[,N]] [--commit-wait-ms N]
  [--typo-delay-ms N] [--limit N] [--errors] [--out-dir D] <set.json>...` types in real time and
  reports how often the conversion of the whole reading was shown before the next key, how often text shown before
  was rewritten, and what Enter commits right after the last kana and later.
- **Romaji typed with another input source (not in Mozc):** the reconversion command (Ctrl+Shift+R in the
  default key map, the kana key twice, the menu) with nothing selected takes the romaji that ends at the cursor
  (letters, digits and - , . ! ? back to the last other character; kyouhaiitenki typed with the ABC layout) and
  sends it to the converter as keys in the hiragana mode (`GenmaiInputController.retypeRomaji`): the composition
  replaces it (`replacementRange`), the text before it is the left context, live conversion shows it converted.
  Selected text that is only romaji and spaces is typed again the same way, without the spaces (Mozc converts a
  selection back to its reading, which for romaji is itself). ESC on such a composition puts the text back as it
  was. Without romaji before the cursor the command is Mozc's (undo of the last commit; a selection with other
  text is converted back). It needs an application that tells the text before the cursor
  (`attributedSubstring(from:)`); elsewhere select the romaji first.
- **Switching the input source on macOS 27 (`Tools/input-source/`, local use):** `use-zakkoku.sh` makes ABC and
  Zakkoku's hiragana mode the enabled input sources, `use-google.sh` ABC and Google Japanese Input's. macOS 27
  accepts the activation of a third-party input mode neither from System Settings nor from the API: the scripts
  write `AppleEnabledThirdPartyInputSources` and make the system read it again by enabling and disabling the US
  layout (`tisreg.swift`, built on first use). `tisreg register <Zakkoku.app>` registers a newly installed app.
- **Taking over what another input method learned (`UserHistoryImport`, not in Mozc):** `genmai-cli
  import-history [--mozc-profile DIR]... [--tsv FILE]... [--profile DIR] [--dry-run]` adds entries to the user
  history (`.history.db`, the prediction shown while typing) that it does not have; its own entries stay as they
  are, running it again adds nothing. `--mozc-profile` reads the `.history.db` of a Mozc-based input method of the
  same user on the same Mac (Google Japanese Input, `~/Library/Application Support/Google/JapaneseInput`: its key
  file is protected with the Mac's serial number and the uid, like Genmai's). `--tsv` reads reading/text pairs,
  optionally with the text typed before the word; `Tools/export_apple_ime_learning.py` writes them from what
  macOS's Japanese input method learned (`~/Library/Dictionaries/JapaneseInputMethod`, SQLite with UTF-16LE
  blobs). A word typed after a text becomes a connection (`next_entry_fps`) of every entry with that text (Apple
  stores no reading of the first word: without an entry with its text there is no connection), added as the
  oldest one and only while the entry has fewer than 6. GenmaiIME must not be running (it writes the history it
  has in memory; macOS starts it again with the next key). Not taken over: Mozc's `segment.db` / `boundary.db`,
  and nothing goes to `AIChoiceMemory`. Registered words: `Tools/export_macos_words.py` (macOS's
  `TextReplacements.db`; the defaults key `NSUserDictionaryReplacementItems` can lack most of them) and `genmai-cli
  import-words` (any text format of the dictionary tool, words already registered are left out). The part of
  speech matters because user dictionary words win over the AI. 15 words registered in macOS (abbreviations with
  1-5 kana, names) and 548 sentences, most with one of these readings in them: all as 名詞 473 → 425 right; with
  短縮よみ but for readings of four kana or more that are a real reading of the text, no sentence changed. Readings
  of one kana are not exported: as 短縮よみ live conversion turns a particle typed alone into the word, and a
  サジェストのみ word was shown nowhere for readings of one or two kana. The step by step procedure is in `AGENTS.md`.
- **Learning from corrections (`AIChoiceMemory`, setting `learn_choices`, default on; not in Mozc):** Mozc learns
  the candidate the user chose, but the AI text goes above Mozc's learned top, and a corrected word came back in
  the next sentence. A commit is compared with the conversion the composition showed (after the conversion key or
  as live conversion; not a text that was only the first row of the suggestion window): every segment that differs
  is a correction, remembered as a word without the kana both texts share (きかんの: 期間の → 機関の is きかん:
  期間 → 機関). The memory holds one bias per (reading, surface) in the unit of the model's scores; a correction
  moves the two biases apart by what the chosen text lacked in the model's scores plus `Tuning.slack`. For every
  AI result the top text with a remembered surface put in is scored by the model as well and the best of score +
  bias wins (`AIChoiceAdvice.apply`, `GenmaiAugmenter.scores`): the user's word is used where the model is not
  surer of its own than it was when the user corrected it, and the model's word stays where the context is clear.
  The weights of the model are not changed. Stored in `<profile>/ai_choices.json` (words only; at most 4,000
  entries, biases halve every 180 days without use), nothing is learned in incognito mode or with history learning
  off, the conversion history's "clear" empties it, undoing a commit (Ctrl+Backspace) takes its corrections back
  and deleting a candidate from the history (Ctrl+Delete) forgets its words. Several words committed as kana at
  once (ESC and Enter in live conversion) are not learned. Evaluation: `genmai-cli learn-eval [--mode
  none|score|hints|both|rule] [--passes N] [--teach all|even] [--noise PERCENT] [--carry] [--measure-only SET]...
  [--slack X] [--max-bias X] [--max-step X] <set.json>...` simulates a user who corrects every wrong conversion and
  measures the following passes. Results (genmai-90M 1.2.0, M2 Pro, extended data):

  | correct items | before | after one pass of corrections | after two |
  |---|---|---|---|
  | HardBench (400), all corrected: score, slack 1 | 305 | 358 | 370 |
  | … replacing the word wherever it occurs (`rule`) | 305 | 262 | |
  | … hints in the prompt only (`hints`) / hints and scores, slack 2 (`both`) | 305 | 302 / 308 | |
  | … 10 % mistaken corrections in the first pass: score, slack 1 / rule | 305 | 333 / 226 | 368 / 240 |
  | HardBench, even items corrected: score, slack 1, max bias 8: even / odd (200 each) | 157 / 148 | 182 / 145 | |
  | … rule: even / odd | 157 / 148 | 156 / 132 | |
  | AJIMEE (200) after correcting HardBench: score, slack 1 / rule | 192 | 192 / 183 | |

  Corrections do not help words that were not corrected (odd items); the scores keep the damage there small.
  HardBench is mostly homophones whose answer depends on the context, the hardest case for such a memory.
  Running text (phrases of KWDLC / Wikipedia documents in order, the text before as left context): 500 phrases of
  87 documents corrected, 432 → 477 right afterwards (`rule` 459); 400 phrases of 73 other documents 351 → 343
  (`rule` 333). All 8 phrases lost there are the spelling of the same word the other author corrected to (一つ →
  ひとつ, 全て → すべて, 行って → 行なって), no other word.

  The prompt's hint slot (`choice_hints`, default off) fixes nothing by itself (the 90M model does not follow it)
  and lowers the result when combined; replacing the word wherever it occurs (`rule`) breaks sentences the
  correction was not made in.
- **Left context:** The IME uses the last 64 characters of surrounding and committed text combined. The current
  composition stays intact. Context resets on
  activation, RESET_CONTEXT or an empty preceding text. The model tends to copy the context: a wrong conversion
  committed earlier in the same field can be repeated.
  *Is 64 enough?* 722 phrases of Wikipedia / KWDLC documents with more than 64 characters before them (median 92,
  the texts as published), right conversions with the last 500 / 200 / 64 / 0 characters: 636 / 637 / 634 / 603.
  500 against 64: 4 phrases gained, 2 lost. 105 phrases with a misleading word before them: 61 / 61 / 61 / 65. The
  model works 14.7 ms per key with 500 and 11.7 with 64 (M2 Pro, 1.2.3's conversion).
- **genmai-310M instead of 90M (2026-12-26, v1.0.1, same code and dictionary settings):** right conversions
  310M / 90M: HardBench 257 / 305 of 400, AJIMEE 187 / 192 of 200, the 722 phrases above 634 / 635. Typed at 120 ms
  per kana the conversion was on screen before the next key for 54 % / 93 % of the keys (short sentences) and
  33 % / 89 % (AJIMEE); the model works 20-24 / 6-11 ms per key. It has no sentence verification. Not used.
- **Settings:** `<profile>/ai_conversion.json` (`AIConversionSettings`: `enabled`, `candidates`,
  `model_directory`, `reading_check`, `dictionary_weight`, `dictionary_proposal_weight`, `debug_log`,
  `live_conversion`, `learn_choices`, `choice_hints`, `choice_scores`, `live_commit_wait_ms`, `typo_delay_ms`,
  `suggestions_in_conversion`, `typo_correction`, `typing_log`),
  edited in the settings tab "AI" and re-read on the reload notification. `model_directory`, `reading_check`, the
  dictionary weights, `debug_log`, `choice_hints`, `choice_scores`, `live_commit_wait_ms`, `typo_delay_ms`,
  `suggestions_in_conversion`, `typo_correction` and `typing_log` have
  no UI (development / diagnosis);
  the model folder is managed by the installer, so the AI tab shows only which model and release is installed.
- **Typing log (opt-in, `"typing_log": true`, not in Mozc):** the user's own typing as material for improvements, in
  `<profile>/typing-log/` (0700, files 0600, one JSONL file per day, never deleted or sent). *Never commit these
  files or copy their text into tests or this repository.*
  - `ime-<date>.jsonl` (`TypingLog` in GenmaiMac, called by `GenmaiInputController`, written on a background queue):
    `key`, `passed` (left to the application), `compose` (kana, text shown; `removed` / `added` / `at` /
    `shown_before` when kana were deleted or replaced), `candidates`, `commit`, `end` (`committed` or `cancelled`).
    `c` numbers the compositions.
  - `keys-<date>.jsonl` (`Tools/typing-recorder`, a separate application started by launchd: a listen-only event
    tap): every key in every application with any input source, clicks, and for a deleting key under ABC the text
    it deleted as far as the keys since the last click or cursor movement tell. Separate from the IME because the
    Input Monitoring permission belongs to the ad hoc signature, which changes with every build. macOS delivers no
    keys to event taps during secure input (password fields).
  - `Tools/typing-recorder/install.sh [--stop | --start | --remove]`, `show.py [--day D] [--fixes]`.
- **Debug log (opt-in):** `"debug_log": true` appends one line per AI event to `<profile>/ai_debug.log` (rotated at
  8 MB): source (`ready` / `awaited` / `timeout` / `error` / `suggestion`), reading, last 40 characters of
  context, latency, n-best and what was shown. **It contains the typed text**; turn it off after diagnosing.
- **Evaluation:** `genmai-cli session-eval [--timeout-ms N] [--settle none|chunks|idle] [--typing-ms N[,N]]
  [--space-delay-ms N] [--trace] [--errors] [--profile-copy DIR] [--debug-log] [--no-reading-check] [--out-dir D]
  <set.json>...` types each reading through `SessionHandlerBackend` with and without the hook (real-time typing with `--typing-ms`),
  presses the conversion key and reports accuracy, latency, where the result came from and the model's busy time
  per keystroke. `--trace` prints the suggestions per key including refreshes; `--profile-copy` runs on a copy of a
  user profile (never written). Results (genmai-310M 0.1.0 on the former MLX decoder, with the reading check, M4 Pro,
  120 ms per kana; "now" = key right after the last kana, "+1" = one interval later):

  | daily (101) / AJIMEE (200) | strict top-1 | key median / p90 | ready at key | timeouts |
  |---|---|---|---|---|
  | engine alone | 73 / 103 | 3 / 6 · 7 / 27 ms | | |
  | AI, now | 93 / 188 | 45 / 86 · 64 / 137 ms | 0 / 0 % | 0 / 1 |
  | AI, +1 | 93 / 188 | 11 / 16 · 19 / 57 ms | 100 / 90 % | 0 / 0 |

  The reading check drops 19–37 % of the AI candidates in these runs
  (speculative n-best lists of partial readings included), never a correct one; with `--settle chunks`
  (AJIMEE / daily / hard) it changes top-1 by 187 / 94 / 20 vs. 186 / 94 / 20 without it, at the same key latency.

- **Dictionary in the AI conversion (`AIDictionaryScorer`, setting `dictionary_weight`, default 0.2, no UI):** the
  model invents spellings for proper nouns it does not know (日下部町 → 草壁町, 西神吉 → 西換気) and used to override
  Mozc's correct ones (proper nouns of the Mozc dictionary: Mozc alone 96/110, with AI 58/110). The scorer computes
  the cost of the cheapest path through Mozc's lattice that produces exactly a text (system dictionary tokens +
  connection costs; uncovered kana / symbols 3000 each; nil if a kanji has no token). (1) `rerank` (in
  `GenmaiAugmenter.Core.convert`, before results are cached): among the AI candidates that differ from the top only
  in kanji (same `kanaSkeleton`: 晩ご飯 / 晩ごはん is style, left to the model), the best of model log-prob −
  weight × cost / 500 becomes the top. (2) **Proposals** (`dictionary_proposal_weight`, default 1.0): the model writes
  names it does not know in kana or with other kanji, and then the right spelling is not among its candidates at all.
  `AIDictionaryScorer.propose` takes the cheapest path through the lattice of the reading (`bestPath`: Mozc's
  conversion without rewriters, system + **user dictionary** + **learned words**; uncovered characters cost 10000
  there, with 3000 a run of kana beat 西神吉) and, if it has a proper noun with kanji or a user's word the AI's top
  lacks, proposes
  its text and the top with the word put in for the part that reads as it (the cheapest reading of the top through
  the dictionary gives the reading ↔ text positions; アザミヒラ → 莇平, 西換気 → 西神吉, the rest of the top stays; by
  its kana if the dictionary cannot read the top). `GenmaiAugmenter.advise` (shared with `genmai-cli propose`) scores
  the proposals with the model (`GenmaiCoreMLModel.score`: log-probs of the text + EOS after the prompt in one
  sequence) and `rerank` holds a second round: its first-round winner against the proposals (AI candidates equal to
  one count as proposals), whatever their kana, with the proposal weight. For a reading of one chunk the proposals'
  scores equal the beam search's; for a longer one (the candidates' scores are sums over chunks) the first round runs
  alone and its winner is scored again in one sequence with the proposals (nil if the reading and text exceed the
  prompt slots: no second round). The scorer's cost cache is cleared on engine reloads (user dictionary edits).
  **Learned words** (`AILearnedWords`): the entries of Mozc's prediction history (`UserHistoryStorage`, thread-safe)
  with a kanji and a 2–12-character reading, copied into a reading → surfaces map (general noun id, cost 5000) at most
  every 30 s, after every commit (`AugmentingConverter.finishConversion` → `didFinishConversion`) and after clearing
  the history; they follow Mozc's learning rules (nothing in incognito / password fields, cleared with the history).
  A name the user converted once is thus proposed from the next conversion on; their generation is part of the cost
  cache key. (3) the merger keeps Mozc's text for a group of segments whose top is a proper noun
  (`PosMatcher.isUniqueNoun`) when the AI wrote its reading in kana where Mozc has kanji, or differs only in kanji and
  costs ≥ 2000 more (or is unreachable) (`keptDictionaryWords` in the debug log). A better dictionary thus improves
  the AI conversion. `genmai-cli propose [--data FILE] [--weight W] [--proposal-weights W,...] <reading | set.json>...`
  shows the candidates, proposals, costs and scores of a reading, or the accuracy per proposal weight on a set
  (one-shot conversions, genmai-90M Core ML, extended data: proper nouns 220 / 110 sets 72 / 64 without proposals,
  110 / 81 at 1.0, 120 / 83 at 2.0; daily 94, AJIMEE 177, hard 22 up to 1.0, AJIMEE 176 from 1.5; the same sentences
  after a 26-kana prefix with 、 (two chunks): 79 / 61 without proposals, 110 / 77 with them); `session-eval
  --dictionary-weight W --proposal-weight W` (defaults 0.2 / 1.0, settle chunks, genmai-90M Core ML, extended data:
  proper nouns 126 / 220 and 89 / 110 (without proposals 92 / 76, Mozc alone 134 / 96), daily 94, AJIMEE 176, hard 20,
  the same as without them; conversion key unchanged). Proper-noun eval sets (template sentences) live outside the
  repo.
- **Known model weaknesses:** readings that repeat one sound (きしゃのきしゃがきしゃできしゃした,
  にわにはにわにわとりがいる) map every occurrence to the same word or drop part of the reading; fine homophone
  distinctions and rare proper nouns. A homophone in the left context can pull the choice (昨日は公演を見ました。 +
  こうえんであそぶ → 公演で遊ぶ). Taking the conversion without the context when it wins by more in the scores
  without the context than it loses with it was tried and not adopted: 24 rules compared on one half of the data,
  the best one on the other half fixed as many as it broke on 2,000 phrases of KWDLC / Wikipedia and lost 5 of 400
  on HardBench. Such pairs are in 0.5 % of the phrases there.
  A part of the reading without punctuation longer than about 100 kana gets no AI result (the output is cut at the
  model's 64 output steps and dropped by the reading check); live conversion then shows the last result followed by
  the kana typed since. With a composition of 41-160 kana a key keeps the main thread 25-35 ms and showing an AI
  result 70-130 ms (Mozc's conversion of the whole composition for the merge; 4 / 10 ms up to 20 kana).
- **Japanese and English in one composition** (setting `mixed_input`, off by default; needs `live_conversion`;
  switched in the input menu, `GenmaiImkInputController.menuSwitches`). The keys of a composition (the composer's raw
  string, passed by `SessionHandlerBackend.evalCommand` to `didEvaluate(_:_:keys:)`) are read by `MixedInputLattice`
  as English words and Japanese readings: one Viterbi search over Mozc's dictionary words and English words (an
  English word connects as a general noun; no two English words in a row; a spelling that reads as kana is no English
  word if it has two letters or a Zipf below 2.0; unknown spellings cost by a letter 3-gram model; the cost of the
  kana spellings the user does not use is raised: `RomajiTable.learnStyle`). `MixedInput` adds what the IME needs:
  the words (`Data/mixed/english_words.tsv`, in the bundle `english_words.tsv`; sources in `Data/mixed/NOTICE.md`),
  `isConfident` (a reading whose only English is an unknown spelling of fewer than 4 letters is Japanese: the typo
  correction gets it), symbols and digits next to an English word as typed and punctuation / brackets next to kana in
  the preedit's form (`typedSymbols`), the other readings (`alternatives`) and the learning. `AIConversionHook`
  (`trackMixed` … `learnMixed`) keeps a `MixedSession` per composition: the English runs are shown as typed, each
  Japanese run is converted on its own with the text before it as its left context (the AI's own top, not merged into
  Mozc's conversion; genmai-90M has no token of two or more Latin letters, so it cannot write the words), the
  part in flight is shown as its last conversion and the kana typed since. While the user types on, the last word is
  no English word if its keys can be kana (`settled` false: 478 → 17 keys of 36,114 where Japanese showed as English
  for a moment); the controller settles it after `mixedSettleDelay` (250 ms) and on Enter / space (`final`: letters at
  the end are then no kana being typed). Keys in `GenmaiInputController.handleMixedKey`: shift + space goes through
  the other readings (one change at a time on top of what was changed for the words before; the last English word
  as Japanese first, then the cheapest); space after an English word commits the text and a space, after kana it
  commits the text up to the last English word and types the remaining keys again as a composition of their own that
  Mozc converts; backspace after an English word reverts the composition and types its keys without the last one
  again (Mozc deletes a kana: two letters of docke). Keys typed again are not read one by one (`setMixedReplay`).
  Mozc's suggestion window is hidden for such a composition (suggestions of どｃけｒ). A capital letter switches Mozc
  to its alphanumeric mode: the session is dropped and the composition is Mozc's. Learning, where Mozc learns
  (not incognito): a committed composition whose reading the user changed moves the cost of its words as English by
  250 per round until the keys read that way without the change (`MixedInput.learn`), and the spellings of the kana
  typed are counted; both in `<profile>/mixed_input.json`, cleared with the conversion history. Measured values, the
  rejected alternatives and the known errors: `Tools/mixed-eval/README.md` (`genmai-cli mixed-eval`).
- Tests: GenmaiClientTests (aligner, merger, settings, reading check, dictionary scorer, model installation, the hook in the real
  session layer with `FakeAugmenter`, `MixedInputTests`), GenmaiGUITests (AI tab, model installation with a fake installer),
  GenmaiMacTests (key queue, suggestion refresh, `MixedInputControllerTests`: real key events, server and hook),
  GenmaiRendererTests (`CandidatePlacement`), GenmaiAITests
  (tokenizer, decoding, KV reuse / draft vs. plain), GenmaiAIClientTests (model-backed speculation).

## iOS (not in Mozc, except ios/ios_engine)

The same package builds for iOS 18+ (`platforms: [.macOS(.v15), .iOS(.v18)]`). Everything below the app layer is
shared: GenmaiBase … GenmaiSession, GenmaiClient (`SessionHandlerBackend`, `AppSessionBackend`) and the models of
GenmaiGUI (`ConfigDialogModel`, `DictionaryToolModel`, strings / `tr`). macOS-only code is behind `#if os(macOS)`
(AppKit / Carbon views of GenmaiGUI, `GenmaiUpdateModel`, IOKit serial number, posix_spawn); GenmaiMac, GenmaiRenderer,
the app executables and the uninstaller are not built for iOS. **Every change must keep both platforms building**:
`xcodebuild -scheme GenmaiIOSApp -destination 'generic/platform=iOS Simulator' build` (CI builds the iOS app).

- **Engine:** `IosEngine` is a port of ios/ios_engine on top of `SessionHandlerBackend` (the macOS IME's in-process
  server: engine, SYNC_DATA, watch dog, reload commands, optional AI hook). Layouts: "12KEYS" (toggle + flick,
  TOGGLE_FLICK_TO_HIRAGANA_INTUITIVE), "12KEYS_FLICKONLY", "12KEYS_QWERTY", "QWERTY_JA"; mobile request / config
  (`fillMobileConfig`: MOBILE keymap). The composer's toggle / flick / qwerty_mobile tables do the kana.
- **`KeyboardController`** (GenmaiIOS): key presses → engine; applies each Output to a `KeyboardTextDocument`
  (UITextDocumentProxy in the extension, a fake in tests): result committed, preedit as marked text, unconsumed keys
  get their default action, `all_candidate_words` for the candidate bar. As on the iOS kana keyboard, toggling has
  no timeout: the last kana toggles until another key, "→" (`advance`) sends STOP_KEY_TOGGLING. A late AI result
  refreshes the suggestion through `SessionHandlerBackend.refreshSuggestion` (MOVE_CURSOR with the composer saved
  and restored: a plain MOVE_CURSOR would end the toggle). The left column follows the system: with toggling → / ↺ /
  a tall next-mode key (ABC → ☆123 → あいう), with flick only ☆123 / ABC / a tall あいう. Keys are in `KeyboardKeys` (KeyboardLayout.swift); a
  12-key tap sends the key's kana (toggle), a flick the character itself, 小゛゜ is "*" with flicks "`" "[" "]".
  Feedback copies the system keyboard (measured from iPhone screen recordings, iOS 27): a pressed key fades
  towards the background; after a tap that can toggle the key stays so until the toggle ends
  (`KeyboardController.togglingKey`; with flick only nothing toggles, so only while touched); a flick shows its character in a popup on that side pointing at the key; a
  hold (400 ms) shows the guide cross and dims the other labels. The popups are drawn over the whole keyboard
  (`FlickPopupOverlay`, fed by each key's bounds through `FlickPopupPreference`). Colors are color sets in
  `GenmaiIOSKeyboard/Resources/KeyboardColors.xcassets` (`Legacy*` before iOS 26). Geometry, label sizes and colors
  are measured from iPhone 16 Pro recordings (`KeyboardMetrics`, `FlickPopupOverlay`, `CandidateButton`) and checked
  by diffing preview screenshots against the recording's frames (same 402 pt width): keys, popup and guide
  outlines and kana labels within 1 px.
- **Processes:** the app (`io.github.kanatami.zakkoku.ios`) and the keyboard extension (`….keyboard`) share the user
  profile in the app group `group.io.github.kanatami.zakkoku` (`SharedContainer.useSharedProfile()` at startup).
  There is no DistributedNotificationCenter: `AppSessionBackend` queues reload requests in
  `<profile>/tool_commands` (`ToolCommandQueue`), which the keyboard runs when it appears; keyboard settings are
  `<profile>/keyboard.json` (`KeyboardSettings`). The keyboard requests Full Access (RequestsOpenAccess): Apple
  gives a keyboard the shared container (and haptics) only with it; without it the keyboard converts with the
  bundled data set and default settings and keeps no learning.
- **Data:** the optimized data set (`Data/genmai_optimized.data`, fetched and copied to `build/ios/genmai.data` by
  `Tools/make_ios_project.sh`, with credits_en.html + SudachiDict's notice) is bundled in the app; the extension
  finds it in the containing app (`OssDataManager.bundleDataPath`, `*.appex` → `../../`).
- **AI conversion:** the same Core ML decoder and hook as on macOS. The app's settings screen "AI conversion"
  (`AISettingsView`: `ConfigDialogModel` + `AIStrings`, like the macOS AI tab) downloads the models into
  `<profile>/models` of the app group (`ZipArchive` extracts the archive; no `ditto` on iOS); the keyboard builds
  `AIConversionHook.makeGenmai` for its `IosEngine` and needs Full Access to read them. Left context:
  `documentContextBeforeInput` when a composition starts (`IosEngine.precedingText`). `KeyboardController` waits
  for the AI result on the conversion key (`conversionWait`, keys typed meanwhile queued) and refreshes the
  suggestion when a result arrives later (`SessionHandlerBackend.refreshSuggestion`: MOVE_CURSOR, as
  `aiSuggestionUpdate` on macOS, with the composer restored so the last kana keeps toggling). Default model on iOS: small (`AIModelSize.default`). Keyboard extensions have a
  memory limit (not enforced in the simulator; genmai-90M adds up to ~90 MB on the Mac): check on a device.
- **Xcode project:** `iOS/project.yml` → `Tools/make_ios_project.sh` (XcodeGen; `iOS/Genmai.xcodeproj` is
  git-ignored). Both targets are thin (`@main` app, `KeyboardViewController: GenmaiKeyboardViewController`).
  Device signing: `DEVELOPMENT_TEAM` in `iOS/Local.xcconfig` (git-ignored).
- **Simulator testing:** this Xcode has no Simulator.app; a headless simulator counts as having a hardware keyboard,
  so no software keyboard (not even Apple's) appears. Enable the keyboard with
  `simctl spawn <udid> defaults write -g AppleKeyboards -array io.github.kanatami.zakkoku.ios.keyboard …`. To see and
  drive the keyboard, launch a debug build with `-keyboardPreview` (`KeyboardPreview`: `KeyboardView` over a text
  area, with the AI hook) and tap with `sim-use`.
  `-textField` opens a screen with only a focused text field, to compare keyboards on a device. On a physical
  iPhone `sim-use` takes screenshots but cannot tap, swipe or record: for gestures, ask the user for an iPhone screen
  recording and read its frames with ffmpeg. Drive only the Genmai app there.

## GUI design (not in Mozc)

The windows keep Mozc's options and dialog logic (`ConfigDialogModel`, `DictionaryToolModel`, ...) but not its
Qt layouts. GenmaiApp is a SwiftUI `App` with one `Window` scene per process (id = the mode, so SwiftUI keeps a
frame per mode), so the windows get the system's chrome; startup checks (mode, run level, singleton, welcome
marker) run in `GenmaiApplication.init`, closing the window quits. the settings window is a sidebar of panes (General / Input / Conversion / Suggestions / AI / Privacy /
Updates), each starting with a System Settings-like header (icon, name, summary; no toolbar title), whose edits are saved automatically (`savesChangesAutomatically`, 300 ms after the last edit and on
close; no OK / Cancel / Apply), the candidate window a Liquid Glass panel (window background at 70 % underneath for legibility; metrics in
`CandidateDesign`, the infolist a card layout in `InfolistDesign` instead of renderer_style.textproto), the
dictionary tool a `NavigationSplitView` with an SF Symbols toolbar and a
search field, the About window a centered icon / version / links layout, the editor sheets (key bindings, romaji
table) `EditorSheet` + `TableEditorBox` (+ / − / ⋯ under the table, keys shown as ⌃⇧A; GenericTableEditor.swift),
the error dialog an alert-style window, the uninstaller one window with confirm / removing / done / failed states,
and the installer has welcome / conclusion pages (Tools/installer/Resources). Wording that differs from Mozc's
translations lives in `Base/GenmaiStrings.swift` (looked up by `tr` before Mozc's) or in a per-window strings
table; use "…" and "ユーザー".

## App updates and releases (not in Mozc)

- The Genmai app (product GenmaiApp) is bundled as `Zakkoku.app/Contents/Resources/Zakkoku.app` with executable
  `Zakkoku` (`GenmaiConst.kGenmaiApp`), so the Dock, the app switcher and Activity Monitor show "Zakkoku". The user
  facing copyright is "Copyright © 2026 Kanatami. Based on Genmai, © 2026 subdiox."; Mozc's license notices stay in `credits_en.html` (linked from the
  About dialog; required by Mozc's BSD license). Google-only features (usage statistics upload, uninstall survey)
  were removed.
- Icons: none (the user did not want one). The bundles have no `CFBundleIconFile` / `CFBundleIconName`, so the
  system's generic application icon shows in the About, welcome, update and uninstaller windows. Genmai draws its 玄
  icons with `Tools/make_icon.swift`; the script and its output were removed here. The menu bar icons of the input
  modes are Mozc's (`data/images/mac/*.tiff`).
- Installation: postinstall registers Genmai and requests all default modes in the console user's GUI session.
  A second process checks the enabled modes. macOS may require approval in Keyboard settings. After
  uninstalling, logging out is enough (the uninstaller offers "Log Out Now"; no restart).
- Install location: Installer offers "all users" (`/Library/Input Methods`, the default; Installer asks for an
  administrator) or "me only" (`~/Library/Input Methods`, no administrator rights) — distribution.xml `domains`;
  the scripts derive the domain from `$2` and run their user-level steps with `sudo -u` only when they run as root.
  An installation for all users removes a per-user copy (same bundle id). In-app updates install where Genmai is:
  per user with `installer -target CurrentUserHomeDirectory` (no window, no rights), for all users by opening
  Installer (`GenmaiPackageInstaller`).
- Uninstaller (GenmaiUninstaller, `UninstallZakkoku.app`) lives in `Zakkoku.app/Contents/Resources` (built by
  Tools/make_ime_bundle.sh) and is opened from the settings (General › Uninstall Genmai…); nothing is installed into
  /Applications. Items outside the home folder are
  removed as root after the system authorization dialog (Authorization Services, Touch ID) through
  AuthorizationExecuteWithPrivileges (deprecated, looked up with dlsym, as Mozc / Google Japanese Input do; the
  only replacement, an SMAppService daemon, needs approval in System Settings first); a per-user installation is
  removed without rights. The user data kinds the user checks go too (AI model + caches checked by default; user
  dictionary, learning data, settings kept by default).
- CI: `.github/workflows/ci.yml` builds every product and runs `swift test` on each push to main and on pull
  requests (release build with `-enable-testing`: debug tests took 45 minutes on the runner; code that must hold in
  debug builds only is not checked there) (xcode-27 runner, default Xcode 27; the data sets are built and cached, model tests skip).
  The local Xcode can be newer than the runner's: code that compiles here can still fail there.
- Releases: GitHub releases of Kanatami/zakkoku (Genmai's are in subdiox/genmai-ime), tag vX.Y.Z
  (= `kProductVersion`; Zakkoku counts its own versions from 0.1.0, which is made from Genmai 1.3.0), asset `Zakkoku.pkg` (the update check takes any `.pkg`), so
  `releases/latest/download/Zakkoku.pkg` is always the newest package.
  Zakkoku has no Developer ID: bump `kProductVersion`, commit, push, build the package with `Tools/make_release.sh`
  (ad-hoc signed bundles, unsigned package) and publish it with `Tools/make_release.sh --publish --notes <file>`
  (tags HEAD and creates the release with the package). A downloaded unsigned package is refused by Gatekeeper
  until the quarantine attribute is removed (`xattr -d com.apple.quarantine`, README). GitHub Actions is off in the
  repository. What follows is Genmai's way, kept for the day there is a Developer ID: the GitHub Actions workflow
  `.github/workflows/release.yml` (on `release: published`) calls the single job in `.github/workflows/ci.yml`.
  After CI passes, that same runner signs and notarizes with `Tools/make_installer_pkg.sh --release` and
  attaches `Zakkoku.pkg`. Manual CI runs only run checks. Until the package is attached the update check skips the
  release. **Signing / notarization** (`--release`): the three bundles are signed with "Developer ID Application"
  (`CODESIGN_IDENTITY`, hardened runtime, timestamp, inside out), the package with "Developer ID Installer"
  (`PKG_SIGN_IDENTITY`, productsign), then `notarytool submit --wait` (API key `ASC_API_KEY_*` in CI, keychain
  profile `notary` locally; the log is printed on failure) and `stapler staple`. A package needs the *Installer*
  certificate: the Application one cannot sign a .pkg. CI imports both from the secrets `DEVELOPER_ID_P12_*` and
  `DEVELOPER_ID_INSTALLER_P12_*` (`signing-secrets store-installer` / `sync`). The package installs where the user chose (see
  "Install location") and opens the
  welcome window (app screen `welcome`, `GenmaiGUI/Welcome`: how to switch to Genmai, "Turn On AI Conversion" =
  model download + `enabled`) once per user (marker `<profile>/welcome_shown`).
- Updates (GenmaiClient/Update): `GenmaiAppRelease.latest` (GitHub API `/repos/.../releases`: highest vX.Y.Z, no
  drafts / pre-releases, with a .pkg asset; size + SHA-256 `digest`), `GenmaiUpdater.download` (shared
  `FileDownload`, also used by the model installer), `GenmaiUpdateSettings` (`<profile>/update.json`:
  `automatic_check` (default on), `last_check`, `skipped_version`, `available_version`). The sandboxed IME
  (`GenmaiMac/GenmaiUpdateChecker`) launches GenmaiApp in background_update_check mode once a day and posts a notification that opens the app screen `update_dialog`; the settings have
  the "Updates" pane (`GenmaiUpdateModel`). The downloaded package has no quarantine attribute and is installed
  where Genmai is (`GenmaiPackageInstaller`).

## Status

See `PORTING_STATUS.md` (per upstream file: not started / ported / tested / parity-verified).
