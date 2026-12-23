# frozen_string_literal: true

require "weakref"
require "value_record/schema/introspector"

module ValueRecord
  module Schema
    class Cache
      include TableName

      Flight = Struct.new(:condition, :generation, :done, :completed, :value, :error, :owner_id, :owner_ref)
      private_constant :Flight

      # Per-transaction-frame overlay so uncommitted DDL metadata is isolated to the
      # active transaction/savepoint and never leaks into the process-wide cache.
      class TxOverlay
        attr_reader :entries, :invalidations, :cleared

        def initialize
          @entries = {}
          @invalidations = []
          @cleared = false
        end

        def store(key, metadata)
          @entries[key] = metadata
        end

        def invalidate(target_schema, target_name, all_primary_keys, target_pk)
          @entries.delete_if do |key, metadata|
            Cache.key_matches?(key, target_schema, target_name, all_primary_keys, target_pk, resolved_schema: metadata.schema)
          end
          @invalidations << [target_schema, target_name, all_primary_keys, target_pk]
        end

        def clear!
          @entries.clear
          @invalidations.clear
          @cleared = true
        end

        def invalidated?(key, resolved_schema: nil)
          return true if @cleared

          @invalidations.any? do |target_schema, target_name, all_primary_keys, target_pk|
            Cache.key_matches?(key, target_schema, target_name, all_primary_keys, target_pk, resolved_schema:)
          end
        end

        def merge_from!(child)
          if child.cleared
            clear!
          else
            child.invalidations.each do |target_schema, target_name, all_primary_keys, target_pk|
              invalidate(target_schema, target_name, all_primary_keys, target_pk)
            end
          end
          @entries.merge!(child.entries)
        end
      end
      private_constant :TxOverlay

      def self.key_matches?(key, target_schema, target_name, all_primary_keys, target_pk, resolved_schema: nil)
        key_schema, key_name, key_pk = key
        return false unless key_name == target_name
        return false unless all_primary_keys || key_pk == target_pk
        return true if target_schema.nil?

        key_schema = nil if key_schema.is_a?(Array) && key_schema.first == :search_path
        return true if key_schema == target_schema
        return false unless key_schema.nil?

        resolved_schema.nil? || resolved_schema == target_schema
      end

      def self.for_adapter(adapter, default_schema: nil)
        new(Introspector.new(adapter, default_schema:), default_schema:, adapter:)
      end

      def initialize(introspector, default_schema: nil, adapter: nil)
        @introspector = introspector
        @adapter = adapter || (introspector.instance_variable_get(:@adapter) if introspector.instance_variable_defined?(:@adapter))
        @default_schema = -default_schema.to_s unless default_schema.nil?
        @entries = {}
        @fast_entries = {}
        @entries_snapshot = nil
        @fast_snapshot = nil
        @in_flight = {}
        @generation = 0
        @mutex = Mutex.new
        @pid = Process.pid
      end

      def fetch(table_name, schema: nil, primary_key: nil)
        sp_key = current_search_path_key(table_name, schema)
        tx_stack = active_transaction_stack
        has_tx_overlays = tx_stack && tx_stack_has_overlays?(tx_stack)
        if !has_tx_overlays && sp_key.nil? && schema.nil? && primary_key.nil? && @pid == Process.pid
          fast_key = table_name.is_a?(Symbol) ? table_name.name : table_name
          if fast_key.is_a?(String)
            snap = @fast_snapshot
            if snap && (hit = snap[fast_key])
              return hit
            end

            hit = @mutex.synchronize do
              reset_on_fork!
              found = @fast_entries[fast_key]
              @fast_snapshot = @fast_entries.dup.freeze if found && @fast_snapshot.nil?
              found
            end
            return hit if hit
          end
        end

        key = normalize_key(table_name, schema, primary_key, sp_key)
        return fetch_in_transaction(tx_stack, key, sp_key, has_tx_overlays) if tx_stack

        if @pid == Process.pid
          snap = @entries_snapshot
          if snap && (hit = snap[key])
            return hit
          end
        end

        hit = @mutex.synchronize do
          reset_on_fork!
          found = @entries[key]
          @entries_snapshot = @entries.dup.freeze if found && @entries_snapshot.nil?
          found
        end
        return hit if hit

        resolved_schema, name, normalized_pk = key
        resolved_schema = nil if sp_key

        # Avoid Kernel#loop so StopIteration from a custom introspector is not swallowed.
        while true # standard:disable Style/InfiniteLoop
          flight = nil
          owner = false
          bypass_generation = nil

          Thread.handle_interrupt(Object => :never) do
            @mutex.synchronize do
              reset_on_fork!
              return @entries[key] if @entries.key?(key)

              if (existing = @in_flight[key])
                if !existing.owner_ref.weakref_alive?
                  @in_flight.delete(key)
                  existing.done = true
                  existing.condition.broadcast
                  flight = Flight.new(ConditionVariable.new, @generation, false, false, nil, nil, Fiber.current.object_id, WeakRef.new(Fiber.current))
                  @in_flight[key] = flight
                  owner = true
                elsif existing.owner_id == Fiber.current.object_id ||
                    (@introspector.respond_to?(:connection_held?) && @introspector.connection_held?)
                  # Current fiber already owns this flight or a connection; waiting would deadlock.
                  bypass_generation = @generation
                else
                  flight = existing
                  # Wait on a per-key condition with bounded slices so abandoned owners wake waiters.
                  Thread.handle_interrupt(Object => :immediate) do
                    until flight.done
                      if !flight.owner_ref.weakref_alive?
                        @in_flight.delete(key) if @in_flight[key].equal?(flight)
                        flight.done = true
                        flight.condition.broadcast
                        break
                      end
                      flight.condition.wait(@mutex, 0.05)
                    end
                  end
                  reset_on_fork!
                end
              else
                flight = Flight.new(ConditionVariable.new, @generation, false, false, nil, nil, Fiber.current.object_id, WeakRef.new(Fiber.current))
                @in_flight[key] = flight
                owner = true
              end
            end

            return execute_flight(key, resolved_schema, name, normalized_pk, flight) if owner
          end

          return fetch_direct(key, resolved_schema, name, normalized_pk, bypass_generation) unless bypass_generation.nil?
          if flight.error
            raise flight.error if flight.error.is_a?(StandardError)

            next
          end
          return flight.value if flight.completed
        end
      end

      def cached?(table_name, schema: nil, primary_key: nil)
        tx_stack = active_transaction_stack
        if tx_stack.nil?
          snap = @entries_snapshot
          if snap
            return false if snap.empty?

            key = normalize_key(table_name, schema, primary_key, current_search_path_key(table_name, schema))
            return snap.key?(key)
          end
          return false if @mutex.synchronize { @entries.empty? }

          key = normalize_key(table_name, schema, primary_key, current_search_path_key(table_name, schema))
          return @mutex.synchronize { @entries.key?(key) }
        end

        key = normalize_key(table_name, schema, primary_key, current_search_path_key(table_name, schema))
        if tx_stack_has_overlays?(tx_stack)
          tx_hit, tx_invalidated = lookup_in_transaction(tx_stack, key)
          return true if tx_hit
          return false if tx_invalidated
        end

        snap = @entries_snapshot
        return snap.key?(key) if snap

        @mutex.synchronize { @entries.key?(key) }
      end

      def invalidate(table_name, schema: nil, primary_key: :all)
        target_schema, target_name = resolve_name(table_name, schema)
        all_primary_keys = primary_key.equal?(:all)
        target_pk = normalize_primary_key(primary_key) unless all_primary_keys

        if (tx_stack = active_transaction_stack)
          overlay_for(tx_stack.last).invalidate(target_schema, target_name, all_primary_keys, target_pk)
        end

        @mutex.synchronize do
          @generation += 1
          @entries_snapshot = nil
          @fast_snapshot = nil
          @entries.delete_if do |key, metadata|
            if self.class.key_matches?(key, target_schema, target_name, all_primary_keys, target_pk, resolved_schema: metadata.schema)
              key_schema, key_name, key_pk = key
              @fast_entries.delete(key_name) if key_pk.nil? && key_schema == @default_schema
              true
            else
              false
            end
          end
          @in_flight.delete_if do |key, _|
            self.class.key_matches?(key, target_schema, target_name, all_primary_keys, target_pk)
          end
        end

        self
      end

      def reload(table_name, schema: nil, primary_key: nil)
        invalidate(table_name, schema:, primary_key:)
        fetch(table_name, schema:, primary_key:)
      end

      def clear!
        if (tx_stack = active_transaction_stack)
          overlay_for(tx_stack.last).clear!
        end

        @mutex.synchronize do
          @entries.clear
          @fast_entries.clear
          @entries_snapshot = nil
          @fast_snapshot = nil
          @in_flight.clear
          @generation += 1
        end

        self
      end

      def size
        @mutex.synchronize { @entries.size }
      end

      private

      def active_transaction_stack
        return nil unless defined?(ValueRecord::Adapter) && @adapter.is_a?(ValueRecord::Adapter)

        @adapter.transaction_schema_cache_stack
      end

      def overlay_for(frame)
        overlays = (frame.schema_cache_entries ||= {})
        overlays[object_id] ||= TxOverlay.new
      end

      def tx_stack_has_overlays?(tx_stack)
        i = tx_stack.length - 1
        while i >= 0
          return true if tx_stack[i].schema_cache_entries

          i -= 1
        end
        false
      end

      def lookup_in_transaction(tx_stack, key)
        cache_id = object_id
        tx_stack.reverse_each do |frame|
          overlays = frame.schema_cache_entries
          next unless overlays

          overlay = overlays[cache_id]
          next unless overlay

          return [overlay.entries[key], false] if overlay.entries.key?(key)
          return [nil, true] if overlay.invalidated?(key)
        end
        [nil, false]
      end

      def fetch_in_transaction(tx_stack, key, sp_key, has_tx_overlays = true)
        tx_invalidated = false
        if has_tx_overlays
          tx_hit, tx_invalidated = lookup_in_transaction(tx_stack, key)
          return tx_hit if tx_hit
        end

        unless tx_invalidated
          if @pid == Process.pid
            snap = @entries_snapshot
            if snap && (hit = snap[key])
              return hit
            end
          end
          hit = @mutex.synchronize do
            reset_on_fork!
            found = @entries[key]
            @entries_snapshot = @entries.dup.freeze if found && @entries_snapshot.nil?
            found
          end
          return hit if hit
        end

        resolved_schema, name, normalized_pk = key
        resolved_schema = nil if sp_key
        metadata = @introspector.inspect_table(name, schema: resolved_schema, primary_key: normalized_pk)
        overlay_for(tx_stack.last).store(key, metadata)
        metadata
      end

      def reset_on_fork!
        return if @pid == Process.pid

        @pid = Process.pid
        @in_flight.clear
      end

      def store_entry!(key, metadata)
        @entries[key] = metadata
        @entries_snapshot = nil
        key_schema, key_name, key_pk = key
        if key_pk.nil? && key_schema == @default_schema
          @fast_entries[key_name] = metadata
          @fast_snapshot = nil
        end
      end

      def fetch_direct(key, resolved_schema, name, normalized_pk, generation)
        metadata = @introspector.inspect_table(name, schema: resolved_schema, primary_key: normalized_pk)
        @mutex.synchronize do
          if generation == @generation && !@entries.key?(key)
            store_entry!(key, metadata)
          end
        end
        metadata
      end

      def execute_flight(key, resolved_schema, name, normalized_pk, flight)
        metadata = nil
        completed = false
        error = nil

        begin
          metadata = Thread.handle_interrupt(Object => :immediate) do
            @introspector.inspect_table(name, schema: resolved_schema, primary_key: normalized_pk)
          end
          completed = true
          metadata
        # Catch all exceptions so waiting threads are always woken and never deadlock.
        rescue Exception => e # standard:disable Lint/RescueException
          error = e
          raise
        ensure
          @mutex.synchronize do
            flight.value = metadata
            flight.completed = completed
            flight.error = error
            flight.done = true
            @in_flight.delete(key) if @in_flight[key].equal?(flight)
            # Drop stale results if invalidate/clear! ran while this catalog read was in flight.
            if completed && error.nil? && flight.generation == @generation
              store_entry!(key, metadata)
            end
            flight.condition.broadcast
          end
        end
      end

      def current_search_path_key(table_name, schema)
        return unless schema.nil? && @default_schema.nil?
        return unless @introspector.respond_to?(:search_path_key)

        name = table_name.is_a?(Symbol) ? table_name.name : table_name.to_s
        @introspector.search_path_key unless name.include?(".")
      end

      def normalize_key(table_name, schema, primary_key, sp_key)
        resolved_schema, name = resolve_name(table_name, schema)
        resolved_schema = [:search_path, sp_key].freeze if sp_key
        [resolved_schema, -name, normalize_primary_key(primary_key)].freeze
      end

      def normalize_primary_key(primary_key)
        primary_key.is_a?(String) ? primary_key.to_sym : primary_key
      end
    end
  end
end
