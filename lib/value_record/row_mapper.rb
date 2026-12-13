# frozen_string_literal: true

require "value_record/errors"
require "value_record/projection"
require "value_record/types"

module ValueRecord
  class DuplicateColumnError < Error
    attr_reader :duplicates

    def initialize(duplicates)
      @duplicates = duplicates.freeze
      super("Duplicate column labels: #{duplicates.join(", ")}")
    end
  end

  class IncompleteRecordError < Error
    attr_reader :missing_columns, :extra_columns

    def initialize(missing_columns:, extra_columns:)
      @missing_columns = missing_columns.freeze
      @extra_columns = extra_columns.freeze
      super("Record column mismatch (missing: #{missing_columns.inspect}, extra: #{extra_columns.inspect})")
    end
  end

  class RowMapper
    EMPTY_ROWS = [].freeze
    CACHE_LIMIT = 256
    private_constant :EMPTY_ROWS, :CACHE_LIMIT

    PostOp = Data.define(:kind, :name, :index, :codec, :trusted_frozen, :base_kind)
    PgReadPlan = Data.define(
      :record,
      :nfields,
      :result_field_names,
      :result_field_oids,
      :model_primary_key,
      :model_attribute_types,
      :type_map,
      :in_order,
      :names,
      :members,
      :string_names,
      :string_codecs,
      :timestamp_names,
      :timestamp_codecs,
      :date_names,
      :date_codecs,
      :other_ops,
      :ordered_ops
    )
    private_constant :PostOp, :PgReadPlan

    module PgTypeMap
      Entry = Data.define(:type_map, :c_ops_by_oid, :codecs_by_oid)
      private_constant :Entry

      DIRECT_OIDS = {
        16 => -> { ::PG::TextDecoder::Boolean.new(oid: 16) },
        20 => -> { ::PG::TextDecoder::Integer.new(oid: 20) },
        21 => -> { ::PG::TextDecoder::Integer.new(oid: 21) },
        23 => -> { ::PG::TextDecoder::Integer.new(oid: 23) },
        700 => -> { ::PG::TextDecoder::Float.new(oid: 700) },
        701 => -> { ::PG::TextDecoder::Float.new(oid: 701) }
      }.freeze
      STRING_OIDS = [25, 1043, 1042, 18, 19].freeze
      CACHE_LIMIT = 64
      private_constant :DIRECT_OIDS, :STRING_OIDS, :CACHE_LIMIT

      @mutex = Mutex.new
      @entries = {}.compare_by_identity.freeze
      @all_strings = nil

      def self.all_strings
        @all_strings ||= ::PG::TypeMapAllStrings.new.freeze
      end

      def self.for_registry(registry)
        if (entry = @entries[registry])
          return entry
        end

        @mutex.synchronize do
          if (entry = @entries[registry])
            return entry
          end

          built = build_entry(registry)
          next_entries = (@entries.size >= CACHE_LIMIT) ? {}.compare_by_identity : @entries.dup
          next_entries[registry] = built
          @entries = next_entries.freeze
          built
        end
      end

      def self.build_entry(registry)
        defaults = Types.default_registry
        type_map = ::PG::TypeMapByOid.new
        c_ops = {}
        codecs = {}

        DIRECT_OIDS.each do |oid, builder|
          default_codec = defaults.resolve_or_nil(oid:)
          next unless default_codec && registry.resolve_or_nil(oid:).equal?(default_codec)

          type_map.add_coder(builder.call)
          c_ops[oid] = :direct
          codecs[oid] = default_codec
        end

        STRING_OIDS.each do |oid|
          default_codec = defaults.resolve_or_nil(oid:)
          next unless default_codec && registry.resolve_or_nil(oid:).equal?(default_codec)

          type_map.add_coder(::PG::TextDecoder::String.new(oid:))
          c_ops[oid] = :string
          codecs[oid] = default_codec
        end

        if (date_codec = defaults.resolve_or_nil(oid: 1082)) && registry.resolve_or_nil(oid: 1082).equal?(date_codec)
          type_map.add_coder(::PG::TextDecoder::Date.new(oid: 1082))
          c_ops[1082] = :date
          codecs[1082] = date_codec
        end

        if (ts_codec = defaults.resolve_or_nil(oid: 1114)) && registry.resolve_or_nil(oid: 1114).equal?(ts_codec)
          type_map.add_coder(::PG::TextDecoder::TimestampUtc.new(oid: 1114))
          c_ops[1114] = :timestamp
          codecs[1114] = ts_codec
        end

        if (tz_codec = defaults.resolve_or_nil(oid: 1184)) && registry.resolve_or_nil(oid: 1184).equal?(tz_codec)
          type_map.add_coder(::PG::TextDecoder::TimestampWithTimeZone.new(oid: 1184))
          c_ops[1184] = :timestamp
          codecs[1184] = tz_codec
        end

        type_map.freeze
        Entry.new(type_map:, c_ops_by_oid: c_ops.freeze, codecs_by_oid: codecs.freeze)
      end
      private_class_method :build_entry
    end
    private_constant :PgTypeMap

    @mapper_mutex = Mutex.new
    @mapper_cache = {}.freeze

    def self.cached(model: nil, table_metadata: nil, registry: Types.default_registry, mode: :auto)
      key = [model&.object_id, table_metadata&.object_id, registry.object_id, mode]
      if (mapper = @mapper_cache[key]) &&
          mapper.instance_variable_get(:@model).equal?(model) &&
          mapper.instance_variable_get(:@table_metadata).equal?(table_metadata) &&
          mapper.instance_variable_get(:@registry).equal?(registry)
        return mapper
      end

      @mapper_mutex.synchronize do
        if (mapper = @mapper_cache[key]) &&
            mapper.instance_variable_get(:@model).equal?(model) &&
            mapper.instance_variable_get(:@table_metadata).equal?(table_metadata) &&
            mapper.instance_variable_get(:@registry).equal?(registry)
          return mapper
        end

        mapper = new(model:, table_metadata:, registry:, mode:)
        next_cache = (@mapper_cache.size >= CACHE_LIMIT) ? {} : @mapper_cache.dup
        next_cache[key] = mapper
        @mapper_cache = next_cache.freeze
        mapper
      end
    end

    PG_PLAN_CACHE_LIMIT = 16
    private_constant :PG_PLAN_CACHE_LIMIT

    def initialize(model: nil, table_metadata: nil, registry: Types.default_registry, mode: :auto)
      raise ArgumentError, "Invalid mapping mode: #{mode.inspect}" unless %i[auto record projection].include?(mode)
      if mode == :record && !(model && table_metadata)
        raise ArgumentError, "Record mode requires model and table_metadata"
      end

      @mode = mode
      @model = model
      @table_metadata = table_metadata
      @columns = table_metadata ? table_metadata.columns.to_h { |column| [column.name, column] }.freeze : {}.freeze
      @names = @columns.keys.freeze
      @registry = registry
      @last_pg_plan = nil
      @pg_plans = [].freeze
    end

    def map(result, persisted: true)
      record, plan = build_plan(result)
      if record
        plan_codecs = plan.transform_values(&:last)
        bind_model_schema(plan_codecs) if model_schema_needs_bind?(plan_codecs)
      end

      return EMPTY_ROWS if result.rows.empty?

      trusted_record = record && trusted_plan_for_model?(plan)
      members = trusted_record ? @model.members : nil

      result.rows.map do |row|
        attributes = {}
        plan.each do |name, (index, codec)|
          attributes[name] = codec.deserialize(row.fetch(index), field: name)
        end
        if trusted_record
          @model.send(:hydrate_trusted, attributes.freeze, persisted:, members:)
        elsif record
          @model.send(:instantiate_snapshot, attributes, persisted:)
        else
          Projection.new(attributes)
        end
      end.freeze
    end

    def map_pg_result(pg_result, persisted: true)
      unless defined?(::PG::Result) && pg_result.instance_of?(::PG::Result)
        return map(extract_fallback_result(pg_result), persisted:)
      end

      wire_encoding = pg_result.instance_variable_defined?(:@vr_wire_encoding) ? pg_result.instance_variable_get(:@vr_wire_encoding) : nil
      if wire_encoding
        return map(extract_fallback_result(pg_result, wire_encoding:), persisted:)
      end

      plan = resolve_pg_plan(pg_result)
      ntuples = pg_result.ntuples
      return EMPTY_ROWS if ntuples.zero?

      pg_result.type_map = plan.type_map
      if plan.in_order
        map_pg_in_order(pg_result, plan, persisted)
      else
        map_pg_reordered(pg_result, plan, ntuples, persisted)
      end
    end

    private

    def trusted_plan_for_model?(plan)
      return false unless @model.members == @names

      model_types = @model.attribute_types
      plan.all? do |name, (_, codec)|
        Types.trusted_builtin_codec?(codec) && (model_types[name].nil? || model_types[name].equal?(codec))
      end
    end

    def resolve_pg_plan(pg_result)
      nfields = pg_result.nfields
      cached = @last_pg_plan
      if cached && pg_plan_matches?(cached, pg_result, nfields) && !pg_plan_stale?(cached)
        return cached
      end

      plans = @pg_plans
      i = 0
      len = plans.length
      while i < len
        candidate = plans[i]
        if !candidate.equal?(cached) && pg_plan_matches?(candidate, pg_result, nfields) && !pg_plan_stale?(candidate)
          @last_pg_plan = candidate
          return candidate
        end
        i += 1
      end

      plan = build_pg_plan(pg_result, nfields)
      next_plans = [plan]
      plans.each do |existing|
        break if next_plans.length >= PG_PLAN_CACHE_LIMIT
        next if existing.nfields == plan.nfields &&
          existing.result_field_names == plan.result_field_names &&
          existing.result_field_oids == plan.result_field_oids

        next_plans << existing
      end
      @pg_plans = next_plans.freeze
      @last_pg_plan = plan
    end

    def pg_plan_stale?(plan)
      plan.record && (plan.model_primary_key != @model.primary_key || model_schema_stale?)
    end

    def pg_plan_matches?(plan, pg_result, nfields)
      return false unless plan.nfields == nfields
      return false unless plan.model_attribute_types.equal?(@model&.attribute_types)

      names = plan.result_field_names
      oids = plan.result_field_oids
      i = 0
      while i < nfields
        return false unless pg_result.ftype(i) == oids[i]
        return false unless pg_result.fname(i) == names[i]

        i += 1
      end
      true
    end

    def build_pg_plan(pg_result, nfields)
      raw_names = Array.new(nfields) { |i| pg_result.fname(i).freeze }.freeze
      oids = Array.new(nfields) { |i| pg_result.ftype(i) }.freeze
      selected = raw_names.map(&:to_sym)
      indices = {}
      duplicates = nil
      selected.each_with_index do |sym, idx|
        if indices.key?(sym)
          (duplicates ||= []) << sym.to_s unless duplicates&.include?(sym.to_s)
        else
          indices[sym] = idx
        end
      end
      raise DuplicateColumnError.new(duplicates) if duplicates

      record = map_record?(selected)
      names = record ? @names : selected.freeze
      codecs_by_name = {}
      names.each do |name|
        idx = indices.fetch(name)
        codecs_by_name[name] = codec_for(name, oids[idx])
      end

      if record && model_schema_needs_bind?(codecs_by_name)
        bind_model_schema(codecs_by_name)
      end

      type_map_entry = PgTypeMap.for_registry(@registry)
      model_types = record ? @model.attribute_types : nil
      string_names = []
      string_codecs = []
      timestamp_names = []
      timestamp_codecs = []
      date_names = []
      date_codecs = []
      other_ops = []
      ordered_ops = []

      names.each do |name|
        idx = indices.fetch(name)
        oid = oids[idx]
        codec = codecs_by_name[name]
        c_op = type_map_entry.codecs_by_oid[oid].equal?(codec) ? type_map_entry.c_ops_by_oid[oid] : nil
        base_kind = c_op || :ruby
        model_override = record && model_types[name] && !model_types[name].equal?(codec)

        if model_override
          op = PostOp.new(kind: :model_override, name:, index: idx, codec:, trusted_frozen: false, base_kind:)
          other_ops << op
          ordered_ops << op
        elsif base_kind == :direct
          ordered_ops << PostOp.new(kind: :direct, name:, index: idx, codec:, trusted_frozen: true, base_kind:)
        elsif base_kind == :string
          string_names << name
          string_codecs << codec
          ordered_ops << PostOp.new(kind: :string, name:, index: idx, codec:, trusted_frozen: true, base_kind:)
        elsif base_kind == :timestamp
          timestamp_names << name
          timestamp_codecs << codec
          ordered_ops << PostOp.new(kind: :timestamp, name:, index: idx, codec:, trusted_frozen: true, base_kind:)
        elsif base_kind == :date
          date_names << name
          date_codecs << codec
          ordered_ops << PostOp.new(kind: :date, name:, index: idx, codec:, trusted_frozen: true, base_kind:)
        else
          op = PostOp.new(
            kind: base_kind,
            name:,
            index: idx,
            codec:,
            trusted_frozen: Types.trusted_builtin_codec?(codec),
            base_kind:
          )
          other_ops << op
          ordered_ops << op
        end
      end

      members = if record
        (@model.members == names) ? @model.members : names
      else
        names
      end
      PgReadPlan.new(
        record:,
        nfields:,
        result_field_names: raw_names,
        result_field_oids: oids,
        model_primary_key: record ? @model.primary_key : nil,
        model_attribute_types: @model&.attribute_types,
        type_map: type_map_entry.type_map,
        in_order: selected == names,
        names:,
        members:,
        string_names: string_names.freeze,
        string_codecs: string_codecs.freeze,
        timestamp_names: timestamp_names.freeze,
        timestamp_codecs: timestamp_codecs.freeze,
        date_names: date_names.freeze,
        date_codecs: date_codecs.freeze,
        other_ops: other_ops.freeze,
        ordered_ops: ordered_ops.freeze
      )
    end

    def map_pg_in_order(pg_result, plan, persisted)
      pg_result.field_name_type = :symbol
      string_names = plan.string_names
      string_codecs = plan.string_codecs
      str_count = string_names.length
      timestamp_names = plan.timestamp_names
      timestamp_codecs = plan.timestamp_codecs
      ts_count = timestamp_names.length
      date_names = plan.date_names
      date_codecs = plan.date_codecs
      date_count = date_names.length
      other_ops = plan.other_ops
      other_count = other_ops.length
      is_record = plan.record
      members = plan.members
      model = @model

      rows = Array.new(pg_result.ntuples)
      row_idx = 0
      pg_result.each do |hash|
        i = 0
        while i < str_count
          col = string_names[i]
          val = hash[col]
          unless val.nil?
            if val.encoding.equal?(Encoding::UTF_8) && val.valid_encoding? && !val.include?("\0")
              val.freeze
            else
              hash[col] = string_codecs[i].deserialize(val, field: col)
            end
          end
          i += 1
        end

        i = 0
        while i < ts_count
          col = timestamp_names[i]
          val = hash[col]
          unless val.nil?
            if val.instance_of?(Time)
              val.utc.freeze
            else
              hash[col] = timestamp_codecs[i].deserialize(val, field: col)
            end
          end
          i += 1
        end

        i = 0
        while i < date_count
          col = date_names[i]
          val = hash[col]
          unless val.nil?
            if val.instance_of?(::Date)
              val.freeze
            else
              hash[col] = date_codecs[i].deserialize(val, field: col)
            end
          end
          i += 1
        end

        i = 0
        while i < other_count
          apply_pg_op(hash, other_ops[i])
          i += 1
        end

        hash.freeze
        instance = if is_record
          rec = model.allocate
          rec.send(:initialize_trusted_fast, hash, persisted, members)
          rec
        else
          proj = Projection.allocate
          proj.send(:initialize_trusted, hash, members)
          proj
        end
        rows[row_idx] = instance
        row_idx += 1
      end
      rows.freeze
    end

    def map_pg_reordered(pg_result, plan, ntuples, persisted)
      ordered_ops = plan.ordered_ops
      op_count = ordered_ops.length
      is_record = plan.record
      members = plan.members
      model = @model

      Array.new(ntuples) do |row_idx|
        hash = {}
        i = 0
        while i < op_count
          op = ordered_ops[i]
          val = pg_result.getvalue(row_idx, op.index)
          hash[op.name] = decode_pg_value(val, op)
          i += 1
        end
        hash.freeze
        if is_record
          model.send(:hydrate_trusted, hash, persisted:, members:)
        else
          Projection.send(:hydrate_trusted, hash, members)
        end
      end.freeze
    end

    def apply_pg_op(hash, op)
      name = op.name
      val = hash[name]

      case op.kind
      when :string
        return if val.nil?

        if val.encoding == Encoding::UTF_8 && val.valid_encoding? && !val.include?("\0")
          val.freeze
        else
          hash[name] = op.codec.deserialize(val, field: name)
        end
      when :timestamp
        return if val.nil?

        if val.instance_of?(Time)
          unless val.year.between?(1, 9999)
            raise Types::CastError.new(type_name: op.codec.type_name, field: name)
          end

          val.utc.freeze
        else
          hash[name] = op.codec.deserialize(val, field: name)
        end
      when :date
        return if val.nil?

        if val.instance_of?(::Date)
          unless val.year.between?(1, 9999)
            raise Types::CastError.new(type_name: op.codec.type_name, field: name)
          end

          val.freeze
        else
          hash[name] = op.codec.deserialize(val, field: name)
        end
      when :ruby
        return if val.nil? && op.trusted_frozen

        decoded = op.codec.deserialize(val, field: name)
        hash[name] = op.trusted_frozen ? decoded : ValueFreezer.freeze_copy(decoded)
      when :model_override
        decoded = decode_base_value(val, op)
        hash[name] = @model.send(:cast_and_freeze_attribute_value, name, decoded)
      end
    end

    def decode_pg_value(val, op)
      case op.kind
      when :direct
        val
      when :string, :timestamp, :date, :ruby
        decode_base_value(val, op)
      when :model_override
        decoded = decode_base_value(val, op)
        @model.send(:cast_and_freeze_attribute_value, op.name, decoded)
      end
    end

    def decode_base_value(val, op)
      case op.base_kind
      when :direct
        val
      when :string
        return nil if val.nil?
        return val.freeze if val.encoding == Encoding::UTF_8 && val.valid_encoding? && !val.include?("\0")

        op.codec.deserialize(val, field: op.name)
      when :timestamp
        return nil if val.nil?
        return val.utc.freeze if val.instance_of?(Time)

        op.codec.deserialize(val, field: op.name)
      when :date
        return nil if val.nil?
        return val.freeze if val.instance_of?(::Date)

        op.codec.deserialize(val, field: op.name)
      else
        return nil if val.nil? && op.trusted_frozen

        decoded = op.codec.deserialize(val, field: op.name)
        op.trusted_frozen ? decoded : ValueFreezer.freeze_copy(decoded)
      end
    end

    def extract_fallback_result(pg_result, wire_encoding: nil)
      if defined?(::PG::Result) && pg_result.instance_of?(::PG::Result) && defined?(::PG::TypeMapAllStrings)
        pg_result.type_map = PgTypeMap.all_strings
      end
      columns = Array.new(pg_result.nfields) do |i|
        Result::Column.new(pg_result.fname(i).freeze, pg_result.ftype(i), pg_result.fformat(i), pg_result.fmod(i))
      end
      rows = Array.new(pg_result.ntuples) do |row|
        Array.new(columns.length) do |i|
          val = pg_result.getvalue(row, i)
          (wire_encoding && val.is_a?(String)) ? val.dup.force_encoding(wire_encoding) : val
        end.freeze
      end
      Result.new(columns, rows, pg_result.cmd_tuples)
    end

    def build_plan(result)
      selected = result.columns.map(&:to_sym)
      indices = selected.each_with_index.to_h
      if indices.size != selected.size
        duplicates = selected.tally.select { |_, count| count > 1 }.keys
        raise DuplicateColumnError.new(duplicates.map(&:to_s))
      end

      record = map_record?(selected)
      names = record ? @names : selected
      plan = names.to_h do |name|
        index = indices.fetch(name)
        [name, [index, codec_for(name, result.column_types[index].oid)]]
      end
      [record, plan]
    end

    def map_record?(selected)
      return false if @mode == :projection || !@model || !@table_metadata
      return true if selected.size == @columns.size && selected.all? { |name| @columns.key?(name) }
      return false if @mode == :auto

      raise IncompleteRecordError.new(missing_columns: @names - selected, extra_columns: selected - @names)
    end

    def model_schema_stale?
      !@model.schema_loaded? || @model.members != @names ||
        (!primary_key_explicit? && @model.primary_key != @table_metadata.primary_key)
    end

    def model_schema_needs_bind?(codecs_by_name)
      return true if model_schema_stale?

      current_types = @model.attribute_types
      explicit_types = @model.respond_to?(:explicit_attribute_types) ? @model.explicit_attribute_types : {}
      codecs_by_name.any? do |name, codec|
        !explicit_types.key?(name) && !current_types[name].equal?(codec)
      end
    end

    def primary_key_explicit?
      @model.respond_to?(:primary_key_explicit?) && @model.primary_key_explicit?
    end

    def bind_model_schema(types)
      merged_types = if @model.respond_to?(:explicit_attribute_types) && !@model.explicit_attribute_types.empty?
        types.merge(@model.explicit_attribute_types.slice(*@names))
      else
        types
      end
      if primary_key_explicit?
        @model.bind_schema(@names, types: merged_types)
      else
        @model.bind_schema(@names, primary_key: @table_metadata.primary_key, types: merged_types)
      end
    end

    def codec_for(name, oid)
      column = @columns[name]
      return @registry.for_column(column) if column && column.oid == oid

      @registry.resolve!(oid:)
    end
  end
end
