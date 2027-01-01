# frozen_string_literal: true

require "test_helper"

class ResolverTest < Minitest::Test
  Resolver = Rixie::LLM::Client::Resolver

  def test_resolves_builtin_openai_provider
    adapter = Resolver.resolve(model: "gpt-4o", provider: "openai")
    assert_instance_of Rixie::LLM::Adapter::OpenAI, adapter
  end

  def test_resolves_builtin_anthropic_provider_and_forwards_parallel_tool_calls
    adapter = Resolver.resolve(model: "claude-opus-5-5", provider: "anthropic", parallel_tool_calls: false)
    assert_instance_of Rixie::LLM::Adapter::Anthropic, adapter
    assert_equal false, adapter.instance_variable_get(:@parallel_tool_calls)
  end

  def test_anthropic_provider_prefers_anthropic_api_key_and_falls_back_to_claude_api_key
    api_key = Resolver::BUILTIN_PROVIDERS["anthropic"][:api_key]
    with_env("ANTHROPIC_API_KEY" => nil, "CLAUDE_API_KEY" => "claude-key") do
      assert_equal "claude-key", api_key.call
    end
    with_env("ANTHROPIC_API_KEY" => "anthropic-key", "CLAUDE_API_KEY" => "claude-key") do
      assert_equal "anthropic-key", api_key.call
    end
    with_env("ANTHROPIC_API_KEY" => "", "CLAUDE_API_KEY" => "claude-key") do
      assert_equal "claude-key", api_key.call
    end
  end

  def test_parallel_tool_calls_is_forwarded_to_openai_subclass_with_keyrest_initialize
    require "rixie/llm/adapter/openai"
    subclass = Class.new(Rixie::LLM::Adapter::OpenAI) do
      def initialize(**opts) = super
    end
    Rixie.configure { |config| config.register_provider("openai_sub", adapter: subclass, base_url: "http://localhost", api_key: "k") }

    adapter = Resolver.resolve(model: "m", provider: "openai_sub", parallel_tool_calls: false)
    assert_equal false, adapter.instance_variable_get(:@parallel_tool_calls)
  end

  def test_parallel_tool_calls_is_not_forwarded_to_adapters_that_do_not_declare_it
    captured = nil
    adapter_class = Class.new do
      define_method(:initialize) { |**params| captured = params }
    end
    Rixie.configure { |config| config.register_provider("no_parallel", adapter: adapter_class, base_url: nil, api_key: "k") }

    Resolver.resolve(model: "m", provider: "no_parallel", parallel_tool_calls: true)
    refute captured.key?(:parallel_tool_calls)
  end

  def test_resolves_custom_provider_registered_via_config
    Rixie.configure do |config|
      config.register_provider("test_provider",
        adapter: Rixie::LLM::Adapter::Dummy,
        base_url: "http://localhost",
        api_key: "test")
    end

    adapter = Resolver.resolve(model: "test-model", provider: "test_provider")
    assert_instance_of Rixie::LLM::Adapter::Dummy, adapter
  end

  def test_custom_provider_takes_precedence_over_builtin
    Rixie.configure do |config|
      config.register_provider("openai",
        adapter: Rixie::LLM::Adapter::Dummy,
        base_url: "https://my-proxy.internal/v1",
        api_key: "custom")
    end

    adapter = Resolver.resolve(model: "gpt-4o", provider: "openai")
    assert_instance_of Rixie::LLM::Adapter::Dummy, adapter
  end

  def test_raises_no_provider_error_when_no_provider_and_no_default
    assert_raises(Rixie::NoProviderError) do
      Resolver.resolve(model: "gpt-4o")
    end
  end

  def test_raises_unknown_provider_error_for_unknown_name
    assert_raises(Rixie::UnknownProviderError) do
      Resolver.resolve(model: "gpt-4o", provider: "nonexistent")
    end
  end

  def test_raises_no_provider_error_when_provider_is_nil
    assert_raises(Rixie::NoProviderError) do
      Resolver.resolve(model: "gpt-4o", provider: nil)
    end
  end

  def test_threads_adapter_options_into_adapter_construction
    captured = nil
    capturing_adapter = Class.new do
      define_method(:initialize) { |**kwargs| captured = kwargs }
    end
    Rixie.configure do |config|
      config.register_provider("capturing",
        adapter: capturing_adapter,
        base_url: "http://localhost",
        api_key: "test",
        adapter_options: {null_content_fallback: true})
    end

    Resolver.resolve(model: "m", provider: "capturing")
    assert_equal true, captured[:null_content_fallback]
  end

  # Resolved params (model, base_url, api_key, ...) must win over a conflicting
  # key accidentally present in adapter_options — adapter_options only adds new
  # adapter-specific kwargs, it must not be able to override core resolution.
  def test_resolved_params_take_precedence_over_conflicting_adapter_options
    captured = nil
    capturing_adapter = Class.new do
      define_method(:initialize) { |**kwargs| captured = kwargs }
    end
    Rixie.configure do |config|
      config.register_provider("capturing2",
        adapter: capturing_adapter,
        base_url: "http://localhost",
        api_key: "test",
        adapter_options: {model: "should-be-overridden"})
    end

    Resolver.resolve(model: "actual-model", provider: "capturing2")
    assert_equal "actual-model", captured[:model]
  end

  # Regression: resolving a custom adapter class with parallel_tool_calls set must not
  # reference Adapter::OpenAI when that constant has never been loaded (lazy require).
  def test_custom_adapter_class_resolves_when_openai_adapter_is_not_loaded
    Rixie.configure do |config|
      config.register_provider("custom_class",
        adapter: Rixie::LLM::Adapter::Dummy,
        base_url: "http://localhost",
        api_key: "test")
    end

    openai = Rixie::LLM::Adapter.send(:remove_const, :OpenAI) if defined?(Rixie::LLM::Adapter::OpenAI)
    adapter = Resolver.resolve(model: "m", provider: "custom_class", parallel_tool_calls: true)
    assert_instance_of Rixie::LLM::Adapter::Dummy, adapter
  ensure
    Rixie::LLM::Adapter.const_set(:OpenAI, openai) if openai
  end

  private

  def with_env(vars)
    original = vars.keys.to_h { |key| [key, ENV[key]] }
    vars.each { |key, value| ENV[key] = value }
    yield
  ensure
    original.each { |key, value| ENV[key] = value }
  end
end
