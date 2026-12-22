# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Codecs that return frozen values" do
  let(:adapter) { ValueRecord::Adapter.from_connection(connection) }
  let(:connection) { TestSupport::TestDatabase.connect }

  before(:context) { TestSupport::TestDatabase.ensure_database! }
  before { connection.exec("CREATE TEMPORARY TABLE codec_samples (id integer PRIMARY KEY, data jsonb)") }
  after { connection.close }

  def model_with(codec)
    Class.new(ValueRecord::Record).tap do |klass|
      klass.table_name = :codec_samples
      klass.adapter = adapter
      klass.type_registry = ValueRecord::Types.default_registry.register(codec:, oid: 3802)
    end
  end

  def codec_class(declares_frozen:, value:)
    Class.new(ValueRecord::Types::JsonCodec) do
      define_method(:deserialize) { |_raw, field: nil| value }
      define_method(:returns_frozen_values?) { declares_frozen }
    end
  end

  it "keeps the value of a codec that declares it, and copies the value of one that does not" do
    value = {"a" => ["b"].freeze}.freeze
    connection.exec("INSERT INTO codec_samples VALUES (1, '{}')")

    trusting = model_with(codec_class(declares_frozen: true, value:).new(:jsonb))
    copying = model_with(codec_class(declares_frozen: false, value:).new(:jsonb))

    expect(trusting.find(1).data).to equal(value)
    expect(trusting.pluck(:data).first).to equal(value)
    expect(copying.find(1).data).to eq(value)
    expect(copying.find(1).data).not_to equal(value)
  end

  it "returns a deeply frozen document from the built-in JSON codec" do
    data = ValueRecord::Types::JsonCodec.new(:jsonb).deserialize('{"a":[{"b":"text","c":1.5,"d":null}],"e":12345678901234567890.123456789}')
    nested = data.fetch("a").first

    expect([data, data.keys.first, data.fetch("a"), nested, nested.fetch("b"), data.fetch("e")]).to all(be_frozen)
    expect(nested).to eq("b" => "text", "c" => 1.5, "d" => nil)
    expect(data.fetch("e")).to eq(BigDecimal("12345678901234567890.123456789"))
  end

  it "reads the text of a backslash and u0000, which is not a NUL character" do
    text = "a\\u0000b"
    connection.exec_params("INSERT INTO codec_samples VALUES (1, $1)", [JSON.generate({"text" => text})])

    expect(model_with(ValueRecord::Types::JsonCodec.new(:jsonb)).find(1).data).to eq("text" => text)
  end
end
