# frozen_string_literal: true

module Rixie
  module Message
    System = Data.define(:content)
    User = Data.define(:content)
    # `reasoning` is adapter-owned opaque data (e.g. Claude thinking blocks) that
    # the same adapter replays on the next request; nil for providers without it.
    Assistant = Data.define(:content, :tool_calls, :reasoning) do
      def initialize(reasoning: nil, **) = super
    end
    Tool = Data.define(:tool_call_id, :content)
  end
end
