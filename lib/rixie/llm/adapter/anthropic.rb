# frozen_string_literal: true

require "json"

begin
  require "anthropic"
rescue LoadError
  raise Rixie::ConfigurationError, "anthropic gem is required for the anthropic provider. Add `gem 'anthropic'` to your Gemfile."
end

module Rixie
  module LLM
    module Adapter
      class Anthropic
        # The Messages API requires max_tokens; override via provider_params.
        DEFAULT_MAX_TOKENS = 16_000

        # Normalized to the OpenAI vocabulary because Agent and subscribers already
        # interpret finish_reason that way (e.g. "length" → ResponseTruncatedError).
        # Unmapped reasons such as "refusal" pass through as strings.
        FINISH_REASONS = {
          end_turn: "stop",
          stop_sequence: "stop",
          tool_use: "tool_calls",
          max_tokens: "length",
          model_context_window_exceeded: "length"
        }.freeze

        REASONING_BLOCK_TYPES = [:thinking, :redacted_thinking].freeze

        def initialize(model:, api_key:, base_url: nil, request_timeout: nil, temperature: nil, parallel_tool_calls: true, provider_params: nil)
          @model = model
          @temperature = temperature
          @parallel_tool_calls = parallel_tool_calls
          @provider_params = provider_params || {}
          params = {api_key: api_key, base_url: base_url}
          params[:timeout] = request_timeout if request_timeout
          @client = ::Anthropic::Client.new(**params)
        end

        # Streams under the hood even without a token callback: the SDK refuses
        # non-streaming requests whose max_tokens could exceed its timeout guard
        # (raising ArgumentError before any request), and streaming has no such limit.
        def chat(messages, tools:, schema: nil)
          decode_message(@client.messages.stream(**build_params(messages, tools, schema)).accumulated_message)
        rescue ::Anthropic::Errors::Error => e
          raise Rixie::LLM::Error, e.message
        end

        def stream(messages, tools:, schema: nil, &block)
          stream = @client.messages.stream(**build_params(messages, tools, schema))
          stream.each do |event|
            block.call(Event::Token.new(delta: event.text)) if event.type == :text && !event.text.empty?
          end
          decode_message(stream.accumulated_message)
        rescue ::Anthropic::Errors::Error => e
          raise Rixie::LLM::Error, e.message
        end

        private

        def build_params(messages, tools, schema)
          system_messages, conversation = messages.partition { |m| m.is_a?(Rixie::Message::System) }
          params = {model: @model, max_tokens: DEFAULT_MAX_TOKENS, messages: encode_messages(conversation)}
          # The Messages API has a single top-level system prompt, so every System
          # message (instructions, compression summaries) is folded into it.
          params[:system_] = system_messages.map(&:content).join("\n\n") unless system_messages.empty?
          unless tools.empty?
            params[:tools] = encode_tools(tools)
            params[:tool_choice] = {type: "auto", disable_parallel_tool_use: !@parallel_tool_calls}
          end
          params[:temperature] = @temperature unless @temperature.nil?
          params.merge!(@provider_params)
          # Applied after provider_params so a caller's output_config (e.g. effort)
          # is extended rather than replacing the schema format.
          params[:output_config] = (params[:output_config] || {}).merge(format_: {type: :json_schema, schema: closed_schema(schema)}) if schema
          params
        end

        # Tool results travel as user-role blocks, and parallel tool results must
        # share one user message, so consecutive same-role turns are merged.
        def encode_messages(messages)
          messages.each_with_object([]) do |msg, encoded|
            role, blocks = encode_message(msg)
            next if blocks.empty?

            if encoded.last && encoded.last[:role] == role
              encoded.last[:content].concat(blocks)
            else
              encoded << {role: role, content: blocks}
            end
          end
        end

        def encode_message(msg)
          case msg
          when Rixie::Message::User
            ["user", encode_user_content(msg.content)]
          when Rixie::Message::Assistant
            # Thinking blocks go back first and unmodified: the API requires them
            # alongside the tool_use they preceded to keep reasoning continuous.
            ["assistant", Array(msg.reasoning) + text_blocks(msg.content) + msg.tool_calls.map { |tc| encode_tool_call(tc) }]
          when Rixie::Message::Tool
            ["user", [{type: "tool_result", tool_use_id: msg.tool_call_id, content: msg.content.to_s}]]
          end
        end

        # The API rejects empty and whitespace-only text blocks, so such content produces none.
        def text_blocks(text)
          (text.nil? || text.strip.empty?) ? [] : [{type: "text", text: text}]
        end

        def encode_tool_call(tool_call)
          {type: "tool_use", id: tool_call.id, name: tool_call.name, input: tool_call.arguments}
        end

        # Content blocks are validated and canonicalized to string keys upstream by
        # Rixie::Input, so this is pure wire translation (see adapter.md).
        def encode_user_content(content)
          return text_blocks(content) unless content.is_a?(Array)

          # Whitespace-only text is a wire constraint (400), not content validation,
          # so it is dropped here rather than rejected by Rixie::Input.
          content.map { |block| encode_content_block(block) }.reject { |block| block[:type] == "text" && block[:text].to_s.strip.empty? }
        end

        def encode_content_block(block)
          case block["type"]
          when "text"
            {type: "text", text: block["text"]}
          when "image"
            source = block["source"]
            unless source.is_a?(Hash)
              raise Rixie::InvalidContentError, "Unmappable image source reached adapter: #{block.inspect}."
            end

            {type: "image", source: {type: "base64", media_type: source["media_type"], data: source["data"]}}
          else
            raise Rixie::InvalidContentError, "Unmappable content block reached adapter: #{block.inspect}."
          end
        end

        def encode_tools(tools)
          tools.map do |tool|
            {name: tool.name, description: tool.description, input_schema: tool.input_schema}
          end
        end

        # Claude's structured outputs require `additionalProperties: false` on every
        # object. Rixie schemas (including Agent::Plan::PLAN_SCHEMA) are plain JSON
        # Schema that usually omit it, so it is filled in here rather than pushed
        # onto callers. An explicit `true` or subschema is overridden too: closing
        # only forbids extra keys, so the output still satisfies the caller's
        # schema, whereas keeping it would make the request fail with a 400.
        # Only subschema positions are descended into: property-name maps and
        # data-valued keywords (enum, const, default) must not be rewritten.
        def closed_schema(schema)
          return schema unless schema.is_a?(Hash)

          closed = schema.to_h { |key, value| [key, close_subschemas(key.to_s, value)] }
          return closed unless object_schema?(closed)

          closed.reject { |key, _| key.to_s == "additionalProperties" }.merge("additionalProperties" => false)
        end

        def close_subschemas(keyword, value)
          case keyword
          when "properties", "$defs", "definitions"
            value.is_a?(Hash) ? value.transform_values { |sub| closed_schema(sub) } : value
          when "items", "anyOf", "allOf", "oneOf", "prefixItems"
            value.is_a?(Array) ? value.map { |sub| closed_schema(sub) } : closed_schema(value)
          else
            value
          end
        end

        # Covers union types (`["object", "null"]`) and objects written with only
        # `properties`, which JSON Schema treats as objects without a `type`.
        def object_schema?(schema)
          type = schema["type"] || schema[:type]
          return Array(type).map(&:to_s).include?("object") unless type.nil?

          schema.key?("properties") || schema.key?(:properties)
        end

        def decode_message(message)
          text = message.content.select { |block| block.type == :text }.map(&:text).join
          tool_calls = message.content.select { |block| block.type == :tool_use }.map do |block|
            # Round-trip through JSON so tools receive string keys, as with every other adapter.
            Rixie::LLM::ToolCall.new(id: block.id, name: block.name, arguments: JSON.parse(JSON.generate(block.input)))
          end
          reasoning = message.content.select { |block| REASONING_BLOCK_TYPES.include?(block.type) }.map(&:to_h)
          usage = message.usage && {input_tokens: message.usage.input_tokens, output_tokens: message.usage.output_tokens}
          Rixie::LLM::Response.new(
            content: text.empty? ? nil : text,
            tool_calls: tool_calls,
            finish_reason: FINISH_REASONS.fetch(message.stop_reason&.to_sym) { message.stop_reason&.to_s },
            usage: usage,
            reasoning: reasoning.empty? ? nil : reasoning
          )
        end
      end
    end
  end
end
