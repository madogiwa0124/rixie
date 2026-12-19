# frozen_string_literal: true

# Minimal stub of the anthropic gem for testing purposes.
module Anthropic
  module Errors
    class Error < StandardError; end
  end

  class Client
    def initialize(api_key:, base_url: nil, timeout: nil)
      @api_key = api_key
      @base_url = base_url
    end

    def messages
      Messages.new
    end

    class Messages
      def create(**)
        nil
      end

      def stream(**)
        nil
      end
    end
  end
end
