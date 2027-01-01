# frozen_string_literal: true

require "test_helper"
require "anthropic"
require "rixie/llm/adapter/anthropic"

class AnthropicAdapterTest < Minitest::Test
  Block = Struct.new(:type, :text, :id, :name, :input)
  Usage = Struct.new(:input_tokens, :output_tokens)
  Message = Struct.new(:content, :stop_reason, :usage)
  StreamEvent = Struct.new(:type, :text)
  ThinkingBlock = Struct.new(:type, :thinking, :signature)
  RedactedThinkingBlock = Struct.new(:type, :data)

  def build_adapter(**opts)
    Rixie::LLM::Adapter::Anthropic.new(model: "claude-opus-5-5", api_key: "test", **opts)
  end

  def text_message(text, stop_reason: :end_turn)
    Message.new(content: [Block.new(type: :text, text: text)], stop_reason: stop_reason, usage: Usage.new(10, 5))
  end

  # chat streams under the hood, so it is stubbed through messages.stream.
  def stub_create(adapter, result: text_message("ok"))
    captured = nil
    stream = Object.new
    stream.define_singleton_method(:accumulated_message) { result }
    messages = Object.new
    messages.define_singleton_method(:stream) { |**params|
      captured = params
      stream
    }
    adapter.instance_variable_get(:@client).define_singleton_method(:messages) { messages }
    -> { captured }
  end

  def stub_stream(adapter, events:, final:)
    stream = Object.new
    stream.define_singleton_method(:each) { |&blk| events.each(&blk) }
    stream.define_singleton_method(:accumulated_message) { final }
    messages = Object.new
    messages.define_singleton_method(:stream) { |**| stream }
    adapter.instance_variable_get(:@client).define_singleton_method(:messages) { messages }
  end

  def weather_tool
    Rixie::Tool.new(
      name: "get_weather",
      description: "Get weather for a city",
      input_schema: {type: "object", properties: {city: {type: "string"}}},
      call: ->(_) { "sunny" }
    )
  end

  def test_chat_moves_system_messages_into_top_level_system_prompt
    adapter = build_adapter
    captured = stub_create(adapter)
    adapter.chat([
      Rixie::Message::System.new(content: "Be brief."),
      Rixie::Message::System.new(content: "Summary of earlier turns."),
      Rixie::Message::User.new(content: "hi")
    ], tools: [])

    assert_equal "Be brief.\n\nSummary of earlier turns.", captured.call[:system_]
    assert_equal [{role: "user", content: [{type: "text", text: "hi"}]}], captured.call[:messages]
  end

  def test_chat_sends_default_max_tokens_and_lets_provider_params_override_it
    adapter = build_adapter
    captured = stub_create(adapter)
    adapter.chat([Rixie::Message::User.new(content: "hi")], tools: [])
    assert_equal Rixie::LLM::Adapter::Anthropic::DEFAULT_MAX_TOKENS, captured.call[:max_tokens]

    adapter = build_adapter(provider_params: {max_tokens: 1024})
    captured = stub_create(adapter)
    adapter.chat([Rixie::Message::User.new(content: "hi")], tools: [])
    assert_equal 1024, captured.call[:max_tokens]
  end

  def test_chat_omits_temperature_unless_configured
    adapter = build_adapter
    captured = stub_create(adapter)
    adapter.chat([Rixie::Message::User.new(content: "hi")], tools: [])
    refute captured.call.key?(:temperature)

    adapter = build_adapter(temperature: 0.2)
    captured = stub_create(adapter)
    adapter.chat([Rixie::Message::User.new(content: "hi")], tools: [])
    assert_equal 0.2, captured.call[:temperature]
  end

  def test_chat_encodes_tools_and_disables_parallel_tool_use_when_configured
    adapter = build_adapter(parallel_tool_calls: false)
    captured = stub_create(adapter)
    adapter.chat([Rixie::Message::User.new(content: "hi")], tools: [weather_tool])

    assert_equal [{name: "get_weather", description: "Get weather for a city", input_schema: weather_tool.input_schema}], captured.call[:tools]
    assert_equal({type: "auto", disable_parallel_tool_use: true}, captured.call[:tool_choice])
  end

  def test_chat_omits_tools_and_tool_choice_when_no_tools
    adapter = build_adapter
    captured = stub_create(adapter)
    adapter.chat([Rixie::Message::User.new(content: "hi")], tools: [])
    refute captured.call.key?(:tools)
    refute captured.call.key?(:tool_choice)
  end

  def test_chat_encodes_tool_round_trip_with_results_merged_into_one_user_message
    adapter = build_adapter
    captured = stub_create(adapter)
    tc1 = Rixie::LLM::ToolCall.new(id: "t1", name: "get_weather", arguments: {"city" => "Tokyo"})
    tc2 = Rixie::LLM::ToolCall.new(id: "t2", name: "get_weather", arguments: {"city" => "Osaka"})
    adapter.chat([
      Rixie::Message::User.new(content: "weather?"),
      Rixie::Message::Assistant.new(content: nil, tool_calls: [tc1, tc2]),
      Rixie::Message::Tool.new(tool_call_id: "t1", content: "sunny"),
      Rixie::Message::Tool.new(tool_call_id: "t2", content: "rainy")
    ], tools: [])

    assert_equal [
      {role: "user", content: [{type: "text", text: "weather?"}]},
      {role: "assistant", content: [
        {type: "tool_use", id: "t1", name: "get_weather", input: {"city" => "Tokyo"}},
        {type: "tool_use", id: "t2", name: "get_weather", input: {"city" => "Osaka"}}
      ]},
      {role: "user", content: [
        {type: "tool_result", tool_use_id: "t1", content: "sunny"},
        {type: "tool_result", tool_use_id: "t2", content: "rainy"}
      ]}
    ], captured.call[:messages]
  end

  def test_chat_sends_reasoning_blocks_first_and_unmodified_in_assistant_turn
    adapter = build_adapter
    captured = stub_create(adapter)
    reasoning = [{type: :thinking, thinking: "", signature: "sig"}, {type: :redacted_thinking, data: "enc"}]
    tc = Rixie::LLM::ToolCall.new(id: "t1", name: "get_weather", arguments: {})
    adapter.chat([Rixie::Message::Assistant.new(content: "Checking.", tool_calls: [tc], reasoning: reasoning)], tools: [])

    assert_equal [*reasoning, {type: "text", text: "Checking."}, {type: "tool_use", id: "t1", name: "get_weather", input: {}}],
      captured.call[:messages].first[:content]
  end

  def test_chat_keeps_assistant_text_alongside_tool_use
    adapter = build_adapter
    captured = stub_create(adapter)
    tc = Rixie::LLM::ToolCall.new(id: "t1", name: "get_weather", arguments: {})
    adapter.chat([Rixie::Message::Assistant.new(content: "Thought: check weather", tool_calls: [tc])], tools: [])

    assert_equal [{type: "text", text: "Thought: check weather"}, {type: "tool_use", id: "t1", name: "get_weather", input: {}}],
      captured.call[:messages].first[:content]
  end

  def test_chat_translates_image_content_blocks_to_base64_image_source
    adapter = build_adapter
    captured = stub_create(adapter)
    content = [
      {"type" => "text", "text" => "what is this?"},
      {"type" => "image", "source" => {"type" => "base64", "media_type" => "image/png", "data" => "AAAA"}}
    ]
    adapter.chat([Rixie::Message::User.new(content: content)], tools: [])

    assert_equal [
      {type: "text", text: "what is this?"},
      {type: "image", source: {type: "base64", media_type: "image/png", data: "AAAA"}}
    ], captured.call[:messages].first[:content]
  end

  def test_chat_drops_whitespace_only_text_blocks_from_multimodal_content
    adapter = build_adapter
    captured = stub_create(adapter)
    content = [
      {"type" => "text", "text" => "  \n "},
      {"type" => "image", "source" => {"type" => "base64", "media_type" => "image/png", "data" => "AAAA"}}
    ]
    adapter.chat([Rixie::Message::User.new(content: content)], tools: [])

    assert_equal [{type: "image", source: {type: "base64", media_type: "image/png", data: "AAAA"}}], captured.call[:messages].first[:content]
  end

  def test_chat_raises_invalid_content_error_for_unmappable_block
    adapter = build_adapter
    stub_create(adapter)
    assert_raises(Rixie::InvalidContentError) do
      adapter.chat([Rixie::Message::User.new(content: [{"type" => "audio"}])], tools: [])
    end
  end

  def test_chat_sends_schema_with_additional_properties_closed_on_every_object
    adapter = build_adapter
    captured = stub_create(adapter)
    adapter.chat([Rixie::Message::User.new(content: "plan")], tools: [], schema: Rixie::Agent::Plan::PLAN_SCHEMA)

    format = captured.call[:output_config][:format_]
    assert_equal :json_schema, format[:type]
    assert_equal false, format[:schema]["additionalProperties"]
    assert_equal false, format[:schema]["properties"]["steps"]["items"]["additionalProperties"]
    refute Rixie::Agent::Plan::PLAN_SCHEMA.key?("additionalProperties"), "caller schema must not be mutated"
  end

  def test_chat_keeps_schema_format_alongside_output_config_from_provider_params
    adapter = build_adapter(provider_params: {output_config: {effort: "high"}})
    captured = stub_create(adapter)
    adapter.chat([Rixie::Message::User.new(content: "plan")], tools: [], schema: {type: "object", properties: {}})

    output_config = captured.call[:output_config]
    assert_equal "high", output_config[:effort]
    assert_equal :json_schema, output_config[:format_][:type]
  end

  def test_chat_passes_output_config_from_provider_params_through_without_schema
    adapter = build_adapter(provider_params: {output_config: {effort: "high"}})
    captured = stub_create(adapter)
    adapter.chat([Rixie::Message::User.new(content: "hi")], tools: [])

    assert_equal({effort: "high"}, captured.call[:output_config])
  end

  def test_chat_closes_objects_that_explicitly_allow_additional_properties
    adapter = build_adapter
    captured = stub_create(adapter)
    schema = {
      type: "object",
      properties: {meta: {"type" => "object", "properties" => {}, "additionalProperties" => {"type" => "string"}}},
      additionalProperties: true
    }
    adapter.chat([Rixie::Message::User.new(content: "x")], tools: [], schema: schema)

    sent = captured.call[:output_config][:format_][:schema]
    assert_equal false, sent["additionalProperties"]
    refute sent.key?(:additionalProperties)
    assert_equal false, sent[:properties][:meta]["additionalProperties"]
  end

  def test_chat_closes_union_typed_and_typeless_object_schemas
    adapter = build_adapter
    captured = stub_create(adapter)
    schema = {
      "type" => "object",
      "properties" => {
        "meta" => {"type" => ["object", "null"], "properties" => {"tag" => {"type" => "string"}}},
        "extra" => {"properties" => {"note" => {"type" => "string"}}},
        "name" => {"type" => "string"}
      }
    }
    adapter.chat([Rixie::Message::User.new(content: "x")], tools: [], schema: schema)

    props = captured.call[:output_config][:format_][:schema]["properties"]
    assert_equal false, props["meta"]["additionalProperties"]
    assert_equal false, props["extra"]["additionalProperties"]
    refute props["name"].key?("additionalProperties")
  end

  def test_chat_does_not_rewrite_property_name_maps_or_data_keywords
    adapter = build_adapter
    captured = stub_create(adapter)
    schema = {
      "type" => "object",
      "properties" => {
        "properties" => {"type" => "string"},
        "kind" => {"enum" => ["a", "b"], "default" => {"type" => "object"}}
      }
    }
    adapter.chat([Rixie::Message::User.new(content: "x")], tools: [], schema: schema)

    sent = captured.call[:output_config][:format_][:schema]
    assert_equal ["properties", "kind"], sent["properties"].keys
    assert_equal({"type" => "string"}, sent["properties"]["properties"])
    assert_equal({"type" => "object"}, sent["properties"]["kind"]["default"])
  end

  def test_chat_decodes_text_tool_calls_usage_and_finish_reason
    result = Message.new(
      content: [
        ThinkingBlock.new(type: :thinking, thinking: "", signature: "sig"),
        RedactedThinkingBlock.new(type: :redacted_thinking, data: "enc"),
        Block.new(type: :text, text: "Checking."),
        Block.new(type: :tool_use, id: "t1", name: "get_weather", input: {city: "Tokyo"})
      ],
      stop_reason: :tool_use,
      usage: Usage.new(12, 7)
    )
    adapter = build_adapter
    stub_create(adapter, result: result)
    response = adapter.chat([Rixie::Message::User.new(content: "hi")], tools: [weather_tool])

    assert_equal "Checking.", response.content
    assert_equal [{type: :thinking, thinking: "", signature: "sig"}, {type: :redacted_thinking, data: "enc"}], response.reasoning
    assert_equal "tool_calls", response.finish_reason
    assert_equal({input_tokens: 12, output_tokens: 7}, response.usage)
    assert_equal 1, response.tool_calls.size
    assert_equal "t1", response.tool_calls.first.id
    assert_equal({"city" => "Tokyo"}, response.tool_calls.first.arguments)
  end

  def test_chat_maps_max_tokens_stop_reason_to_length
    adapter = build_adapter
    stub_create(adapter, result: text_message("cut", stop_reason: :max_tokens))
    assert_equal "length", adapter.chat([Rixie::Message::User.new(content: "hi")], tools: []).finish_reason
  end

  def test_chat_maps_context_window_exceeded_stop_reason_to_length
    adapter = build_adapter
    stub_create(adapter, result: text_message("cut", stop_reason: :model_context_window_exceeded))
    assert_equal "length", adapter.chat([Rixie::Message::User.new(content: "hi")], tools: []).finish_reason
  end

  def test_chat_drops_whitespace_only_assistant_text
    adapter = build_adapter
    captured = stub_create(adapter)
    tc = Rixie::LLM::ToolCall.new(id: "t1", name: "get_weather", arguments: {})
    adapter.chat([Rixie::Message::Assistant.new(content: "\n\n", tool_calls: [tc])], tools: [])

    assert_equal [{type: "tool_use", id: "t1", name: "get_weather", input: {}}], captured.call[:messages].first[:content]
  end

  def test_chat_passes_unmapped_stop_reason_through_as_string
    adapter = build_adapter
    stub_create(adapter, result: Message.new(content: [], stop_reason: :refusal, usage: nil))
    response = adapter.chat([Rixie::Message::User.new(content: "hi")], tools: [])

    assert_equal "refusal", response.finish_reason
    assert_nil response.reasoning
    assert_nil response.content
    assert_nil response.usage
  end

  def test_chat_wraps_sdk_errors_in_llm_error
    adapter = build_adapter
    messages = Object.new
    messages.define_singleton_method(:stream) { |**| raise ::Anthropic::Errors::Error, "overloaded" }
    adapter.instance_variable_get(:@client).define_singleton_method(:messages) { messages }

    error = assert_raises(Rixie::LLM::Error) { adapter.chat([Rixie::Message::User.new(content: "hi")], tools: []) }
    assert_equal "overloaded", error.message
  end

  def test_stream_emits_token_events_for_text_and_returns_accumulated_response
    adapter = build_adapter
    events = [StreamEvent.new(:thinking, nil), StreamEvent.new(:text, "Hel"), StreamEvent.new(:text, ""), StreamEvent.new(:text, "lo")]
    stub_stream(adapter, events: events, final: text_message("Hello"))

    tokens = []
    response = adapter.stream([Rixie::Message::User.new(content: "hi")], tools: []) { |event| tokens << event.delta }

    assert_equal ["Hel", "lo"], tokens
    assert_equal "Hello", response.content
    assert_equal "stop", response.finish_reason
  end

  def test_stream_wraps_sdk_errors_in_llm_error
    adapter = build_adapter
    messages = Object.new
    messages.define_singleton_method(:stream) { |**| raise ::Anthropic::Errors::Error, "boom" }
    adapter.instance_variable_get(:@client).define_singleton_method(:messages) { messages }

    assert_raises(Rixie::LLM::Error) { adapter.stream([Rixie::Message::User.new(content: "hi")], tools: []) {} }
  end
end
