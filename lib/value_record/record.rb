# frozen_string_literal: true

require "value_record/associations/state"
require "value_record/errors"
require "value_record/value_freezer"

module ValueRecord
  class SchemaNotLoadedError < Error
  end

  class ImmutablePrimaryKeyError < Error
  end

  class RecordNotPersistedError < Error
  end

  module ColumnName
    def self.valid?(name)
      name.bytesize <= 63 && /\A[[:alnum:]_][[:alnum:]_$]*(?:[ -][[:alnum:]_$]+)*\z/.match?(name)
    end
  end
  private_constant :ColumnName

  class Record
    FIELD_NAME_PATTERN = /\A[[:alpha:]_][[:alnum:]_$]*\z/
    SIMPLE_IVAR_PATTERN = /\A[[:alpha:]_][[:alnum:]_]*\z/
    private_constant :FIELD_NAME_PATTERN, :SIMPLE_IVAR_PATTERN

    UNSPECIFIED = Object.new.freeze
    private_constant :UNSPECIFIED

    SELF_BASELINE_SENTINEL = :__vr_self_baseline
    private_constant :SELF_BASELINE_SENTINEL

    EMPTY_CHANGES = {}.freeze
    private_constant :EMPTY_CHANGES

    EMPTY_ASSOCIATIONS = {}.freeze
    private_constant :EMPTY_ASSOCIATIONS

    EMPTY_TYPES = {}.freeze
    private_constant :EMPTY_TYPES

    EMPTY_MEMBERS = [].freeze
    private_constant :EMPTY_MEMBERS

    EMPTY_EXTRA = {}.freeze
    private_constant :EMPTY_EXTRA

    Caster = Data.define(:key, :codec, :accepts_field_keyword, :trusted_frozen)
    private_constant :Caster

    SchemaLayout = Data.define(
      :id, :members, :member_index, :ivar_names, :all_simple_ivars,
      :init_method, :to_h_method, :deconstruct_method, :eq_method, :eql_method, :hash_method
    )
    PgHydrator = Data.define(:driver, :batch_method, :first_method, :raw_method)
    private_constant :SchemaLayout, :PgHydrator

    SchemaState = Data.define(
      :members, :member_index, :attribute_types, :attribute_casters,
      :schema_casters, :layout, :kw_init_method, :loaded
    )
    private_constant :SchemaState

    UNLOADED_SCHEMA_STATE = SchemaState.new(
      members: EMPTY_MEMBERS,
      member_index: EMPTY_TYPES,
      attribute_types: EMPTY_TYPES,
      attribute_casters: EMPTY_TYPES,
      schema_casters: EMPTY_MEMBERS,
      layout: nil,
      kw_init_method: nil,
      loaded: false
    )
    private_constant :UNLOADED_SCHEMA_STATE

    module AttributeAccess
      def [](key)
        sym = key.to_sym
        return nil unless @__vr_layout.member_index.key?(sym)

        send(:attribute_fetch, sym)
      end
    end
    private_constant :AttributeAccess

    class GeneratedReaders < Module
    end
    private_constant :GeneratedReaders

    @schema_mutex = Mutex.new
    @schema_state = UNLOADED_SCHEMA_STATE
    @explicit_fields = false
    @attribute_readers_module = nil
    @primary_key = :id
    @primary_key_explicit = false
    @explicit_attribute_types = EMPTY_TYPES
    @layouts_by_members = {}.freeze
    @next_layout_id = 0
    @next_kw_init_id = 0
    @pg_hydrators = {}.freeze
    @next_pg_hydrator_id = 0
    @published_layouts_count = 0
    @universal_columns = nil
    @ever_non_universal = {}
    @generated_reader_kinds = {}

    class << self
      def inherited(subclass)
        super
        subclass.send(
          :initialize_record_class_state,
          primary_key: @primary_key,
          primary_key_explicit: @primary_key_explicit,
          explicit_attribute_types: @explicit_attribute_types
        )
      end

      def members
        @schema_state.members
      end

      def schema_loaded?
        @schema_state.loaded
      end

      def primary_key(name = UNSPECIFIED)
        return @primary_key if name.equal?(UNSPECIFIED)

        self.primary_key = name
      end

      def primary_key=(name)
        normalized = normalize_primary_key(name, explicit: true)
        @schema_mutex.synchronize do
          @primary_key = normalized
          @primary_key_explicit = true
        end
        ModelConfiguration.bump_config_epoch! if defined?(ModelConfiguration)
      end

      def primary_key_explicit?
        @primary_key_explicit
      end

      def attribute_types(types = UNSPECIFIED)
        return @schema_state.attribute_types if types.equal?(UNSPECIFIED)

        self.attribute_types = types
      end

      def attribute_types=(types)
        normalized = normalize_attribute_types(types)
        @schema_mutex.synchronize do
          current = @schema_state
          @explicit_attribute_types = normalized
          @schema_state = build_schema_state_locked(
            members: current.members,
            member_index: current.member_index,
            attribute_types: normalized,
            layout: current.layout,
            loaded: current.loaded
          )
        end
      end

      attr_reader :explicit_attribute_types

      def fields(*names, primary_key: UNSPECIFIED, types: UNSPECIFIED)
        raise ArgumentError, "schema requires a non-empty list of field names" if names.empty?

        @schema_mutex.synchronize do
          bind_schema_locked(names, primary_key: primary_key, types: types, explicit: true)
        end
      end

      def bind_schema(columns, primary_key: UNSPECIFIED, types: UNSPECIFIED)
        @schema_mutex.synchronize do
          bind_schema_locked(columns, primary_key: primary_key, types: types, explicit: false)
        end
      end

      def new(*positional, **keyword)
        state = @schema_state
        unless state.loaded
          label = name || inspect
          raise SchemaNotLoadedError, "schema not loaded for #{label}; bind schema or declare fields"
        end

        if !positional.empty?
          raise ArgumentError, "cannot mix positional and keyword arguments" unless keyword.empty?
          unless positional.length == state.members.length
            raise ArgumentError, "wrong number of arguments (given #{positional.length}, expected #{state.members.length})"
          end

          return build_new_positional_record(positional, state)
        end

        build_new_keyword_record(keyword, state)
      end

      private

      def initialize_record_class_state(primary_key: :id, primary_key_explicit: false, explicit_attribute_types: EMPTY_TYPES)
        @schema_mutex = Mutex.new
        @explicit_fields = false
        @attribute_readers_module = nil
        @primary_key = primary_key
        @primary_key_explicit = primary_key_explicit
        @explicit_attribute_types = explicit_attribute_types
        @layouts_by_members = {}.freeze
        @next_layout_id = 0
        @next_kw_init_id = 0
        @pg_hydrators = {}.freeze
        @next_pg_hydrator_id = 0
        @published_layouts_count = 0
        @universal_columns = nil
        @ever_non_universal = {}
        @generated_reader_kinds = {}
        @schema_state = if explicit_attribute_types.empty?
          UNLOADED_SCHEMA_STATE
        else
          build_schema_state_locked(
            members: EMPTY_MEMBERS,
            member_index: EMPTY_TYPES,
            attribute_types: explicit_attribute_types,
            layout: nil,
            loaded: false
          )
        end
      end

      def simple_ivar_column?(sym)
        str = sym.name
        SIMPLE_IVAR_PATTERN.match?(str) && !str.start_with?("__vr_")
      end

      def bind_schema_locked(columns, primary_key:, types:, explicit:)
        normalized = normalize_field_names(columns)
        normalized.each { |name| validate_declared_name!(name) } if explicit
        resolved_primary_key = primary_key.equal?(UNSPECIFIED) ? @primary_key : normalize_primary_key(primary_key, explicit: explicit)
        resolved_types = if types.equal?(UNSPECIFIED)
          @schema_state.attribute_types.slice(*normalized).freeze
        else
          normalize_attribute_types(types)
        end
        layout = register_layout_locked(normalized)
        next_state = build_schema_state_locked(
          members: normalized,
          member_index: layout.member_index,
          attribute_types: resolved_types,
          layout:,
          loaded: true
        )

        # Update readers before publishing @schema_state so lock-free readers
        # never observe a loaded schema with missing readers or stale casters.
        sync_attribute_readers(normalized)

        pk_changed = (@primary_key != resolved_primary_key) || (explicit && !primary_key.equal?(UNSPECIFIED) && !@primary_key_explicit)
        @primary_key = resolved_primary_key
        if explicit
          @explicit_fields = true
          @primary_key_explicit = true unless primary_key.equal?(UNSPECIFIED)
          @explicit_attribute_types = resolved_types unless types.equal?(UNSPECIFIED)
        end
        @schema_state = next_state
        ModelConfiguration.bump_config_epoch! if pk_changed && defined?(ModelConfiguration)
        normalized
      end

      def layout_for_members(columns)
        cached = @layouts_by_members[columns]
        return cached if cached

        @schema_mutex.synchronize do
          register_layout_locked(columns)
        end
      end

      def register_layout_locked(columns)
        frozen_cols = columns.frozen? ? columns : columns.dup.freeze
        if (existing = @layouts_by_members[frozen_cols])
          return existing
        end

        layout_id = (@next_layout_id += 1)
        member_index = {}
        ivar_names = Array.new(frozen_cols.length)
        all_simple = true
        frozen_cols.each_with_index do |col, idx|
          member_index[col] = idx
          if simple_ivar_column?(col)
            ivar_names[idx] = :"@#{col.name}"
          else
            ivar_names[idx] = nil
            all_simple = false
          end
        end
        member_index.freeze
        ivar_names.freeze

        update_universal_columns_locked(member_index)

        mod = attribute_readers_module
        init_method = nil
        to_h_method = nil
        deconstruct_method = nil
        eq_method = nil
        eql_method = nil
        hash_method = nil
        if all_simple
          init_method = :"__vr_init_#{layout_id}"
          to_h_method = :"__vr_to_h_#{layout_id}"
          deconstruct_method = :"__vr_deconstruct_#{layout_id}"
          eq_method = :"__vr_eq_#{layout_id}"
          eql_method = :"__vr_eql_#{layout_id}"
          hash_method = :"__vr_hash_#{layout_id}"
          compile_layout_methods_locked(mod, layout_id, frozen_cols, ivar_names)
        end

        layout = SchemaLayout.new(
          id: layout_id,
          members: frozen_cols,
          member_index:,
          ivar_names:,
          all_simple_ivars: all_simple,
          init_method:,
          to_h_method:,
          deconstruct_method:,
          eq_method:,
          eql_method:,
          hash_method:
        )
        next_map = @layouts_by_members.dup
        next_map[frozen_cols] = layout
        @layouts_by_members = next_map.freeze
        layout
      end

      def update_universal_columns_locked(member_index)
        if @published_layouts_count == 0
          @universal_columns = member_index.keys.each_with_object({}) { |col, h| h[col] = true }
          @published_layouts_count = 1
          return
        end

        @published_layouts_count += 1
        demoted = nil
        @universal_columns.each_key do |col|
          next if member_index.key?(col)

          (demoted ||= []) << col
        end
        if demoted
          mod = @attribute_readers_module
          demoted.each do |col|
            @universal_columns.delete(col)
            @ever_non_universal[col] = true
            if mod && @generated_reader_kinds[col] == :ivar
              define_guarded_reader_locked(mod, col)
            end
          end
        end
        member_index.each_key do |col|
          @ever_non_universal[col] = true unless @universal_columns.key?(col)
        end
      end

      def compile_layout_methods_locked(mod, layout_id, cols, ivar_names)
        assigns = ivar_names.each_with_index.map { |ivar, i| "#{ivar} = values[#{i}]" }.join("\n          ")
        to_h_pairs = cols.each_with_index.map { |col, i| "#{col.inspect} => #{ivar_names[i]}" }.join(", ")
        deconstruct_list = ivar_names.join(", ")
        eq_checks = ivar_names.map do |ivar|
          "ValueEquality.equal?(#{ivar}, other.instance_variable_get(#{ivar.inspect}))"
        end.join(" && ")
        eql_checks = ivar_names.map do |ivar|
          "ValueEquality.eql?(#{ivar}, other.instance_variable_get(#{ivar.inspect}))"
        end.join(" && ")
        hash_lines = cols.each_with_index.map do |col, i|
          "acc ^= [#{col.inspect}, ValueEquality.hash_value(#{ivar_names[i]})].hash"
        end.join("\n          ")

        mod.module_eval(<<~RUBY, __FILE__, __LINE__ + 1)
          # frozen_string_literal: true
          private def __vr_init_#{layout_id}(values, layout, persisted, loaded_associations)
            @__vr_layout = layout
            @__vr_baseline = persisted ? self : nil
            @__vr_persisted = persisted
            @__vr_loaded_associations = loaded_associations
            #{assigns}
            freeze
          end

          private def __vr_to_h_#{layout_id}
            {#{to_h_pairs}}.freeze
          end

          private def __vr_deconstruct_#{layout_id}
            [#{deconstruct_list}].freeze
          end

          private def __vr_eq_#{layout_id}(other)
            #{eq_checks.empty? ? "true" : eq_checks}
          end

          private def __vr_eql_#{layout_id}(other)
            #{eql_checks.empty? ? "true" : eql_checks}
          end

          private def __vr_hash_#{layout_id}
            acc = [::Hash, #{cols.length}, false].hash
            #{hash_lines}
            [self.class, acc].hash
          end
        RUBY
      end

      def build_schema_state_locked(members:, member_index:, attribute_types:, layout:, loaded:)
        casters_by_key = {}
        attribute_types.each do |key, codec|
          casters_by_key[key] = build_caster(key, codec)
        end
        attribute_casters = casters_by_key.empty? ? EMPTY_TYPES : casters_by_key.freeze

        schema_casters = if members.empty?
          EMPTY_MEMBERS
        else
          members.map do |key|
            attribute_casters[key] || Caster.new(key: key, codec: nil, accepts_field_keyword: false, trusted_frozen: false)
          end.freeze
        end

        kw_init_method = if loaded && layout&.all_simple_ivars
          compile_kw_init_method_locked(layout, schema_casters)
        end

        SchemaState.new(
          members: members,
          member_index: member_index,
          attribute_types: attribute_types,
          attribute_casters: attribute_casters,
          schema_casters: schema_casters,
          layout: layout,
          kw_init_method: kw_init_method,
          loaded: loaded
        )
      end

      def compile_kw_init_method_locked(layout, schema_casters)
        kw_id = (@next_kw_init_id += 1)
        mod = attribute_readers_module
        cols = layout.members
        ivars = layout.ivar_names
        lines = []
        cols.each_with_index do |col, i|
          ivar = ivars[i]
          caster = schema_casters[i]
          codec = caster.codec
          key_lit = col.inspect
          if codec.nil?
            lines << "val = keyword.fetch(#{key_lit}, nil)"
            lines << "#{ivar} = (val.nil? || val.equal?(true) || val.equal?(false) || val.is_a?(Integer) || val.is_a?(Float) || val.is_a?(Symbol)) ? val : ValueFreezer.freeze_copy(val)"
          elsif caster.trusted_frozen
            lines << "val = keyword.fetch(#{key_lit}, nil)"
            if defined?(Types::TextCodec) && codec.instance_of?(Types::TextCodec)
              lines << "#{ivar} = if val.nil?"
              lines << "  nil"
              lines << "elsif val.instance_of?(::String) && val.frozen? && val.encoding.equal?(::Encoding::UTF_8) && val.valid_encoding? && !val.include?(\"\\0\")"
              lines << "  val"
              lines << "else"
              lines << "  casters[#{i}].codec.cast(val, field: #{key_lit})"
              lines << "end"
            elsif defined?(Types::BooleanCodec) && codec.instance_of?(Types::BooleanCodec)
              lines << "#{ivar} = (val.nil? || val.equal?(true) || val.equal?(false)) ? val : casters[#{i}].codec.cast(val, field: #{key_lit})"
            elsif defined?(Types::IntegerCodec) && codec.instance_of?(Types::IntegerCodec)
              lines << "#{ivar} = val.nil? ? nil : casters[#{i}].codec.cast(val, field: #{key_lit})"
            else
              lines << "#{ivar} = val.nil? ? nil : casters[#{i}].codec.cast(val, field: #{key_lit})"
            end
          else
            lines << "#{ivar} = self.class.send(:cast_and_freeze_with_caster, casters[#{i}], keyword.fetch(#{key_lit}, nil))"
          end
        end

        method_name = :"__vr_kw_init_#{kw_id}"
        mod.module_eval(<<~RUBY, __FILE__, __LINE__ + 1)
          # frozen_string_literal: true
          private def #{method_name}(keyword, casters, layout)
            @__vr_layout = layout
            @__vr_baseline = nil
            @__vr_persisted = false
            @__vr_loaded_associations = EMPTY_ASSOCIATIONS
            #{lines.join("\n            ")}
            freeze
          end
        RUBY
        method_name
      end

      def build_caster(key, codec)
        trusted = defined?(Types) && Types.respond_to?(:trusted_builtin_codec?) && Types.trusted_builtin_codec?(codec)
        accepts_field = trusted || codec_accepts_field_keyword?(codec)
        Caster.new(key: key, codec: codec, accepts_field_keyword: accepts_field, trusted_frozen: trusted)
      end

      def build_new_positional_record(positional, state)
        casters = state.schema_casters
        len = casters.length
        layout = state.layout
        if layout.all_simple_ivars
          values = Array.new(len)
          i = 0
          while i < len
            caster = casters[i]
            val = positional[i]
            values[i] = (val.nil? && caster.trusted_frozen) ? nil : cast_and_freeze_with_caster(caster, val)
            i += 1
          end
          rec = allocate
          rec.send(layout.init_method, values, layout, false, EMPTY_ASSOCIATIONS)
          return rec
        end

        attrs = {}
        i = 0
        while i < len
          caster = casters[i]
          attrs[caster.key] = cast_and_freeze_with_caster(caster, positional[i])
          i += 1
        end
        allocate_record_from_hash(attrs.freeze, baseline: nil, persisted: false, layout:)
      end

      def build_new_keyword_record(keyword, state)
        unless keyword.empty?
          member_index = state.member_index
          unknown = nil
          keyword.each_key do |key|
            next if member_index.key?(key)

            (unknown ||= []) << key
          end
          if unknown
            raise ArgumentError, "unknown attribute#{"s" if unknown.length > 1}: #{unknown.map(&:inspect).join(", ")}"
          end
        end

        if (kw_init = state.kw_init_method)
          rec = allocate
          rec.send(kw_init, keyword, state.schema_casters, state.layout)
          return rec
        end

        attrs = {}
        casters = state.schema_casters
        i = 0
        len = casters.length
        while i < len
          caster = casters[i]
          key = caster.key
          attrs[key] = cast_and_freeze_with_caster(caster, keyword.fetch(key, nil))
          i += 1
        end
        allocate_record_from_hash(attrs.freeze, baseline: nil, persisted: false, layout: state.layout)
      end

      def cast_and_freeze_with_caster(caster, value)
        codec = caster.codec
        if codec
          cast = caster.accepts_field_keyword ? codec.cast(value, field: caster.key) : codec.cast(value)
          caster.trusted_frozen ? cast : ValueFreezer.freeze_copy(cast)
        else
          ValueFreezer.freeze_copy(value)
        end
      end

      def normalize_attribute_types(types)
        return EMPTY_TYPES if types.nil?
        raise ArgumentError, "attribute types must be a Hash (got #{types.class})" unless types.is_a?(Hash)

        normalized = {}
        types.each do |key, codec|
          sym = normalize_field_name(key)
          raise ArgumentError, "duplicate attribute type: #{sym.inspect}" if normalized.key?(sym)
          raise ArgumentError, "attribute type for #{sym.inspect} must respond to #cast" unless codec.respond_to?(:cast)

          normalized[sym] = codec
        end

        normalized.freeze
      end

      def cast_attributes(attributes)
        casters = @schema_state.attribute_casters
        return attributes if casters.empty?

        cast = {}
        attributes.each do |key, value|
          caster = casters[key]
          cast[key] = caster ? cast_with_caster(caster, value) : value
        end
        cast
      end

      def cast_attribute_value(key, value)
        caster = @schema_state.attribute_casters[key]
        return value unless caster

        cast_with_caster(caster, value)
      end

      def cast_with_caster(caster, value)
        if caster.accepts_field_keyword
          caster.codec.cast(value, field: caster.key)
        else
          caster.codec.cast(value)
        end
      end

      def compile_pg_hydrator_for(layout, ordered_ops)
        sig = [layout.id, ordered_ops.map { |op| [op.index, op.kind] }]
        cached = @pg_hydrators[sig]
        return cached if cached

        @schema_mutex.synchronize do
          cached = @pg_hydrators[sig]
          return cached if cached

          hid = (@next_pg_hydrator_id += 1)
          mod = attribute_readers_module
          ivars = layout.ivar_names
          row_lines = []
          raw_lines = []
          ordered_ops.each_with_index do |op, i|
            ivar = ivars[i]
            col_idx = op.index
            name_lit = op.name.inspect
            case op.kind
            when :direct
              row_lines << "#{ivar} = pg_result.getvalue(row_idx, #{col_idx})"
            when :string
              row_lines << "v = pg_result.getvalue(row_idx, #{col_idx})"
              row_lines << "#{ivar} = if v.nil?"
              row_lines << "  nil"
              row_lines << "elsif v.encoding.equal?(::Encoding::UTF_8) && v.valid_encoding? && !v.include?(\"\\0\")"
              row_lines << "  v.freeze"
              row_lines << "else"
              row_lines << "  ops[#{i}].codec.deserialize(v, field: #{name_lit})"
              row_lines << "end"

              raw_lines << "v = row[#{col_idx}]"
              raw_lines << "unless v.nil?"
              raw_lines << "  if v.encoding.equal?(::Encoding::UTF_8) && v.valid_encoding? && !v.include?(\"\\0\")"
              raw_lines << "    v.freeze"
              raw_lines << "  else"
              raw_lines << "    row[#{col_idx}] = ops[#{i}].codec.deserialize(v, field: #{name_lit})"
              raw_lines << "  end"
              raw_lines << "end"
            when :timestamp
              row_lines << "v = pg_result.getvalue(row_idx, #{col_idx})"
              row_lines << "#{ivar} = if v.nil?"
              row_lines << "  nil"
              row_lines << "elsif v.instance_of?(::Time)"
              row_lines << "  u = v.utc"
              row_lines << "  u.year.between?(-4712, 294_276) ? u.freeze : ops[#{i}].codec.cast(u, field: #{name_lit})"
              row_lines << "else"
              row_lines << "  mapper.send(:decode_temporal, v, ops[#{i}].codec, #{name_lit})"
              row_lines << "end"

              raw_lines << "v = row[#{col_idx}]"
              raw_lines << "unless v.nil?"
              raw_lines << "  if v.instance_of?(::Time)"
              raw_lines << "    u = v.utc"
              raw_lines << "    row[#{col_idx}] = u.year.between?(-4712, 294_276) ? u.freeze : ops[#{i}].codec.cast(u, field: #{name_lit})"
              raw_lines << "  else"
              raw_lines << "    row[#{col_idx}] = mapper.send(:decode_temporal, v, ops[#{i}].codec, #{name_lit})"
              raw_lines << "  end"
              raw_lines << "end"
            when :date
              row_lines << "v = pg_result.getvalue(row_idx, #{col_idx})"
              row_lines << "#{ivar} = if v.nil?"
              row_lines << "  nil"
              row_lines << "elsif v.instance_of?(::Date)"
              row_lines << "  (v.start == ::Date::GREGORIAN && v.year.between?(-4712, 5_874_897)) ? v.freeze : ops[#{i}].codec.cast(v, field: #{name_lit})"
              row_lines << "else"
              row_lines << "  mapper.send(:decode_temporal, v, ops[#{i}].codec, #{name_lit})"
              row_lines << "end"

              raw_lines << "v = row[#{col_idx}]"
              raw_lines << "unless v.nil?"
              raw_lines << "  if v.instance_of?(::Date)"
              raw_lines << "    row[#{col_idx}] = (v.start == ::Date::GREGORIAN && v.year.between?(-4712, 5_874_897)) ? v.freeze : ops[#{i}].codec.cast(v, field: #{name_lit})"
              raw_lines << "  else"
              raw_lines << "    row[#{col_idx}] = mapper.send(:decode_temporal, v, ops[#{i}].codec, #{name_lit})"
              raw_lines << "  end"
              raw_lines << "end"
            else
              row_lines << "#{ivar} = mapper.send(:decode_pg_value, pg_result.getvalue(row_idx, #{col_idx}), ops[#{i}])"
              raw_lines << "row[#{col_idx}] = mapper.send(:decode_pg_value, row[#{col_idx}], ops[#{i}])"
            end
          end

          row_method = :"__vr_pg_row_#{hid}"
          batch_method = :"__vr_pg_batch_#{hid}"
          first_method = :"__vr_pg_first_#{hid}"
          raw_method = :"__vr_pg_raw_#{hid}"
          mod.module_eval(<<~RUBY, __FILE__, __LINE__ + 1)
            # frozen_string_literal: true
            protected def #{row_method}(pg_result, row_idx, layout, persisted, mapper, ops)
              @__vr_layout = layout
              @__vr_baseline = persisted ? self : nil
              @__vr_persisted = persisted
              @__vr_loaded_associations = EMPTY_ASSOCIATIONS
              #{row_lines.join("\n              ")}
              freeze
            end

            protected def #{batch_method}(pg_result, layout, persisted, mapper, ops)
              ntuples = pg_result.ntuples
              rows = ::Array.new(ntuples)
              klass = self.class
              row_idx = 0
              while row_idx < ntuples
                rec = klass.allocate
                rec.#{row_method}(pg_result, row_idx, layout, persisted, mapper, ops)
                rows[row_idx] = rec
                row_idx += 1
              end
              rows.freeze
            end

            protected def #{first_method}(pg_result, layout, persisted, mapper, ops)
              rec = self.class.allocate
              rec.#{row_method}(pg_result, 0, layout, persisted, mapper, ops)
              rec
            end

            protected def #{raw_method}(pg_result, mapper, ops)
              raw_rows = ::Array.new(pg_result.ntuples)
              row_idx = 0
              pg_result.each_row do |row|
                #{raw_lines.join("\n                ")}
                raw_rows[row_idx] = row
                row_idx += 1
              end
              raw_rows
            end
          RUBY

          hydrator = PgHydrator.new(
            driver: allocate.freeze,
            batch_method:,
            first_method:,
            raw_method:
          )
          next_map = @pg_hydrators.dup
          next_map[sig.freeze] = hydrator
          @pg_hydrators = next_map.freeze
          hydrator
        end
      end

      def cast_and_freeze_attribute_value(key, value)
        caster = @schema_state.attribute_casters[key]
        return ValueFreezer.freeze_copy(value) unless caster

        if caster.trusted_frozen
          return nil if value.nil?

          codec = caster.codec
          if defined?(Types::TextCodec) && codec.instance_of?(Types::TextCodec) &&
              value.instance_of?(::String) && value.frozen? &&
              value.encoding.equal?(::Encoding::UTF_8) && value.valid_encoding? && !value.include?("\0")
            return value
          elsif defined?(Types::BooleanCodec) && codec.instance_of?(Types::BooleanCodec) &&
              (value.equal?(true) || value.equal?(false))
            return value
          end
        end

        cast_and_freeze_with_caster(caster, value)
      end

      def codec_accepts_field_keyword?(codec)
        codec.method(:cast).parameters.any? do |type, name|
          type == :keyrest || ((type == :key || type == :keyreq) && name == :field)
        end
      end

      def normalize_primary_key(name, explicit:)
        return nil if name.nil? || name == false

        key = normalize_field_name(name)
        validate_declared_name!(key) if explicit
        key
      end

      def validate_declared_name!(name)
        raise ArgumentError, "invalid field name: #{name.inspect}" unless FIELD_NAME_PATTERN.match?(name)
      end

      def normalize_field_name(column)
        unless column.is_a?(Symbol) || column.is_a?(String)
          raise ArgumentError, "invalid field name: #{column.inspect} (expected Symbol or String)"
        end

        name_str = column.to_s
        raise ArgumentError, "invalid field name: #{column.inspect}" unless ColumnName.valid?(name_str)

        name_str.to_sym
      end

      def normalize_field_names(columns)
        raise ArgumentError, "schema requires an Array of field names" unless columns.is_a?(Array)

        seen = {}
        columns.map do |column|
          sym = normalize_field_name(column)
          raise ArgumentError, "duplicate field name: #{sym.inspect}" if seen.key?(sym)

          seen[sym] = true
          sym
        end.freeze
      end

      def allocate_record_from_hash(attributes, baseline:, persisted:, loaded_associations: EMPTY_ASSOCIATIONS, layout: nil, members: nil)
        resolved_layout = layout || layout_for_members(members || attributes.keys)
        instance = allocate
        instance.send(:initialize_record_from_hash, attributes, baseline, persisted, loaded_associations, resolved_layout)
        instance
      end

      def hydrate_trusted(attributes, persisted: true, loaded_associations: EMPTY_ASSOCIATIONS, members: nil)
        resolved_members = members || @schema_state.members
        layout = layout_for_members(resolved_members)
        allocate_record_from_hash(
          attributes,
          baseline: persisted ? SELF_BASELINE_SENTINEL : nil,
          persisted: persisted,
          loaded_associations: loaded_associations,
          layout: layout
        )
      end

      def hydrate_values_fast(values, layout, persisted: true, loaded_associations: EMPTY_ASSOCIATIONS)
        rec = allocate
        rec.send(layout.init_method, values, layout, persisted, loaded_associations)
        rec
      end

      def with_loaded_associations(record, loaded_map)
        validate_record_instance!(record)
        loaded = Associations::State.merge(self, record.instance_variable_get(:@__vr_loaded_associations), loaded_map)
        copy = record.dup
        copy.send(:set_loaded_associations_and_freeze, loaded, record)
        copy
      end

      def with_trusted_loaded_associations(record, loaded_map)
        copy = record.dup
        copy.send(:set_loaded_associations_and_freeze, loaded_map, record)
        copy
      end

      def from_read_row(attributes)
        normalized = normalize_snapshot_attributes(attributes)
        keys = normalized.keys
        bind_inferred_schema(keys)
        layout = layout_for_members(keys)
        allocate_record_from_hash(normalized, baseline: SELF_BASELINE_SENTINEL, persisted: true, layout:)
      end

      def from_write_row(record, returned_attributes)
        validate_record_instance!(record)
        unless returned_attributes.is_a?(Hash) && !returned_attributes.empty?
          raise ArgumentError, "returned row attributes must be a non-empty Hash"
        end

        from_read_row(returned_attributes)
      end

      def rebaseline_unchanged(record)
        validate_record_instance!(record)
        raise RecordNotPersistedError, "cannot update an unsaved #{name || inspect}" unless record.persisted?
        raise ArgumentError, "record has unsaved changes" if record.changed?

        baseline = record.instance_variable_get(:@__vr_baseline)
        if baseline.equal?(record) && record.instance_variable_get(:@__vr_loaded_associations).empty?
          return record
        end

        clean_baseline = baseline.is_a?(Record) ? baseline : nil
        if clean_baseline && clean_baseline.instance_variable_get(:@__vr_layout).equal?(record.instance_variable_get(:@__vr_layout))
          copy = clean_baseline.dup
          copy.send(:rebaseline_clean_and_freeze, clean_baseline)
          return copy
        end

        if baseline.is_a?(Hash)
          layout = record.instance_variable_get(:@__vr_layout)
          return allocate_record_from_hash(baseline, baseline: SELF_BASELINE_SENTINEL, persisted: true, layout:)
        end

        copy = record.dup
        copy.send(:rebaseline_clean_and_freeze, copy)
        copy
      end

      def validate_record_instance!(record)
        return if record.instance_of?(self)

        raise TypeError, "expected #{name || inspect}, got #{record.class}"
      end

      def instantiate_snapshot(attributes, baseline: UNSPECIFIED, persisted: true)
        return from_read_row(attributes) if baseline.equal?(UNSPECIFIED) && persisted

        normalized = normalize_snapshot_attributes(attributes)
        keys = normalized.keys
        bind_inferred_schema(keys)
        layout = layout_for_members(keys)

        resolved_baseline = if baseline.equal?(UNSPECIFIED) || baseline.nil?
          nil
        elsif baseline.is_a?(Record)
          baseline
        else
          normalize_snapshot_attributes(baseline)
        end

        allocate_record_from_hash(normalized, baseline: resolved_baseline, persisted: !!persisted, layout:)
      end

      def bind_inferred_schema(columns)
        return if @explicit_fields
        state = @schema_state
        return if state.loaded && state.members == columns

        @schema_mutex.synchronize do
          return if @explicit_fields
          current = @schema_state
          return if current.loaded && current.members == columns

          bind_schema_locked(columns, primary_key: UNSPECIFIED, types: UNSPECIFIED, explicit: false)
        end
      end

      def normalize_snapshot_attributes(attributes)
        unless attributes.is_a?(Hash) && !attributes.empty?
          raise ArgumentError, "expected a non-empty Hash of attributes"
        end

        symbolized = {}
        attributes.each do |key, value|
          sym = normalize_field_name(key)
          raise ArgumentError, "duplicate attribute: #{sym.inspect}" if symbolized.key?(sym)

          symbolized[sym] = value
        end

        ValueFreezer.freeze_attributes(cast_attributes(symbolized))
      end

      def attribute_readers_module
        return @attribute_readers_module if @attribute_readers_module

        # Readers live in an included module so domain methods defined on the
        # model class take precedence and live schema changes never touch them.
        @attribute_readers_module = GeneratedReaders.new
        include(@attribute_readers_module)

        @attribute_readers_module
      end

      def sync_attribute_readers(columns)
        mod = attribute_readers_module
        # Expose indexed access when a column cannot use ordinary reader syntax.
        mod.include(AttributeAccess) unless columns.all? { |name| FIELD_NAME_PATTERN.match?(name) }
        existing = mod.public_instance_methods(false)

        (existing - columns).each do |removed_key|
          mod.remove_method(removed_key) if mod.method_defined?(removed_key, false)
          @generated_reader_kinds.delete(removed_key)
        end

        (columns - existing).each do |added_key|
          # Keep Record and Object protocol methods intact; shadowed columns stay readable via to_h.
          next if reserved_reader?(added_key)

          if simple_ivar_column?(added_key) && @universal_columns&.key?(added_key) && !@ever_non_universal.key?(added_key)
            mod.attr_reader(added_key)
            @generated_reader_kinds[added_key] = :ivar
          elsif simple_ivar_column?(added_key)
            define_guarded_reader_locked(mod, added_key)
          else
            define_extra_reader_locked(mod, added_key)
          end
        end
      end

      def define_guarded_reader_locked(mod, col)
        mod.remove_method(col) if mod.method_defined?(col, false)
        mod.module_eval(<<~RUBY, __FILE__, __LINE__ + 1)
          # frozen_string_literal: true
          def #{col.name}
            return @#{col.name} if defined?(@#{col.name})

            ::Kernel.raise ::NoMethodError, "undefined method '#{col.name}' for an instance of \#{self.class}"
          end
        RUBY
        @generated_reader_kinds[col] = :guarded
      end

      def define_extra_reader_locked(mod, col)
        mod.remove_method(col) if mod.method_defined?(col, false)
        mod.define_method(col) do
          extra = @__vr_extra
          if extra&.key?(col)
            extra[col]
          else
            ::Kernel.raise ::NoMethodError, "undefined method '#{col}' for an instance of #{self.class}"
          end
        end
        @generated_reader_kinds[col] = :extra
      end

      def reserved_reader?(name)
        RESERVED_READERS.key?(name)
      end
    end

    def members
      @__vr_layout.members
    end

    def loaded_associations
      @__vr_loaded_associations
    end

    def changes
      return EMPTY_CHANGES unless @__vr_persisted && @__vr_baseline
      return EMPTY_CHANGES if @__vr_baseline.equal?(self)

      compute_changes_hash
    end

    def association_loaded?(name)
      @__vr_loaded_associations.key?(Associations::State.reflection!(self.class, name).name)
    end

    def association(name)
      reflection = Associations::State.reflection!(self.class, name)
      @__vr_loaded_associations.fetch(reflection.name) do
        ::Kernel.raise Associations::AssociationNotLoadedError, "association #{reflection.name.inspect} is not loaded on #{self.class}"
      end
    end

    def persisted?
      @__vr_persisted
    end

    def new_record?
      !@__vr_persisted
    end

    def with(**updates)
      return self if updates.empty?

      layout = @__vr_layout
      if updates.size == 1 && layout.all_simple_ivars
        key = nil
        value = nil
        updates.each do |k, v|
          key = k
          value = v
        end
        sym = normalize_attribute_key(key)
        idx = layout.member_index[sym]
        ivar = layout.ivar_names[idx]
        current_val = instance_variable_get(ivar)
        new_val = if same_attribute_value?(value, current_val)
          current_val
        else
          self.class.send(:cast_and_freeze_attribute_value, sym, value)
        end

        if @__vr_persisted
          pk = self.class.primary_key
          if pk && sym.equal?(pk) && baseline_key?(pk) && !same_attribute_value?(new_val, baseline_value(pk))
            ::Kernel.raise ImmutablePrimaryKeyError, "cannot change primary key #{pk.inspect} on a persisted #{self.class}"
          end
        end

        loaded = if @__vr_loaded_associations.empty?
          EMPTY_ASSOCIATIONS
        else
          Associations::State.after_single_update(self.class, @__vr_loaded_associations, sym, current_val, new_val)
        end

        copy = dup
        copy.send(:apply_single_with_update, ivar, new_val, loaded, @__vr_baseline)
        return copy
      end

      normalized = {}
      updates.each do |key, value|
        sym = normalize_attribute_key(key)
        if normalized.key?(sym)
          ::Kernel.raise ::ArgumentError, "duplicate attribute: #{sym.inspect}"
        end

        current_val = attribute_fetch(sym)
        normalized[sym] = if same_attribute_value?(value, current_val)
          current_val
        else
          self.class.send(:cast_and_freeze_attribute_value, sym, value)
        end
      end

      if @__vr_persisted
        pk = self.class.primary_key
        if pk && normalized.key?(pk) && baseline_key?(pk) && !same_attribute_value?(normalized[pk], baseline_value(pk))
          ::Kernel.raise ImmutablePrimaryKeyError, "cannot change primary key #{pk.inspect} on a persisted #{self.class}"
        end
      end

      loaded = if @__vr_loaded_associations.empty?
        EMPTY_ASSOCIATIONS
      else
        Associations::State.after_update(self.class, @__vr_loaded_associations, to_h, normalized)
      end

      copy = dup
      copy.send(:apply_multi_with_updates, normalized, loaded, self)
      copy
    end

    def changed?(attribute = nil)
      if attribute.nil?
        return false unless @__vr_persisted && @__vr_baseline
        return false if @__vr_baseline.equal?(self)

        return any_attribute_changed?
      end

      sym = normalize_attribute_key(attribute)
      return false unless @__vr_persisted && @__vr_baseline
      return false if @__vr_baseline.equal?(self)

      !baseline_key?(sym) || !same_attribute_value?(attribute_fetch(sym), baseline_value(sym))
    end

    def to_h(&block)
      h = build_attributes_hash
      return ValueFreezer.freeze_copy(h.to_h(&block)) if block

      h
    end

    def deconstruct
      layout = @__vr_layout
      return send(layout.deconstruct_method) if layout.all_simple_ivars

      cols = layout.members
      Array.new(cols.length) { |i| attribute_fetch_by_index(layout, i) }.freeze
    end

    def deconstruct_keys(keys)
      h = build_attributes_hash
      return h if keys.nil?
      unless keys.is_a?(Array)
        ::Kernel.raise ::TypeError, "wrong argument type #{keys.class} (expected Array or nil)"
      end

      h.slice(*keys).freeze
    end

    def hash
      layout = @__vr_layout
      return send(layout.hash_method) if layout.all_simple_ivars

      ValueEquality.attributes_hash(self.class, build_attributes_hash)
    end

    def ==(other)
      # History and loaded associations do not contribute to value equality.
      return false unless other.instance_of?(self.class)

      layout = @__vr_layout
      if layout.all_simple_ivars && layout.equal?(other.instance_variable_get(:@__vr_layout))
        return send(layout.eq_method, other)
      end

      ValueEquality.attributes_equal?(build_attributes_hash, other.to_h)
    end

    def eql?(other)
      return false unless other.instance_of?(self.class)

      layout = @__vr_layout
      if layout.all_simple_ivars && layout.equal?(other.instance_variable_get(:@__vr_layout))
        return send(layout.eql_method, other)
      end

      ValueEquality.attributes_eql?(build_attributes_hash, other.to_h)
    end

    def inspect
      label = self.class.name || self.class.inspect
      layout = @__vr_layout
      cols = layout.members
      pairs = Array.new(cols.length) { |i| "#{cols[i]}=#{attribute_fetch_by_index(layout, i).inspect}" }
      pairs << "loaded_associations=#{@__vr_loaded_associations.keys.inspect}" unless @__vr_loaded_associations.empty?
      pairs.empty? ? "#<#{label}>" : "#<#{label} #{pairs.join(", ")}>"
    end
    alias_method :to_s, :inspect

    def respond_to?(method_name, include_all = false)
      if method_name.is_a?(Symbol) || method_name.is_a?(String)
        sym = method_name.to_sym
        if self.class.method_defined?(sym)
          begin
            if self.class.instance_method(sym).owner.is_a?(GeneratedReaders)
              return @__vr_layout.member_index.key?(sym)
            end
          rescue ::NameError
            # A concurrent schema rebind dropped the generated reader; fall through.
          end
        end
      end

      super
    end

    private

    def marshal_dump
      bl = if @__vr_baseline.equal?(self)
        SELF_BASELINE_SENTINEL
      elsif @__vr_baseline.is_a?(Record)
        @__vr_baseline.to_h
      else
        @__vr_baseline
      end
      [build_attributes_hash, bl, @__vr_persisted, @__vr_loaded_associations, @__vr_layout.members]
    end

    def marshal_load(state)
      unless state.is_a?(Array) && state.length == 5
        raise ArgumentError, "invalid marshaled #{self.class} state"
      end

      deep_freeze_unmarshaled(state)
      attrs, baseline, persisted, loaded_associations, members = state
      layout = self.class.send(:layout_for_members, members || attrs.keys)
      initialize_record_from_hash(attrs, baseline, persisted, loaded_associations, layout)
    end

    def deep_freeze_unmarshaled(value, visited = {}.compare_by_identity)
      return value if value.nil? || value.equal?(true) || value.equal?(false) || value.is_a?(Numeric) || value.is_a?(Symbol)
      return value if visited.key?(value)

      visited[value] = true
      case value
      when Array
        value.each { |item| deep_freeze_unmarshaled(item, visited) }
      when Hash
        default = Hash.instance_method(:default).bind_call(value)
        deep_freeze_unmarshaled(default, visited) unless default.nil?
        value.each do |k, v|
          deep_freeze_unmarshaled(k, visited)
          deep_freeze_unmarshaled(v, visited)
        end
      when Range
        deep_freeze_unmarshaled(value.begin, visited)
        deep_freeze_unmarshaled(value.end, visited)
      when Struct
        Struct.instance_method(:each).bind_call(value) { |item| deep_freeze_unmarshaled(item, visited) }
      when ::Data
        ::Data.instance_method(:to_h).bind_call(value).each_value { |item| deep_freeze_unmarshaled(item, visited) }
      else
        if defined?(::Set) && value.is_a?(::Set)
          value.each { |item| deep_freeze_unmarshaled(item, visited) }
        end
      end

      Kernel.instance_method(:instance_variables).bind_call(value).each do |ivar|
        deep_freeze_unmarshaled(Kernel.instance_method(:instance_variable_get).bind_call(value, ivar), visited)
      end
      Kernel.instance_method(:freeze).bind_call(value) unless value.frozen?
      value
    end

    def method_missing(method_name, *args, **kwargs, &block)
      if @__vr_layout.member_index.key?(method_name)
        unless args.empty? && kwargs.empty?
          given = args.length + (kwargs.empty? ? 0 : 1)
          ::Kernel.raise ::ArgumentError, "wrong number of arguments (given #{given}, expected 0)"
        end

        return attribute_fetch(method_name)
      end

      super
    end

    def respond_to_missing?(method_name, include_private = false)
      @__vr_layout.member_index.key?(method_name) || super
    end

    def initialize_record_from_hash(attributes, baseline, persisted, loaded_associations, layout)
      @__vr_layout = layout
      @__vr_baseline = baseline.equal?(SELF_BASELINE_SENTINEL) ? self : baseline
      @__vr_persisted = persisted
      @__vr_loaded_associations = loaded_associations

      cols = layout.members
      ivars = layout.ivar_names
      extra = nil
      i = 0
      len = cols.length
      while i < len
        col = cols[i]
        val = attributes[col]
        ivar = ivars[i]
        if ivar
          instance_variable_set(ivar, val)
        else
          (extra ||= {})[col] = val
        end
        i += 1
      end
      @__vr_extra = extra.freeze if extra
      freeze
    end

    def set_loaded_associations_and_freeze(loaded_map, original)
      @__vr_loaded_associations = loaded_map
      @__vr_baseline = original.instance_variable_get(:@__vr_baseline)
      freeze
    end

    def rebaseline_clean_and_freeze(clean_source)
      @__vr_loaded_associations = EMPTY_ASSOCIATIONS
      @__vr_baseline = clean_source.equal?(self) ? self : clean_source
      freeze
    end

    def apply_single_with_update(ivar, new_val, loaded, baseline)
      @__vr_baseline = baseline
      @__vr_loaded_associations = loaded
      instance_variable_set(ivar, new_val)
      freeze
    end

    def apply_multi_with_updates(normalized, loaded, original)
      @__vr_baseline = original.instance_variable_get(:@__vr_baseline)
      @__vr_loaded_associations = loaded
      layout = @__vr_layout
      ivars = layout.ivar_names
      member_index = layout.member_index
      next_extra = nil
      normalized.each do |sym, val|
        ivar = ivars[member_index[sym]]
        if ivar
          instance_variable_set(ivar, val)
        else
          next_extra ||= (@__vr_extra ? @__vr_extra.dup : {})
          next_extra[sym] = val
        end
      end
      @__vr_extra = next_extra.freeze if next_extra
      freeze
    end

    def build_attributes_hash
      layout = @__vr_layout
      return send(layout.to_h_method) if layout.all_simple_ivars

      cols = layout.members
      ivars = layout.ivar_names
      extra = @__vr_extra
      result = {}
      i = 0
      len = cols.length
      while i < len
        col = cols[i]
        ivar = ivars[i]
        result[col] = ivar ? instance_variable_get(ivar) : extra[col]
        i += 1
      end
      result.freeze
    end

    def attribute_fetch(sym)
      layout = @__vr_layout
      idx = layout.member_index[sym]
      ::Kernel.raise ::KeyError, "key not found: #{sym.inspect}" if idx.nil?

      ivar = layout.ivar_names[idx]
      ivar ? instance_variable_get(ivar) : @__vr_extra[sym]
    end

    def attribute_fetch_by_index(layout, idx)
      ivar = layout.ivar_names[idx]
      ivar ? instance_variable_get(ivar) : @__vr_extra[layout.members[idx]]
    end

    def baseline_key?(sym)
      bl = @__vr_baseline
      return false if bl.nil?
      return bl.instance_variable_get(:@__vr_layout).member_index.key?(sym) if bl.is_a?(Record)

      bl.key?(sym)
    end

    def baseline_value(sym)
      bl = @__vr_baseline
      return nil if bl.nil?
      return bl.send(:attribute_fetch, sym) if bl.is_a?(Record)

      bl[sym]
    end

    def baseline_fetch_or_nil(sym)
      bl = @__vr_baseline
      return nil if bl.nil?
      if bl.is_a?(Record)
        layout = bl.instance_variable_get(:@__vr_layout)
        idx = layout.member_index[sym]
        return nil if idx.nil?

        ivar = layout.ivar_names[idx]
        return ivar ? bl.instance_variable_get(ivar) : bl.instance_variable_get(:@__vr_extra)[sym]
      end

      bl.fetch(sym, nil)
    end

    def baseline_to_h
      bl = @__vr_baseline
      return nil if bl.nil?
      return bl.to_h if bl.is_a?(Record)

      bl
    end

    def normalize_attribute_key(key)
      sym = case key
      when Symbol
        key
      when String
        key.to_sym
      end

      return sym if sym && @__vr_layout.member_index.key?(sym)

      ::Kernel.raise ::ArgumentError, "unknown attribute: #{key.inspect}"
    end

    def compute_changes_hash
      layout = @__vr_layout
      cols = layout.members
      ivars = layout.ivar_names
      extra = @__vr_extra
      bl = @__vr_baseline
      bl_is_record = bl.is_a?(Record)
      same_layout = bl_is_record && bl.instance_variable_get(:@__vr_layout).equal?(layout)

      diff = nil
      i = 0
      len = cols.length
      while i < len
        col = cols[i]
        ivar = ivars[i]
        current = ivar ? instance_variable_get(ivar) : extra[col]
        if same_layout
          prev = ivar ? bl.instance_variable_get(ivar) : bl.instance_variable_get(:@__vr_extra)[col]
          unless same_attribute_value?(current, prev)
            (diff ||= {})[col] = [prev, current].freeze
          end
        elsif bl_is_record
          if !baseline_key?(col) || !same_attribute_value?(current, prev = baseline_value(col))
            (diff ||= {})[col] = [baseline_key?(col) ? prev : nil, current].freeze
          end
        elsif !bl.key?(col) || !same_attribute_value?(current, prev = bl[col])
          (diff ||= {})[col] = [bl[col], current].freeze
        end
        i += 1
      end

      diff ? diff.freeze : EMPTY_CHANGES
    end

    def any_attribute_changed?
      layout = @__vr_layout
      cols = layout.members
      ivars = layout.ivar_names
      extra = @__vr_extra
      bl = @__vr_baseline
      bl_is_record = bl.is_a?(Record)
      same_layout = bl_is_record && bl.instance_variable_get(:@__vr_layout).equal?(layout)

      i = 0
      len = cols.length
      while i < len
        col = cols[i]
        ivar = ivars[i]
        current = ivar ? instance_variable_get(ivar) : extra[col]
        if same_layout
          prev = ivar ? bl.instance_variable_get(ivar) : bl.instance_variable_get(:@__vr_extra)[col]
          return true unless same_attribute_value?(current, prev)
        elsif bl_is_record
          return true if !baseline_key?(col) || !same_attribute_value?(current, baseline_value(col))
        elsif !bl.key?(col) || !same_attribute_value?(current, bl[col])
          return true
        end
        i += 1
      end
      false
    end

    def same_attribute_value?(current, previous)
      ValueEquality.eql?(current, previous)
    end

    RESERVED_KERNEL_METHODS = %i[
      abort at_exit autoload autoload? binding block_given? caller caller_locations
      catch eval exec exit exit! fail fork format lambda load loop proc raise
      require require_relative spawn sprintf syscall system throw trap warn
    ].freeze
    private_constant :RESERVED_KERNEL_METHODS

    RESERVED_READERS = (
      Object.public_instance_methods(true) +
      instance_methods(false) +
      private_instance_methods(false) +
      RESERVED_KERNEL_METHODS
    ).each_with_object({}) { |name, hash| hash[name] = true }.freeze
    private_constant :RESERVED_READERS
  end
end
