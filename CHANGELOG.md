# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Claude support: built-in `anthropic` provider backed by the new `Rixie::LLM::Adapter::Anthropic`,
  which calls the Claude Messages API through the official `anthropic` gem (an optional dependency,
  like `openai`). The API key is read from `ANTHROPIC_API_KEY`, falling back to `CLAUDE_API_KEY`.
  Supports tool calling, streaming (`Session#live`), base64 image input, and structured output via
  native `output_config.format` (the adapter sets `additionalProperties: false` on every object schema,
  as Claude requires). `max_tokens` defaults to 16000 and can be overridden with `provider_params:`.
  Claude's thinking blocks are sent back unmodified within a tool-use loop, so reasoning stays
  continuous across tool calls.
- `reasoning` on `Rixie::LLM::Response`, `Rixie::Agent::Thought`, and `Rixie::Message::Assistant`
  (defaults to `nil`) — opaque, adapter-owned provider reasoning (e.g. Claude thinking blocks) that
  `Agent` replays on the next request within its tool loop. Not persisted to stores.
- `Rixie::LLM::RefusalError` (under `LLM::Error`) — raised by `Agent` when the provider reports
  `finish_reason: "refusal"`, so a declined request fails the task instead of completing with a
  `nil` answer.
- Multimodal image input: `user_input` passed to `Session#chat` / `Session#live` may now be an
  `Array` of Rixie unified content blocks (`{ type: "text", text: }` and
  `{ type: "image", source: { type: "base64", media_type:, data: } }`) in addition to a plain
  `String`. Input is normalized once at the `Session` boundary by `Rixie::Input.normalize`
  (validated and canonicalized; symbol or string keys accepted), and adapters then perform pure
  translation to each provider's wire format — the OpenAI adapter encodes images as a `data:` URI
  under `image_url`. Reading and base64-encoding image files is the caller's responsibility; only
  base64 image sources are supported (URLs / PDFs / audio are out of scope). Malformed input raises
  `Rixie::InvalidContentError`: an unknown content block `type:`, a non-Hash block, a text block
  without a String `text`, or an image block whose `source` is not a complete base64 source.
  Passing a `String` is completely unchanged.
- `Rixie::Input` — pure module that normalizes/validates `Session#chat` / `#live` `user_input` at
  the input boundary (`Input.normalize`). A `String` passes through unchanged; an `Array` of content
  blocks is validated (text and image blocks uniformly) and canonicalized to string-keyed Hashes so
  adapters, stores, and context replay all see one representation.
- `Rixie::InvalidContentError` (under `Rixie::Error`, sibling of `LLM::Error`) — raised for malformed
  caller-supplied message content. A terminal input error, deliberately not a `LLM::Error` (which
  signals a possibly-transient provider failure), so callers can distinguish the two.
- CLI image input: include an `@<path>` token (`.png`, `.jpg`, `.jpeg`, `.gif`, `.webp`) in a
  message to attach an image — the CLI reads and base64-encodes the file and sends it with your
  text to a vision-capable model. A `@<path>` that does not resolve to a readable image file is
  left as literal text. Parsing lives in `Rixie::CLI::ImageInput`. Tab completion after `@`
  (directories and image files, via `Rixie::CLI::PathCompletion`) helps locate the file.
- Structured output: `Session#chat(user_input, schema: <JSON Schema Hash>)` returns a parsed
  Ruby `Hash` conforming to the supplied JSON Schema instead of a `String`. The schema is applied
  only to the final answer, so multi-step tool-calling flows (e.g. web search then a structured
  answer) work as expected. The OpenAI adapter uses native `response_format: { type: "json_schema" }`;
  other adapters fall back to prompt-based JSON with a corrective retry. Validation failures retry
  the finish generation only (tool calls are never re-run) up to a bounded limit, after which
  `Rixie::SchemaValidationError` is raised. `Session#live` raises `ArgumentError` if `schema:` is
  passed, since streaming is incompatible with structured output.
- `Rixie::Agent::StructuredOutput` — a pure parser/validator for structured output. `parse`
  returns a `Result(value:, error:)` and `correction_message` builds the retry nudge; the
  corrective retry loop lives in `Agent#think` (no `llm_client`/`listener` dependency).
- `Rixie::SchemaValidationError` (under `Rixie::AgentError`) — raised when structured output cannot
  be produced within the retry limit.
- `Rixie::CLI.register_agent(name, instructions:, tools:, model:)` — register named agent presets
  that bundle a system prompt and tool set. Users switch between them at runtime with the new `/agent NAME`
  slash command. Switching rebuilds the `Session` while carrying over the existing conversation context.
  `model:` is optional and overrides the current model when the preset is activated.
- `/agent [NAME]` slash command with tab completion for preset names.
- `Rixie::CLI.default_instructions` and `Rixie::CLI.default_strategy` class accessors,
  letting a custom CLI set framework-wide defaults for the system prompt and the
  startup strategy.
- `provider_params:` option on `Session` and `LLM::Client`, and `config.default_provider_params`,
  to pass arbitrary parameters directly to the provider API.
  Use this to supply model-specific parameters such as `max_completion_tokens:` for GPT-5
  or `seed:` for reproducibility.
- `adapter_options:` on `config.register_provider`, forwarded as extra keyword arguments to the
  adapter's constructor. `Rixie::LLM::Adapter::OpenAI` gains `null_content_fallback:` (default
  `false`), which sends `content: ""` instead of `content: null` for an assistant message that
  carries `tool_calls`. Some strict OpenAI-compatible backends (e.g. Cloudflare Workers AI) reject
  `content: null` even though it is valid per the OpenAI spec; enabling this per-provider avoids
  changing default behavior for OpenAI/Ollama and other spec-compliant backends.
- `session_id:` option on `Session` so a resumed session keeps saving under the same
  store key instead of generating a fresh id (and fragmenting one conversation
  across store entries).
- `Session.resume(session_id:, ...)` helper to restore a persisted
  session in one step (loads context from store and reuses the same session_id).
- `Rixie::Store::File` — JSON file persistence store (default path: `~/.rixie/sessions.json`)
  with atomic writes, so sessions survive across processes.
- `list_sessions(limit:)` on the `Store::Base` interface (implemented by `File`, `Memory`,
  and `Null`), returning `Rixie::Store::Row` rows (`session_id`, `created_at`, `updated_at`,
  `entry_count`, `preview`) sorted most recently updated first.
- `-r` / `--resume` CLI option: lists saved sessions in an interactive picker and resumes
  the selected one via `Session.resume`. The CLI persists sessions with `Store::File` by
  default when `config.store` is not set.
- `Tool::Fetch.with(max_length:)` factory. Fetch output is now truncated at 50,000
  characters by default (with a `... [truncated]` marker) so a single huge page
  cannot blow the prompt budget.
- `max_body_size:` option on `Http::Client` (default 10 MiB). The decoded response
  body is capped, and gzip/deflate decompression aborts as soon as the cap is
  exceeded, guarding against oversized responses and compression bombs.

### Changed

- **Breaking:** structured output now validates the JSON Schema `enum` keyword.
  `Rixie::Agent::StructuredOutput` rejects a value outside the allowed choices, including nested
  `items: { enum: [...] }`, and the corrective retry is triggered. Symbol enum values are compared
  by their JSON string form. Previously `enum` was ignored, so an out-of-range value passed
  validation silently; such answers now trigger the retry and can raise
  `Rixie::SchemaValidationError`.
- `Event::LlmCallStart` and `Event::LlmCallEnd` no longer carry `step_count`. The field
  was a redundant sequential counter — subscribers correlate the start/end pair by
  `envelope.run_id` (the two strictly alternate per run), and the envelope already exposes
  `sequence_number` for ordering/display. Custom subscribers that read `event.step_count`
  must switch to `envelope.run_id` / `envelope.sequence_number`.
- `Rixie::Agent#generate(messages:, listener:, schema:)` is now public: it runs one LLM
  turn, emits the `LlmCall*` lifecycle events (plus streamed tokens), and returns the raw
  `LLM::Response` (`Agent#think` interprets it and builds the `Thought` records).
- `Rixie::CLI` is now a blank-slate framework: `Rixie::CLI.start` no longer registers
  the built-in tools or a default system prompt on its own. The built-in tool set and
  the default prompt (`Rixie::CLI::Instructions::DEFAULT`) are now wired up by the reference
  app (`bin/rixie`) instead. Custom CLIs register only the tools they need and set their own
  prompt via `Rixie::CLI.default_instructions`. The `bundle exec rixie` experience is unchanged.

### Fixed

- The default planning instructions (`Agent::Plan::DEFAULT_PLANNING_INSTRUCTIONS`) now state that
  the JSON format applies only to the plan, not to the final answer. A model could read the bare
  instruction as the user asking for a JSON response, and `Strategy::PlanExecute` would then plan
  and execute a wasted step about answering in JSON.
- Structured output validation now honors Symbol JSON Schema types (`type: :string`,
  `type: :object`). `Rixie::Agent::StructuredOutput` previously treated them as unknown types and
  accepted any value without recursing into `properties` / `items`.
- `Strategy::PlanExecute` now produces the plan via **structured output** instead of a
  `plan_done` tool call. `Agent::Plan` runs with no tools and a JSON-schema-constrained
  response (`Agent::Plan::PLAN_SCHEMA`), so the plan comes back as a Hash. The old
  tool-call approach was unreliable on smaller models — they would either *execute* the
  task during planning (calling `web_search`, `fetch`, …) or reply in prose, never calling
  `plan_done`, raising `plan_done tool call not found`. The `plan_done` tool is removed.
- `CLI::Renderer#render_markdown` no longer crashes (`undefined method 'split' for Hash`)
  when the finished content is a Hash (structured output / the PlanExecute plan phase under
  streaming) — non-String content is rendered as pretty JSON.
- `Agent::Plan`, `Agent::ReAct`, and `Agent::Compressor` silently dropped the base
  agent's `max_steps`, `token_counter`, and (for `Plan`) `parallel_tool_calls`,
  resetting them to defaults. A user-configured step budget now applies to every
  phase of a strategy. `ReAct` still forces `parallel_tool_calls: false` by design.
- `LLM::Client::Resolver` raised `NameError` when resolving a provider registered with a
  custom adapter class while the OpenAI adapter had never been loaded.
- SSRF protection in `Http::Client` now blocks link-local (`169.254.0.0/16`, including
  cloud metadata endpoints), CGNAT (`100.64.0.0/10`), multicast, and reserved ranges,
  for both IPv4 and IPv6. The hostname/IP classifier now uses `IPAddr` instead of a regex.
- Malformed JSON in tool-call arguments returned by the LLM now raises `Rixie::LLM::Error`
  instead of an unwrapped `JSON::ParserError`.
- `PromptBuilder` no longer emits a system message with `null` content when `instructions`
  is nil or empty (real providers reject such messages).
- `Session#live` raises a descriptive `Rixie::ConfigurationError` when no stream client is
  available (previously crashed with `NoMethodError` on the first LLM call).

### Removed

- `max_tokens:` parameter on `Session` / `LLM::Client` and `config.default_max_tokens` —
  use `provider_params: { max_tokens: N }` (or `max_completion_tokens:` for models that require it) instead.
- `Rixie::Run#find_tool_call` — dead since `Strategy::PlanExecute` moved to structured-output
  planning; it only existed to read the now-removed `plan_done` tool call.

## [0.1.0] - 2026-05-29

Initial release. Requires Ruby 3.4 or newer.

### Added

- Conceptual hierarchy: `Session → Task → Run → Agent` with the think+act loop.
- Strategies: `Simple`, `PlanExecute`, `ReAct`.
- Built-in tools: `HumanInput`, `Fetch`, `WebSearch`, `WikipediaSearch`,
  `CurrentTime`, `Calculator`, `FileRead`, `FileList`, `FileSearch`.
- LLM provider support: `openai` and any OpenAI-compatible endpoint
  (GitHub Models, Ollama).
- MCP (Model Context Protocol) HTTP client for importing remote tools.
- Interactive CLI (`bin/rixie`) with slash commands, tab completion,
  and markdown rendering.
- Streaming via `Session#live`.
- Context compression via `Session#compress!`.
- Multi-agent orchestration: wrap a `Session` as a tool.
- Event bus with pluggable subscribers. Built-in:
  `Subscribers::Logger` (text) and `Subscribers::JsonLogger` (one JSON
  object per event). Both dispatch through `Subscribers::EventSeverity`,
  which maps each event to a `::Logger` severity (`:debug` for
  per-iteration events, `:warn` for failures, `:info` otherwise).
- Shared `Rixie::Http::Client` with SSRF protection, gzip/deflate
  decoding, and `allow_private:` opt-out for trusted endpoints.
- Optional runtime dependencies: `openai`, `nokogiri`, `cli-ui`.
  Each raises `Rixie::ConfigurationError` with an actionable message
  when used without the gem installed.

[Unreleased]: https://github.com/madogiwa0124/rixie/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/madogiwa0124/rixie/releases/tag/v0.1.0
