# frozen_string_literal: true

require "value_record/types/boolean_codec"
require "value_record/types/codec"
require "value_record/types/date_codec"
require "value_record/types/decimal_codec"
require "value_record/types/errors"
require "value_record/types/float_codec"
require "value_record/types/integer_codec"
require "value_record/types/registry"
require "value_record/types/text_codec"
require "value_record/types/timestamp_tz_codec"
require "value_record/types/uuid_codec"

module ValueRecord
  module Types
    DEFAULT_REGISTRY = Registry.new
      .register(codec: IntegerCodec.new(:smallint, bits: 16), type_name: %w[smallint int2], oid: 21)
      .register(codec: IntegerCodec.new(:integer, bits: 32), type_name: %w[integer int4], oid: 23)
      .register(codec: IntegerCodec.new(:bigint, bits: 64), type_name: %w[bigint int8], oid: 20)
      .register(codec: DecimalCodec.new(:decimal), type_name: %w[decimal numeric], oid: 1700)
      .register(codec: FloatCodec.new(:float), type_name: ["float", "float4", "real", "float8", "double precision"], oid: [700, 701])
      .register(codec: TextCodec.new(:text), type_name: %w[text varchar bpchar char name citext], oid: [25, 1043, 1042, 18, 19])
      .register(codec: BooleanCodec.new(:boolean), type_name: %w[boolean bool], oid: 16)
      .register(codec: DateCodec.new(:date), oid: 1082)
      .register(codec: TimestampTzCodec.new(:timestamptz), type_name: ["timestamptz", "timestamp with time zone"], oid: 1184)
      .register(codec: TimestampTzCodec.new(:timestamp), type_name: ["timestamp", "timestamp without time zone"], oid: 1114)
      .register(codec: UuidCodec.new(:uuid), oid: 2950)

    def self.default_registry
      DEFAULT_REGISTRY
    end
  end
end
