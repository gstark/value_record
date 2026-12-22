# frozen_string_literal: true

require "value_record/types/array_codec"
require "value_record/types/boolean_codec"
require "value_record/types/codec"
require "value_record/types/date_codec"
require "value_record/types/decimal_codec"
require "value_record/types/errors"
require "value_record/types/float_codec"
require "value_record/types/integer_codec"
require "value_record/types/json_codec"
require "value_record/types/registry"
require "value_record/types/text_codec"
require "value_record/types/timestamp_tz_codec"
require "value_record/types/time_of_day_codec"
require "value_record/types/uuid_codec"
require "value_record/value_freezer"

module ValueRecord
  module Types
    SMALLINT_CODEC = IntegerCodec.new(:smallint, bits: 16)
    INTEGER_CODEC = IntegerCodec.new(:integer, bits: 32)
    BIGINT_CODEC = IntegerCodec.new(:bigint, bits: 64)
    DECIMAL_CODEC = DecimalCodec.new(:decimal)
    FLOAT_CODEC = FloatCodec.new(:float)
    TEXT_CODEC = TextCodec.new(:text)
    BOOLEAN_CODEC = BooleanCodec.new(:boolean)
    DATE_CODEC = DateCodec.new(:date)
    TIME_CODEC = TimeOfDayCodec.new(:time)
    TIMESTAMPTZ_CODEC = TimestampTzCodec.new(:timestamptz)
    TIMESTAMP_CODEC = TimestampTzCodec.new(:timestamp)
    UUID_CODEC = UuidCodec.new(:uuid)
    JSON_CODEC = JsonCodec.new(:json)
    JSONB_CODEC = JsonCodec.new(:jsonb)
    private_constant :SMALLINT_CODEC, :INTEGER_CODEC, :BIGINT_CODEC, :DECIMAL_CODEC, :FLOAT_CODEC,
      :TEXT_CODEC, :BOOLEAN_CODEC, :DATE_CODEC, :TIME_CODEC, :TIMESTAMPTZ_CODEC, :TIMESTAMP_CODEC,
      :UUID_CODEC, :JSON_CODEC, :JSONB_CODEC

    DEFAULT_REGISTRY = Registry.new
      .register(codec: SMALLINT_CODEC, type_name: %w[smallint int2], oid: 21)
      .register(codec: INTEGER_CODEC, type_name: %w[integer int4], oid: 23)
      .register(codec: BIGINT_CODEC, type_name: %w[bigint int8], oid: 20)
      .register(codec: DECIMAL_CODEC, type_name: %w[decimal numeric], oid: 1700)
      .register(codec: FLOAT_CODEC, type_name: ["float", "float4", "real", "float8", "double precision"], oid: [700, 701])
      .register(codec: TEXT_CODEC, type_name: %w[text varchar bpchar char name citext], oid: [25, 1043, 1042, 18, 19])
      .register(codec: BOOLEAN_CODEC, type_name: %w[boolean bool], oid: 16)
      .register(codec: DATE_CODEC, oid: 1082)
      .register(codec: TIME_CODEC, type_name: ["time", "time without time zone"], oid: 1083)
      .register(codec: TIMESTAMPTZ_CODEC, type_name: ["timestamptz", "timestamp with time zone"], oid: 1184)
      .register(codec: TIMESTAMP_CODEC, type_name: ["timestamp", "timestamp without time zone"], oid: 1114)
      .register(codec: UUID_CODEC, oid: 2950)
      .register(codec: JSON_CODEC, oid: 114)
      .register(codec: JSONB_CODEC, oid: 3802)
      .register(codec: ArrayCodec.new(element_codec: BOOLEAN_CODEC, type_name: :_bool), oid: 1000)
      .register(codec: ArrayCodec.new(element_codec: SMALLINT_CODEC, type_name: :_int2), oid: 1005)
      .register(codec: ArrayCodec.new(element_codec: INTEGER_CODEC, type_name: :_int4), oid: 1007)
      .register(codec: ArrayCodec.new(element_codec: BIGINT_CODEC, type_name: :_int8), oid: 1016)
      .register(codec: ArrayCodec.new(element_codec: TEXT_CODEC, type_name: :_text), oid: 1009)
      .register(codec: ArrayCodec.new(element_codec: TEXT_CODEC, type_name: :_varchar), oid: 1015)
      .register(codec: ArrayCodec.new(element_codec: TEXT_CODEC, type_name: :_bpchar), oid: 1014)
      .register(codec: ArrayCodec.new(element_codec: FLOAT_CODEC, type_name: :_float4), oid: 1021)
      .register(codec: ArrayCodec.new(element_codec: FLOAT_CODEC, type_name: :_float8), oid: 1022)
      .register(codec: ArrayCodec.new(element_codec: DECIMAL_CODEC, type_name: :_numeric), oid: 1231)
      .register(codec: ArrayCodec.new(element_codec: DATE_CODEC, type_name: :_date), oid: 1182)
      .register(codec: ArrayCodec.new(element_codec: TIME_CODEC, type_name: :_time), oid: 1183)
      .register(codec: ArrayCodec.new(element_codec: TIMESTAMP_CODEC, type_name: :_timestamp), oid: 1115)
      .register(codec: ArrayCodec.new(element_codec: TIMESTAMPTZ_CODEC, type_name: :_timestamptz), oid: 1185)
      .register(codec: ArrayCodec.new(element_codec: UUID_CODEC, type_name: :_uuid), oid: 2951)
      .register(codec: ArrayCodec.new(element_codec: JSON_CODEC, type_name: :_json), oid: 199)
      .register(codec: ArrayCodec.new(element_codec: JSONB_CODEC, type_name: :_jsonb), oid: 3807)

    BUILTIN_CODEC_CLASSES = {
      ArrayCodec => true,
      BooleanCodec => true,
      DateCodec => true,
      DecimalCodec => true,
      FloatCodec => true,
      IntegerCodec => true,
      JsonCodec => true,
      TextCodec => true,
      TimestampTzCodec => true,
      TimeOfDayCodec => true,
      UuidCodec => true
    }.freeze
    private_constant :BUILTIN_CODEC_CLASSES

    class CastOverrideCodec
      attr_reader :base_codec

      def initialize(caster, base_codec)
        @caster = caster
        @base_codec = base_codec
        @accepts_field = caster.method(:cast).parameters.any? do |type, name|
          type == :keyrest || ((type == :key || type == :keyreq) && name == :field)
        end
        freeze
      end

      def cast(value, field: nil)
        @accepts_field ? @caster.cast(value, field:) : @caster.cast(value)
      end

      def serialize(value, field: nil)
        @base_codec.serialize(cast(value, field:), field:)
      end

      def deserialize(value, field: nil)
        cast(@base_codec.deserialize(value, field:), field:)
      end

      def type_name
        if @caster.respond_to?(:type_name)
          @caster.type_name
        elsif @base_codec.respond_to?(:type_name)
          @base_codec.type_name
        else
          :unknown
        end
      end
    end
    AttributeTypeOverrideCodec = Data.define(:codec, :base_codec) do
      def cast(value, field: nil)
        Types.call_codec_method(codec, :cast, value, field:)
      end

      def serialize(value, field: nil)
        Types.call_codec_method(codec, :serialize, value, field:)
      end

      def deserialize(value, field: nil)
        Types.call_codec_method(codec, :deserialize, value, field:)
      end

      def type_name
        if codec.respond_to?(:type_name)
          codec.type_name
        elsif base_codec.respond_to?(:type_name)
          base_codec.type_name
        else
          :unknown
        end
      end

      def unboundable?(value)
        codec.respond_to?(:unboundable?) && codec.unboundable?(value)
      end
    end

    PreSerializedCodec = Data.define(:codec, :encoded_value) do
      def serialize(_value, field: nil)
        encoded_value
      end

      def unboundable?(value)
        codec.respond_to?(:unboundable?) && codec.unboundable?(value)
      end
    end
    private_constant :CastOverrideCodec, :AttributeTypeOverrideCodec, :PreSerializedCodec

    def self.default_registry
      DEFAULT_REGISTRY
    end

    # A custom codec can define returns_frozen_values? to promise deeply frozen
    # results from cast and deserialize. The library then skips its own copy.
    def self.frozen_codec?(codec)
      trusted_builtin_codec?(codec) || (codec.respond_to?(:returns_frozen_values?) && codec.returns_frozen_values?)
    end

    def self.trusted_builtin_codec?(codec)
      return false unless BUILTIN_CODEC_CLASSES.key?(codec.class)
      return BUILTIN_CODEC_CLASSES.key?(codec.element_codec.class) if codec.instance_of?(ArrayCodec)

      true
    end

    def self.array_codec?(codec)
      return true if codec.is_a?(ArrayCodec)
      return array_codec?(codec.base_codec) if codec.instance_of?(CastOverrideCodec)
      return array_codec?(codec.codec) || array_codec?(codec.base_codec) if codec.instance_of?(AttributeTypeOverrideCodec)

      false
    end

    def self.codec_for_model_column(model, column, registry, attribute_types: nil)
      override = if attribute_types
        attribute_types[column.name]
      elsif model.respond_to?(:explicit_attribute_types)
        model.explicit_attribute_types[column.name]
      end
      return registry.for_column(column) unless override
      if override.respond_to?(:serialize)
        base_codec = begin
          registry.for_column(column)
        rescue UnknownTypeError
          nil
        end
        return AttributeTypeOverrideCodec.new(codec: override, base_codec:)
      end

      CastOverrideCodec.new(override, registry.for_column(column))
    end

    def self.bind_type_for_codec(codec)
      codec.instance_of?(CastOverrideCodec) ? codec.base_codec : codec
    end

    def self.prepare_bind(codec, value, field:)
      if frozen_codec?(codec)
        return [codec.cast(value, field:), codec]
      end
      if codec.instance_of?(CastOverrideCodec)
        return [codec.cast(value, field:), codec.base_codec]
      end
      if codec.instance_of?(AttributeTypeOverrideCodec)
        inner = codec.codec
        if inner.respond_to?(:unboundable?)
          return [ValueFreezer.freeze_copy(value), codec] if inner.unboundable?(value)

          if inner.respond_to?(:cast)
            casted = call_codec_method(inner, :cast, value, field:)
            return [ValueFreezer.freeze_copy(casted), codec] if inner.unboundable?(casted)
          end
        end
        encoded = call_codec_method(inner, :serialize, value, field:)
        frozen_encoded = ValueFreezer.freeze_copy(encoded)
        coerced = if encoded.nil?
          nil
        elsif inner.respond_to?(:deserialize)
          call_codec_method(inner, :deserialize, encoded, field:)
        else
          frozen_encoded
        end
        return [coerced, PreSerializedCodec.new(codec: inner, encoded_value: frozen_encoded)]
      end

      [call_codec_method(codec, :cast, value, field:), codec]
    end

    def self.serialize_once(codec, value, field:)
      return codec.serialize(value, field:) if trusted_builtin_codec?(codec)
      return codec.serialize(value, field:) if codec.instance_of?(CastOverrideCodec)
      return call_codec_method(codec.codec, :serialize, value, field:) if codec.instance_of?(AttributeTypeOverrideCodec)

      casted = call_codec_method(codec, :cast, value, field:)
      return nil if casted.nil?

      call_codec_method(codec, :serialize, casted, field:)
    end

    def self.call_codec_method(codec, method_name, value, field:)
      if codec_accepts_field_keyword?(codec, method_name)
        codec.public_send(method_name, value, field:)
      else
        codec.public_send(method_name, value)
      end
    end

    def self.codec_accepts_field_keyword?(codec, method_name)
      codec.method(method_name).parameters.any? do |type, name|
        type == :keyrest || ((type == :key || type == :keyreq) && name == :field)
      end
    end
  end
end
