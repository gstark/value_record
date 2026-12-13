# frozen_string_literal: true

require "weakref"

module ValueRecord
  module Schema
    class Cache
      Flight = Struct.new(:condition, :generation, :done, :completed, :value, :error, :owner_id, :owner_ref)
      private_constant :Flight

      def self.for_adapter(adapter, default_schema: nil)
        new(Introspector.new(adapter, default_schema:), default_schema:)
      end

      def initialize(introspector, default_schema: nil)
        @introspector = introspector
        @default_schema = -default_schema.to_s unless default_schema.nil?
        @entries = {}
        @fast_entries = {}
        @in_flight = {}
        @generation = 0
        @mutex = Mutex.new
        @pid = Process.pid
      end

      def fetch(table_name, schema: nil, primary_key: nil)
        sp_key = current_search_path_key(table_name, schema)
        if sp_key.nil? && schema.nil? && primary_key.nil?
          fast_key = table_name.is_a?(Symbol) ? table_name.name : table_name
          if fast_key.is_a?(String)
            hit = @mutex.synchronize do
              reset_on_fork!
              @fast_entries[fast_key]
            end
            return hit if hit
          end
        end

        key = normalize_key(table_name, schema, primary_key, sp_key)
        hit = @mutex.synchronize do
          reset_on_fork!
          @entries[key]
        end
        return hit if hit

        resolved_schema, name, normalized_pk = key
        resolved_schema = nil if sp_key

        loop do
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
        return false if @mutex.synchronize { @entries.empty? }

        key = normalize_key(table_name, schema, primary_key, current_search_path_key(table_name, schema))
        @mutex.synchronize { @entries.key?(key) }
      end

      def invalidate(table_name, schema: nil, primary_key: :all)
        target_schema, target_name = resolve_name(table_name, schema)
        all_primary_keys = primary_key.equal?(:all)
        target_pk = normalize_primary_key(primary_key) unless all_primary_keys

        @mutex.synchronize do
          @generation += 1
          @entries.delete_if do |key, metadata|
            if key_matches?(key, target_schema, target_name, all_primary_keys, target_pk, resolved_schema: metadata.schema)
              key_schema, key_name, key_pk = key
              @fast_entries.delete(key_name) if key_pk.nil? && key_schema == @default_schema
              true
            else
              false
            end
          end
          @in_flight.delete_if do |key, _|
            key_matches?(key, target_schema, target_name, all_primary_keys, target_pk)
          end
        end

        self
      end

      def reload(table_name, schema: nil, primary_key: nil)
        invalidate(table_name, schema:, primary_key:)
        fetch(table_name, schema:, primary_key:)
      end

      def clear!
        @mutex.synchronize do
          @entries.clear
          @fast_entries.clear
          @in_flight.clear
          @generation += 1
        end

        self
      end

      def size
        @mutex.synchronize { @entries.size }
      end

      private

      def reset_on_fork!
        return if @pid == Process.pid

        @pid = Process.pid
        @in_flight.clear
      end

      def store_entry!(key, metadata)
        @entries[key] = metadata
        key_schema, key_name, key_pk = key
        @fast_entries[key_name] = metadata if key_pk.nil? && key_schema == @default_schema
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

      def key_matches?(key, target_schema, target_name, all_primary_keys, target_pk, resolved_schema: nil)
        key_schema, key_name, key_pk = key
        return false unless key_name == target_name
        return false unless all_primary_keys || key_pk == target_pk
        key_schema = nil if key_schema.is_a?(Array) && key_schema.first == :search_path
        return true if key_schema == target_schema
        return false unless key_schema.nil? && !target_schema.nil?

        resolved_schema.nil? || resolved_schema == target_schema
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

      def resolve_name(table_name, schema)
        name = table_name.to_s
        schema, name = name.split(".", 2) if schema.nil? && name.include?(".")
        schema = schema.nil? ? @default_schema : -schema.to_s
        if name.empty? || name.include?(".") || schema == ""
          raise ArgumentError, "Expected a table name or schema.table"
        end
        [schema, name]
      end

      def normalize_primary_key(primary_key)
        primary_key.is_a?(String) ? primary_key.to_sym : primary_key
      end
    end
  end
end
