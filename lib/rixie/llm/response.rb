# frozen_string_literal: true

module Rixie
  module LLM
    # `reasoning` is opaque provider data that only the producing adapter
    # interprets (e.g. Claude thinking blocks); nil for providers without it.
    Response = Data.define(:content, :tool_calls, :finish_reason, :usage, :reasoning) do
      def initialize(reasoning: nil, **) = super

      def self.from_openai_wire(raw)
        choices = raw["choices"] || []
        choice = choices.first || {}
        message = choice["message"] || {}
        tool_calls = (message["tool_calls"] || []).map { |tc| LLM::ToolCall.from_openai_wire(tc) }
        usage_raw = raw["usage"]
        usage = usage_raw ? {input_tokens: usage_raw["prompt_tokens"], output_tokens: usage_raw["completion_tokens"]} : nil
        new(content: message["content"], tool_calls: tool_calls, finish_reason: choice["finish_reason"], usage: usage)
      end

      def has_tool_calls?
        tool_calls.any?
      end
    end
  end
end
