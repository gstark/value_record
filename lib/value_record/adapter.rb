# frozen_string_literal: true

require "weakref"
require "value_record/write_support"

module ValueRecord
  class Adapter
    DEFAULT_PREPARED_STATEMENT_LIMIT = 1000
    EMPTY_BINDS = [].freeze
    SPECIAL_FLOATS = {"Infinity" => Float::INFINITY, "-Infinity" => -Float::INFINITY, "NaN" => Float::NAN}.freeze
    SEARCH_PATH_SQL_PATTERN = /\b(?:search_path|reset\s+all|discard\s+all)\b/i
    CACHED_PLAN_ERROR_PATTERN = /cached plan must not change result type/i
    PARAMETER_LIMIT_ERROR_PATTERN = /number of parameters must be between/i
    CONSTRAINT_NAME_PATTERN = /\A[\p{L}\p{M}\p{N}_$ -]+\z/
    RETRYABLE_PREPARED_CATEGORIES = %i[select schema].freeze
    SELECT_SQL_PATTERN = /\A\s*SELECT\b/i
    Transaction = Struct.new(:rollback_only, :savepoint_count, :connection, :pid, :thread, :search_path_touched,
      :backend_pid, :schema_cache_entries, :after_commit_blocks, :after_rollback_blocks)
    TxMarker = Data.define(:frame_ref, :provider_id, :poisoned)
    private_constant :TxMarker
    SAVEPOINT_MUTEX = Mutex.new
    @next_savepoint_id = 0

    def self.next_savepoint_name
      id = SAVEPOINT_MUTEX.synchronize { @next_savepoint_id += 1 }
      "value_record_sp_#{id}"
    end
    BEGIN_SQL = {
      nil => "BEGIN",
      :read_committed => "BEGIN ISOLATION LEVEL READ COMMITTED",
      :repeatable_read => "BEGIN ISOLATION LEVEL REPEATABLE READ",
      :serializable => "BEGIN ISOLATION LEVEL SERIALIZABLE"
    }.freeze

    class PreparedStatementCache
      PREFIX_MUTEX = Mutex.new
      @next_prefix = 0

      def self.next_prefix
        PREFIX_MUTEX.synchronize { @next_prefix += 1 }
      end

      Entry = Struct.new(:name, :touches_search_path)
      private_constant :Entry

      def initialize(limit)
        @limit = limit
        @lru_threshold = limit / 2
        @prefix = self.class.next_prefix
        @statements = {}
        @pending_deallocations = []
        @counter = 0
      end

      def lookup(sql)
        entry = @statements[sql]
        return nil unless entry

        if @statements.size > @lru_threshold
          @statements.delete(sql)
          @statements[sql] = entry
        end
        entry
      end

      def prepare(connection, sql)
        flush_pending_deallocations(connection)
        evict_if_full(connection)

        @counter += 1
        name = "vr_#{@prefix}_#{@counter}".freeze
        res = connection.prepare(name, sql)
        entry = Entry.new(name, SEARCH_PATH_SQL_PATTERN.match?(sql))
        @statements[sql.frozen? ? sql : -sql] = entry
      ensure
        res.clear if res.respond_to?(:clear)
      end

      def invalidate(connection, sql)
        entry = @statements.delete(sql)
        return unless entry

        deallocate_or_queue(connection, entry.name)
      end

      def clear_on_connection(connection, in_transaction: false)
        return if @statements.empty? && @pending_deallocations.empty?
        return unless can_deallocate?(connection)
        return if !in_transaction && connection.transaction_status != ::PG::PQTRANS_IDLE

        names = @pending_deallocations + @statements.values.map(&:name)
        @pending_deallocations.clear
        @statements.clear
        names.each { |name| safe_deallocate(connection, name) }
      end

      def flush_pending_deallocations(connection)
        return if @pending_deallocations.empty?
        return unless can_deallocate?(connection)

        @pending_deallocations.each { |name| safe_deallocate(connection, name) }
        @pending_deallocations.clear
      end

      private

      def evict_if_full(connection)
        return if @statements.size < @limit

        oldest_sql, oldest_entry = @statements.shift
        return unless oldest_sql

        deallocate_or_queue(connection, oldest_entry.name)
      end

      def can_deallocate?(connection)
        return false if connection.finished?

        status = connection.transaction_status
        status == ::PG::PQTRANS_IDLE || status == ::PG::PQTRANS_INTRANS
      end

      def deallocate_or_queue(connection, name)
        if can_deallocate?(connection)
          safe_deallocate(connection, name)
        else
          @pending_deallocations << name
        end
      end

      def safe_deallocate(connection, name)
        if connection.transaction_status == ::PG::PQTRANS_INTRANS
          sp = "__vr_dealloc_#{@prefix}_#{@counter}"
          connection.exec("SAVEPOINT #{sp}")&.clear
          begin
            connection.exec("DEALLOCATE #{name}")&.clear
            connection.exec("RELEASE SAVEPOINT #{sp}")&.clear
          rescue ::PG::Error
            begin
              connection.exec("ROLLBACK TO SAVEPOINT #{sp}")&.clear
              connection.exec("RELEASE SAVEPOINT #{sp}")&.clear
            rescue ::PG::Error
              nil
            end
          end
        else
          connection.exec("DEALLOCATE #{name}")&.clear
        end
      rescue ::PG::Error
        nil
      end
    end

    module PgTypeMaps
      @all_strings = nil

      def self.all_strings
        @all_strings ||= ::PG::TypeMapAllStrings.new.freeze
      end
    end
    ConnectionState = Struct.new(:prepared_cache, :float_checked, :search_path_state)
    private_constant :DEFAULT_PREPARED_STATEMENT_LIMIT, :EMPTY_BINDS, :SPECIAL_FLOATS, :Transaction, :BEGIN_SQL,
      :PreparedStatementCache, :ConnectionState, :SAVEPOINT_MUTEX, :PgTypeMaps, :CACHED_PLAN_ERROR_PATTERN,
      :PARAMETER_LIMIT_ERROR_PATTERN, :CONSTRAINT_NAME_PATTERN, :RETRYABLE_PREPARED_CATEGORIES, :SELECT_SQL_PATTERN

    def self.from_config(config, connector: nil, subscriber: nil, prepared_statements: nil, prepared_statement_limit: nil)
      resolved = config.is_a?(Hash) ? Config.new(**config) : config
      ps = if prepared_statements.nil?
        resolved.is_a?(Config) ? resolved.prepared_statements? : true
      else
        prepared_statements
      end
      limit = if prepared_statement_limit.nil?
        resolved.is_a?(Config) ? resolved.prepared_statement_limit : DEFAULT_PREPARED_STATEMENT_LIMIT
      else
        prepared_statement_limit
      end
      new(
        ConnectionProvider.from_config(resolved, connector:),
        subscriber:,
        prepared_statements: ps,
        prepared_statement_limit: limit
      )
    end

    def self.from_connection(connection, subscriber: nil, prepared_statements: true, prepared_statement_limit: DEFAULT_PREPARED_STATEMENT_LIMIT)
      new(
        ConnectionProvider.from_connection(connection),
        subscriber:,
        prepared_statements:,
        prepared_statement_limit:
      )
    end

    attr_reader :provider

    def initialize(provider, subscriber: nil, prepared_statements: true, prepared_statement_limit: DEFAULT_PREPARED_STATEMENT_LIMIT)
      raise ConfigurationError, "Expected a ValueRecord::ConnectionProvider" unless provider.is_a?(ConnectionProvider)
      unless prepared_statements.equal?(true) || prepared_statements.equal?(false)
        raise ConfigurationError, "prepared_statements must be true or false"
      end
      unless prepared_statement_limit.is_a?(Integer) && prepared_statement_limit.positive?
        raise ConfigurationError, "prepared_statement_limit must be a positive integer"
      end

      @provider = provider
      @prepared_statements = prepared_statements
      @prepared_statement_limit = prepared_statement_limit
      @conn_states = ObjectSpace::WeakKeyMap.new
      @last_conn_pair = nil
      @prepared_mutex = Mutex.new
      @search_path_tracked = false
      # Fiber[] storage is copied into child Fibers, so transaction state is keyed by the Fiber itself.
      @tx_stacks = ObjectSpace::WeakKeyMap.new
      @tx_mutex = Mutex.new
      @active_tx_count = 0
      @instrumentation = Instrumentation::Bus.new
      @instrumentation.subscribe(subscriber) if subscriber
      @default_schema_cache = nil
      @schema_cache_mutex = Mutex.new
    end

    def default_schema_cache
      return @default_schema_cache if @default_schema_cache

      @schema_cache_mutex.synchronize do
        @default_schema_cache ||= Schema::Cache.for_adapter(self)
      end
    end

    def search_path_key
      return unless @search_path_tracked

      with_connection do |connection|
        state = connection_state_for(connection)
        key = @prepared_mutex.synchronize { state.search_path_state }
        next key if key.is_a?(String)
        next unless connection.respond_to?(:exec_params)
        next if connection.respond_to?(:finished?) && connection.finished?
        next if transaction_aborted_on_connection?(connection)

        result = connection.exec_params("SELECT current_schemas(false)::text", EMPTY_BINDS)
        reset_result_type_map(result)
        key = result.getvalue(0, 0).freeze
        @prepared_mutex.synchronize { state.search_path_state = key }
      ensure
        result&.clear
      end
    end

    def mark_search_path_dirty!(connection = nil)
      return with_connection { |conn| mark_search_path_dirty!(conn) } unless connection

      transaction_stack&.last&.search_path_touched = true
      state = connection_state_for(connection)
      @prepared_mutex.synchronize do
        @search_path_tracked = true
        state.search_path_state = :dirty
      end
      return unless @prepared_statements && defined?(::PG::Connection) && connection.is_a?(::PG::Connection)

      state.prepared_cache&.clear_on_connection(connection, in_transaction: true)
    end

    # Forget what the adapter knows about the session behind +connection+.
    # PostgreSQL drops prepared statements and settings on DISCARD ALL and on
    # PG::Connection#reset, and the connection object stays the same. The owner
    # of a borrowed connection must call this after either one. Otherwise the
    # next write or transaction fails with SQLSTATE 26000.
    def session_reset!(connection)
      @prepared_mutex.synchronize { @conn_states.delete(connection) }
      @last_conn_pair = nil
      nil
    end

    def connection_held?
      provider.held_by_current_thread?
    end

    def prepared_statements?
      @prepared_statements
    end

    def owned?
      provider.owned?
    end

    def closed?
      provider.closed?
    end

    def close
      deallocate_borrowed_statements if !owned? && @prepared_statements && !closed? && !in_transaction?
      @last_conn_pair = nil
      provider.close
    end

    def with_connection(&block)
      provider.with_connection(&block)
    end

    def in_transaction?
      open_transactions.positive?
    end

    def open_transactions
      transaction_stack&.size || 0
    end

    def transaction_schema_cache_stack
      transaction_stack
    end

    def after_commit(&block)
      raise ArgumentError, "A block is required" unless block

      if (stack = transaction_stack)
        (stack.last.after_commit_blocks ||= []) << block
      else
        block.call
      end
      nil
    end

    # Outside a transaction there is nothing to roll back, and the block is dropped.
    def after_rollback(&block)
      raise ArgumentError, "A block is required" unless block

      if (stack = transaction_stack)
        (stack.last.after_rollback_blocks ||= []) << block
      end
      nil
    end

    # Joined blocks share a rollback decision. A joined Rollback returns nil
    # immediately, but the enclosing transaction rolls back when it exits.
    def transaction(requires_new: false, isolation: nil, &block)
      raise ArgumentError, "A block is required" unless block

      raise TransactionError, "Unsupported transaction isolation level" unless BEGIN_SQL.key?(isolation)

      if (stack = transaction_stack)
        raise TransactionError, "Cannot change isolation in a nested transaction" if isolation

        return join_transaction(stack, &block) unless requires_new

        stack.first.savepoint_count += 1
        conn = stack.first.connection
        return run_transaction(stack, connection: conn, savepoint: next_savepoint_name(conn), &block)
      end

      committed_blocks = []
      rolled_back_blocks = []
      value = with_connection do |connection|
        external_tx = external_transaction_active?(connection)
        if external_tx && isolation
          raise TransactionError, "Cannot change isolation in a nested transaction"
        end
        if transaction_aborted_on_connection?(connection)
          raise TransactionError, "PostgreSQL transaction is already aborted"
        end

        stack = []
        @tx_mutex.synchronize do
          @tx_stacks[Fiber.current] = stack
          @active_tx_count += 1
        end
        begin
          reset_savepoint_counter(connection) unless external_tx
          savepoint = external_tx ? next_savepoint_name(connection) : nil
          run_transaction(stack, connection:, savepoint:, isolation: (external_tx ? nil : isolation), committed_blocks:, rolled_back_blocks:, &block)
        ensure
          @tx_mutex.synchronize do
            @tx_stacks.delete(Fiber.current)
            @active_tx_count -= 1
          end
        end
      end
      run_blocks(committed_blocks)
      value
    ensure
      run_after_rollback_blocks(rolled_back_blocks, original: $!) if rolled_back_blocks&.any?
    end

    def subscribe(subscriber = nil, &block)
      @instrumentation.subscribe(subscriber, &block)
    end

    def unsubscribe(token)
      @instrumentation.unsubscribe(token)
    end

    def with_subscriber(subscriber)
      token = subscribe(subscriber)
      yield
    ensure
      unsubscribe(token) if token
    end

    def capture_queries(include_schema: false, include_transactions: false, &block)
      events = []
      thread = Thread.current
      subscriber = lambda do |event|
        next unless Thread.current == thread
        next if event.schema? && !include_schema
        next if event.category == :transaction && !include_transactions

        events << event
      end
      result = with_subscriber(subscriber, &block)
      Instrumentation::Capture.new(result, events.freeze)
    end

    def count_queries(...)
      capture_queries(...).count
    end

    def execute(sql, binds = EMPTY_BINDS, category: nil, schema: false, preparable: false)
      category = :schema if schema
      return execute_statement(sql, binds, category:, preparable:) unless @instrumentation.has_subscribers?

      @instrumentation.instrument(sql, binds.length, category) { execute_statement(sql, binds, category:, preparable:) }
    end

    def execute_raw(sql, binds = EMPTY_BINDS, category: nil, schema: false, preparable: false, &block)
      raise ArgumentError, "A block is required" unless block

      category = :schema if schema
      return execute_raw_statement(sql, binds, category:, preparable:, &block) unless @instrumentation.has_subscribers?

      @instrumentation.instrument_raw(sql, binds.length, category) do |record_affected_rows|
        execute_raw_statement(sql, binds, category:, preparable:, on_affected_rows: record_affected_rows, &block)
      end
    end

    # Execute multiple independent read queries in a single libpq pipeline round trip.
    # Each entry in `queries` is `[sql, binds, preparable, category]`.
    # Yields `(pg_result, index)` for each query in order and returns the array of block results.
    def execute_raw_pipeline(queries, &block)
      raise ArgumentError, "A block is required" unless block
      return [] if queries.empty?
      if queries.length == 1
        sql, binds, preparable, category = queries[0]
        return [execute_raw(sql, binds, category:, preparable:) { |res| yield(res, 0) }]
      end

      with_connection do |connection|
        can_pipeline = defined?(::PG::Connection) &&
          connection.instance_of?(::PG::Connection) &&
          connection.respond_to?(:enter_pipeline_mode) &&
          !connection.finished? &&
          connection.pipeline_status == ::PG::PQ_PIPELINE_OFF

        unless can_pipeline
          return execute_pipeline_sequential(queries, &block)
        end

        conn_state = connection_state_for(connection)
        ensure_float_precision(connection, conn_state) unless conn_state.float_checked
        wire_encoding = connection_wire_encoding(connection)
        subscribed = @instrumentation.has_subscribers?
        started = subscribed ? Process.clock_gettime(Process::CLOCK_MONOTONIC) : nil

        count = queries.length
        encoded_list = Array.new(count)
        prepared_entries = Array.new(count)
        cache = @prepared_statements ? (conn_state.prepared_cache ||= PreparedStatementCache.new(@prepared_statement_limit)) : nil

        i = 0
        while i < count
          sql, binds, preparable = queries[i]
          encoded_list[i] = encode_binds(binds, wire_encoding)
          if cache && preparable
            prepared_entries[i] = cache.lookup(sql) || cache.prepare(connection, sql)
          end
          i += 1
        end

        outputs = Array.new(count)
        affected_counts = subscribed ? Array.new(count) : nil
        in_pipeline = false
        plan_invalidated = false
        pipeline_error = nil

        begin
          connection.enter_pipeline_mode
          in_pipeline = true

          i = 0
          while i < count
            entry = prepared_entries[i]
            if entry
              connection.send_query_prepared(entry.name, encoded_list[i])
            else
              connection.send_query_params(queries[i][0], encoded_list[i])
            end
            i += 1
          end
          connection.send_pipeline_sync

          i = 0
          while i < count
            pg_result = connection.get_result
            trailing = connection.get_result
            trailing&.clear
            if pg_result.nil?
              raise ConnectionError, "PostgreSQL pipeline ended unexpectedly"
            end

            begin
              pg_result.check
              if prepared_entries[i]&.touches_search_path || (prepared_entries[i].nil? && SEARCH_PATH_SQL_PATTERN.match?(queries[i][0]))
                mark_search_path_dirty!(connection)
              end
              pg_result.instance_variable_set(:@vr_wire_encoding, wire_encoding) if wire_encoding
              affected_counts[i] = pg_result.cmd_tuples if affected_counts
              outputs[i] = yield(pg_result, i)
            rescue ::PG::Error => error
              diagnostics = error.result if error.respond_to?(:result)
              sqlstate = diagnostics&.error_field(::PG::PG_DIAG_SQLSTATE)
              if prepared_entries[i] && prepared_statement_invalidated?(sqlstate, diagnostics, error)
                cache.invalidate(connection, queries[i][0])
                plan_invalidated = true
              end
              pipeline_error ||= translate_error(error, diagnostics)
            ensure
              pg_result.clear
            end
            i += 1
          end

          drain_pipeline_sync(connection)
          connection.exit_pipeline_mode
          in_pipeline = false
        rescue ::PG::Error => error
          diagnostics = error.result if error.respond_to?(:result)
          pipeline_error ||= translate_error(error, diagnostics)
        ensure
          if in_pipeline && !connection.finished?
            begin
              drain_pipeline_sync(connection)
              connection.exit_pipeline_mode if connection.pipeline_status != ::PG::PQ_PIPELINE_OFF
            rescue ::PG::Error
              nil
            end
          end
        end

        if plan_invalidated && !in_transaction? && !connection.finished? && connection.transaction_status == ::PG::PQTRANS_IDLE
          return execute_pipeline_sequential(queries, &block)
        end

        if subscribed
          per_query_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000.0) / count
          i = 0
          while i < count
            sql, binds, _, category = queries[i]
            @instrumentation.record_event(sql, binds.length, category, per_query_ms, affected_counts[i], pipeline_error)
            i += 1
          end
        end

        raise pipeline_error if pipeline_error

        outputs
      end
    end

    def quote_ident(name)
      str = name.to_s
      raise ArgumentError, "Identifier cannot contain null bytes" if str.include?("\0")

      %("#{str.gsub('"', '""')}")
    end

    def inspect
      "#<#{self.class} owned=#{owned?} closed=#{closed?}>"
    end
    alias_method :to_s, :inspect

    private

    def execute_pipeline_sequential(queries)
      results = Array.new(queries.length)
      i = 0
      len = queries.length
      while i < len
        sql, binds, preparable, category = queries[i]
        results[i] = execute_raw(sql, binds, category:, preparable:) { |pg_result| yield(pg_result, i) }
        i += 1
      end
      results
    end

    def drain_pipeline_sync(connection)
      while (res = connection.get_result)
        status = res.result_status
        res.clear
        break if status == ::PG::PGRES_PIPELINE_SYNC
      end
    end

    def execute_statement(sql, binds, category: nil, preparable: false)
      execute_raw_statement(sql, binds, category:, preparable:) { |result| extract_result(result) }
    end

    def execute_raw_statement(sql, binds, category: nil, preparable: false, on_affected_rows: nil)
      with_connection do |connection|
        is_pg = defined?(::PG::Connection) && connection.instance_of?(::PG::Connection)
        conn_state = is_pg ? connection_state_for(connection) : nil
        ensure_float_precision(connection, conn_state) if is_pg && !conn_state.float_checked
        wire_encoding = connection_wire_encoding(connection)
        encoded = encode_binds(binds, wire_encoding)
        result = if preparable && @prepared_statements && is_pg
          exec_prepared_statement(connection, conn_state, sql, encoded, category:)
        else
          res = connection.exec_params(sql, encoded)
          mark_search_path_dirty!(connection) if SEARCH_PATH_SQL_PATTERN.match?(sql)
          res
        end
        result.instance_variable_set(:@vr_wire_encoding, wire_encoding) if wire_encoding
        on_affected_rows&.call(result.cmd_tuples)
        yield result
      rescue => error
        raise unless defined?(PG::Error) && error.is_a?(PG::Error)

        diagnostics = error.result if error.respond_to?(:result)
        raise translate_error(error, diagnostics)
      ensure
        result&.clear
        diagnostics&.clear unless diagnostics.equal?(result)
      end
    end

    def encode_binds(binds, wire_encoding)
      return EMPTY_BINDS if binds.empty?

      if wire_encoding.nil?
        i = 0
        len = binds.length
        all_ready = true
        while i < len
          val = binds[i]
          if !val.equal?(nil) && !(String === val && val.instance_of?(String))
            all_ready = false
            break
          end
          i += 1
        end
        return binds if all_ready
      end

      len = binds.length
      encoded = Array.new(len)
      i = 0
      while i < len
        encoded[i] = encode(binds[i], wire_encoding:)
        i += 1
      end
      encoded
    end

    def exec_prepared_statement(connection, conn_state, sql, encoded, category: nil)
      cache = conn_state.prepared_cache ||= PreparedStatementCache.new(@prepared_statement_limit)
      retried = false
      begin
        entry = cache.lookup(sql) || cache.prepare(connection, sql)
        res = connection.exec_prepared(entry.name, encoded)
        mark_search_path_dirty!(connection) if entry.touches_search_path
        res
      rescue ::PG::Error => error
        diagnostics = error.result if error.respond_to?(:result)
        sqlstate = diagnostics&.error_field(::PG::PG_DIAG_SQLSTATE)
        if prepared_statement_invalidated?(sqlstate, diagnostics, error)
          cache.invalidate(connection, sql)
          if !retried && retryable_prepared_statement?(sql, category) &&
              !connection.finished? &&
              connection.transaction_status == ::PG::PQTRANS_IDLE &&
              !in_transaction?
            diagnostics&.clear
            retried = true
            retry
          end
        end
        raise
      end
    end

    def prepared_statement_invalidated?(sqlstate, diagnostics, error)
      return true if sqlstate == "26000"
      return false unless sqlstate == "0A000"

      message = diagnostics&.error_field(::PG::PG_DIAG_MESSAGE_PRIMARY) || error.message
      CACHED_PLAN_ERROR_PATTERN.match?(message)
    end

    def retryable_prepared_statement?(sql, category)
      return RETRYABLE_PREPARED_CATEGORIES.include?(category) unless category.nil?

      sql.is_a?(String) && SELECT_SQL_PATTERN.match?(sql.b)
    end

    def connection_state_for(connection)
      pair = @last_conn_pair
      return pair[1] if pair && pair[0].equal?(connection)

      state = @prepared_mutex.synchronize do
        @conn_states[connection] ||= ConnectionState.new(nil, false, nil)
      end
      @last_conn_pair = [connection, state].freeze
      state
    end

    def deallocate_borrowed_statements
      provider.try_with_connection do |connection|
        next unless defined?(::PG::Connection) && connection.instance_of?(::PG::Connection)

        state = @prepared_mutex.synchronize { @conn_states[connection] }
        state&.prepared_cache&.clear_on_connection(connection)
      end
    rescue ConnectionClosedError
      nil
    end

    def transaction_stack
      return nil if @active_tx_count == 0

      stack = @tx_mutex.synchronize { @tx_stacks[Fiber.current] }
      return nil if stack.nil? || stack.empty?
      if stack.first.pid != Process.pid || !stack.first.thread.equal?(Thread.current)
        return nil
      end

      stack
    end

    def reset_savepoint_counter(connection)
      return if connection.nil? || connection.frozen?

      connection.instance_variable_set(:@vr_savepoint_seq, 0)
    end

    def next_savepoint_name(connection)
      if connection.nil? || connection.frozen?
        return self.class.next_savepoint_name
      end

      seq = (connection.instance_variable_get(:@vr_savepoint_seq) || 0) + 1
      connection.instance_variable_set(:@vr_savepoint_seq, seq)
      "value_record_sp_#{seq}"
    end

    def external_transaction_active?(connection)
      return false unless defined?(::PG::PQTRANS_INTRANS)
      return false if connection.respond_to?(:finished?) && connection.finished?
      return false unless connection.respond_to?(:transaction_status)

      if !connection.frozen? && connection.instance_variable_defined?(:@vr_tx_marker)
        marker = connection.instance_variable_get(:@vr_tx_marker)
        if marker && (marker.poisoned || !marker.frame_ref&.weakref_alive?)
          rollback_leaked_vr_transaction!(connection)
          return false
        end
      end

      connection.transaction_status == ::PG::PQTRANS_INTRANS
    end

    def mark_vr_transaction_state(connection, frame)
      return if connection.nil? || connection.frozen?

      marker = frame ? TxMarker.new(frame_ref: WeakRef.new(frame), provider_id: @provider.object_id, poisoned: false) : nil
      connection.instance_variable_set(:@vr_tx_marker, marker)
    end

    def mark_vr_transaction_poisoned(connection)
      return if connection.nil? || connection.frozen?

      marker = TxMarker.new(frame_ref: nil, provider_id: @provider.object_id, poisoned: true)
      connection.instance_variable_set(:@vr_tx_marker, marker)
    end

    def clear_or_poison_vr_transaction_state(connection)
      if connection_in_transaction?(connection)
        mark_vr_transaction_poisoned(connection)
      else
        mark_vr_transaction_state(connection, nil)
      end
    end

    def connection_in_transaction?(connection)
      return false unless defined?(::PG::PQTRANS_INTRANS) && defined?(::PG::PQTRANS_INERROR)
      return false if connection_disconnected?(connection)
      return false unless connection.respond_to?(:transaction_status)

      status = connection.transaction_status
      status == ::PG::PQTRANS_INTRANS || status == ::PG::PQTRANS_INERROR
    rescue ::PG::Error
      false
    end

    def connection_backend_pid(connection)
      return nil unless defined?(::PG::Connection) && connection.instance_of?(::PG::Connection)
      return nil if connection_disconnected?(connection)

      connection.backend_pid
    rescue ::PG::Error
      nil
    end

    def transaction_lost_on_connection?(connection, frame)
      return false if connection_disconnected?(connection)

      if defined?(::PG::PQTRANS_IDLE) && connection.respond_to?(:transaction_status) &&
          connection.transaction_status == ::PG::PQTRANS_IDLE
        return true
      end

      if frame&.backend_pid && defined?(::PG::Connection) && connection.instance_of?(::PG::Connection)
        return connection.backend_pid != frame.backend_pid
      end

      false
    rescue ::PG::Error
      false
    end

    def rollback_leaked_vr_transaction!(connection)
      if connection_in_transaction?(connection)
        connection.exec("ROLLBACK")&.clear
      end
    rescue ::PG::Error
      raise TransactionError, "Previous PostgreSQL transaction could not be rolled back"
    ensure
      clear_or_poison_vr_transaction_state(connection)
    end

    def merge_savepoint_schema_cache(frame, parent)
      return unless parent && frame.schema_cache_entries

      parent_entries = (parent.schema_cache_entries ||= {})
      frame.schema_cache_entries.each do |cache_id, child_overlay|
        if (parent_overlay = parent_entries[cache_id])
          parent_overlay.merge_from!(child_overlay)
        else
          parent_entries[cache_id] = child_overlay
        end
      end
    end

    def join_transaction(stack)
      stack.push(stack.last)
      value = yield
      completed = true
      value
    rescue Rollback
      nil
    ensure
      frame = stack.pop
      frame.rollback_only = true unless completed
    end

    def run_blocks(blocks)
      first_error = nil
      blocks.each do |block|
        block.call
      rescue Exception => error # standard:disable Lint/RescueException -- Every registered block must run.
        first_error ||= error
      end
      raise first_error if first_error
    end

    # The error that rolled the transaction back is more important than one from a block.
    def run_after_rollback_blocks(blocks, original:)
      run_blocks(blocks)
    rescue Exception # standard:disable Lint/RescueException -- An error of a block must not hide the original one.
      raise unless original
    end

    def run_transaction(stack, connection:, savepoint: nil, isolation: nil, committed_blocks: nil, rolled_back_blocks: nil)
      tx_pid = Process.pid
      ensure_float_precision(connection) unless savepoint
      started = false
      pushed = false
      frame = nil
      commit = nil
      begin
        execute_transaction_control_on(connection, savepoint ? "SAVEPOINT #{savepoint}" : BEGIN_SQL.fetch(isolation)) do
          started = true
          backend_pid = connection_backend_pid(connection)
          frame = Transaction.new(false, 0, connection, tx_pid, Thread.current, false, backend_pid, nil)
          mark_vr_transaction_state(connection, frame) unless savepoint
          stack.push(frame)
          pushed = true
        end
        value = yield
        commit = !frame.rollback_only
      rescue Rollback
        commit = false
      ensure
        stack.pop if pushed
        # Only normal completion can commit. Exceptions and nonlocal exits
        # must also unwind savepoints and borrowed connections.
        if started && !commit
          if tx_pid == Process.pid
            rollback_transaction(stack, connection, savepoint, preserve_error: commit.nil? && $!)
            flush_prepared_deallocations(connection) unless savepoint
          end
        end
      end
      return unless commit

      raise ConnectionClosedError, "Connection cannot be committed across fork" if tx_pid != Process.pid

      if closed?
        rollback_transaction(stack, connection, savepoint, preserve_error: true)
        flush_prepared_deallocations(connection) unless savepoint
        raise ConnectionClosedError, "Connection is closed"
      end

      # A dead socket would make COMMIT a silent no-op, and the server has
      # already rolled the work back, so success must never be reported.
      if connection_disconnected?(connection)
        mark_vr_transaction_state(connection, nil) unless savepoint
        raise ConnectionClosedError, "Connection closed before transaction could commit"
      end

      if transaction_lost_on_connection?(connection, frame)
        mark_vr_transaction_state(connection, nil) unless savepoint
        raise TransactionError,
          savepoint ? "PostgreSQL transaction was lost before RELEASE SAVEPOINT" : "PostgreSQL transaction was lost before COMMIT"
      end

      if transaction_aborted_on_connection?(connection)
        if savepoint
          execute_transaction_control_on(connection, "ROLLBACK TO SAVEPOINT #{savepoint}")
          execute_transaction_control_on(connection, "RELEASE SAVEPOINT #{savepoint}")
          raise TransactionError, "PostgreSQL savepoint was aborted and rolled back"
        end

        begin
          execute_transaction_control_on(connection, "ROLLBACK")
        ensure
          clear_or_poison_vr_transaction_state(connection)
        end
        flush_prepared_deallocations(connection)
        raise TransactionError, "PostgreSQL transaction was aborted and rolled back"
      end

      cmd_status = begin
        execute_transaction_control_on(connection, savepoint ? "RELEASE SAVEPOINT #{savepoint}" : "COMMIT")
      rescue ConstraintViolation => error
        WriteSupport.raise_constraint_violation(error)
      ensure
        clear_or_poison_vr_transaction_state(connection) unless savepoint
      end
      flush_prepared_deallocations(connection) unless savepoint
      if !savepoint && !cmd_status.nil? && cmd_status != "COMMIT"
        raise TransactionError, "PostgreSQL transaction was aborted and rolled back" if cmd_status == "ROLLBACK"

        raise TransactionError, "PostgreSQL transaction was lost before COMMIT"
      end
      merge_savepoint_schema_cache(frame, stack.last) if savepoint && frame.schema_cache_entries
      if frame.after_commit_blocks
        destination = stack.last ? (stack.last.after_commit_blocks ||= []) : committed_blocks
        destination.concat(frame.after_commit_blocks)
      end
      if frame.after_rollback_blocks && stack.last
        (stack.last.after_rollback_blocks ||= []).concat(frame.after_rollback_blocks)
      end

      finished = true
      value
    ensure
      if !finished && frame&.after_rollback_blocks && tx_pid == Process.pid
        # An inner savepoint runs its blocks now, and the outermost frame after the checkin.
        if stack.empty?
          rolled_back_blocks.concat(frame.after_rollback_blocks)
        else
          run_after_rollback_blocks(frame.after_rollback_blocks, original: $!)
        end
      end
      # SET LOCAL expires at commit, and even a session SET can revert on rollback.
      mark_search_path_dirty!(connection) if frame&.search_path_touched && tx_pid == Process.pid
    end

    def transaction_aborted_on_connection?(connection)
      return false unless defined?(::PG::PQTRANS_INERROR)
      return false if connection.respond_to?(:finished?) && connection.finished?

      connection.respond_to?(:transaction_status) && connection.transaction_status == ::PG::PQTRANS_INERROR
    end

    def flush_prepared_deallocations(connection)
      return unless @prepared_statements
      return unless defined?(::PG::Connection) && connection.instance_of?(::PG::Connection)
      return if connection.finished?

      state = @prepared_mutex.synchronize { @conn_states[connection] }
      cache = state&.prepared_cache
      return unless cache

      if closed? && !owned?
        cache.clear_on_connection(connection)
      else
        cache.flush_pending_deallocations(connection)
      end
    end

    def rollback_transaction(stack, connection, savepoint, preserve_error:)
      if savepoint
        execute_transaction_control_on(connection, "ROLLBACK TO SAVEPOINT #{savepoint}", allow_disconnected: true)
        execute_transaction_control_on(connection, "RELEASE SAVEPOINT #{savepoint}", allow_disconnected: true)
      else
        execute_transaction_control_on(connection, "ROLLBACK", allow_disconnected: true)
      end
    rescue
      if savepoint && (parent = stack.last)
        parent.rollback_only = true
      end
      raise unless preserve_error
    ensure
      clear_or_poison_vr_transaction_state(connection) unless savepoint
    end

    def instrument_transaction_control(sql, &on_executed)
      execute_raw(sql, category: :transaction) do |result|
        on_executed&.call
        result.respond_to?(:cmd_status) ? result.cmd_status : nil
      end
    end

    def execute_transaction_control(sql, &on_executed)
      if @instrumentation.has_subscribers?
        return instrument_transaction_control(sql, &on_executed)
      end

      with_connection do |connection|
        execute_transaction_control_on(connection, sql, &on_executed)
      end
    end

    # PostgreSQL rolls back on disconnect, so only a rollback can treat a
    # closed connection as done; anything else would hide lost work.
    def execute_transaction_control_on(connection, sql, allow_disconnected: false, &on_executed)
      if connection_disconnected?(connection)
        return nil if allow_disconnected

        raise ConnectionClosedError, "Connection is closed"
      end

      if @instrumentation.has_subscribers? && !closed?
        return instrument_transaction_control(sql, &on_executed)
      end

      result = connection.exec_params(sql, EMPTY_BINDS)
      on_executed&.call
      result.respond_to?(:cmd_status) ? result.cmd_status : nil
    rescue => error
      raise unless defined?(PG::Error) && error.is_a?(PG::Error)

      diagnostics = error.result if error.respond_to?(:result)
      raise translate_error(error, diagnostics)
    ensure
      result&.clear
      diagnostics&.clear unless diagnostics.equal?(result)
    end

    def connection_disconnected?(connection)
      (connection.respond_to?(:finished?) && connection.finished?) ||
        (connection.respond_to?(:closed?) && connection.closed?)
    end

    def reset_result_type_map(result)
      return unless defined?(::PG::Result) && result.instance_of?(::PG::Result) && defined?(::PG::TypeMapAllStrings)

      result.type_map = PgTypeMaps.all_strings
    end

    def extract_result(result)
      # Reset the ephemeral result's type map so borrowed connections with
      # type_map_for_results yield canonical wire strings without mutating
      # connection.type_map_for_results for the caller.
      reset_result_type_map(result)
      wire_encoding = result.instance_variable_defined?(:@vr_wire_encoding) ? result.instance_variable_get(:@vr_wire_encoding) : nil
      columns = Array.new(result.nfields) do |i|
        Result::Column.new(result.fname(i).freeze, result.ftype(i), result.fformat(i), result.fmod(i))
      end
      rows = Array.new(result.ntuples) do |row|
        columns.map.with_index { |column, i| decode(result.getvalue(row, i), column.oid, wire_encoding:) }.freeze
      end
      Result.new(columns, rows, result.cmd_tuples)
    end

    def translate_error(error, result)
      sqlstate = result&.error_field(PG::PG_DIAG_SQLSTATE)
      constraint = sanitize_constraint_name(result&.error_field(PG::PG_DIAG_CONSTRAINT_NAME))
      sqlstate = nil unless /\A[A-Z0-9]{5}\z/.match?(sqlstate)

      klass = error_class(error, sqlstate)
      kind = klass.name.split("::").last.gsub(/([a-z])([A-Z])/, '\1 \2').downcase
      details = []
      details << "SQLSTATE #{sqlstate}" if sqlstate
      details << "constraint: #{constraint}" if constraint
      message = "PostgreSQL #{kind}"
      message += " (#{details.join(", ")})" unless details.empty?
      return klass.new(message) if klass == ConnectionError

      klass.new(message, sqlstate:, constraint_name: constraint)
    end

    def sanitize_constraint_name(constraint)
      return nil unless constraint.is_a?(String) && !constraint.empty?

      utf8 = if constraint.encoding.equal?(Encoding::UTF_8)
        constraint
      elsif constraint.encoding.equal?(Encoding::ASCII_8BIT)
        constraint.dup.force_encoding(Encoding::UTF_8)
      else
        constraint.encode(Encoding::UTF_8)
      end
      return nil unless utf8.valid_encoding?
      return nil if utf8.bytesize > 63 || !CONSTRAINT_NAME_PATTERN.match?(utf8) || !utf8.match?(/\S/)

      utf8
    rescue Encoding::UndefinedConversionError, Encoding::InvalidByteSequenceError
      nil
    end

    def error_class(error, sqlstate)
      return ConnectionError if error.is_a?(PG::ConnectionBad)
      if error.is_a?(PG::UnableToSend)
        return InvalidStatementError if PARAMETER_LIMIT_ERROR_PATTERN.match?(error.message.to_s.b)

        return ConnectionError
      end

      case sqlstate
      when /\A08/, "57P01", "57P02", "57P03" then ConnectionError
      when "23505" then UniqueViolation
      when "23502" then NotNullViolation
      when "23503" then ForeignKeyViolation
      when "23514" then CheckViolation
      when /\A23/ then ConstraintViolation
      when "40001" then SerializationFailure
      when "40P01" then DeadlockDetected
      when "57014" then QueryCanceled
      when /\A42/ then InvalidStatementError
      else StatementError
      end
    end

    def ensure_float_precision(connection, conn_state = nil)
      return unless defined?(::PG::Connection) && connection.instance_of?(::PG::Connection)
      return if connection.finished? || connection.transaction_status != ::PG::PQTRANS_IDLE

      state = conn_state || connection_state_for(connection)
      return if state.float_checked

      digits = connection.exec("SHOW extra_float_digits")
      reset_result_type_map(digits)
      value = digits.getvalue(0, 0).to_i
      digits.clear
      connection.exec("SET extra_float_digits = 3")&.clear if value < 1
      state.float_checked = true
    rescue ::PG::Error
      nil
    end

    def connection_wire_encoding(connection)
      return nil unless connection.respond_to?(:internal_encoding)

      enc = connection.internal_encoding
      return nil if enc.nil? || enc.equal?(Encoding::UTF_8) || enc.equal?(Encoding::ASCII_8BIT)

      enc
    end

    def encode(value, wire_encoding: nil)
      encoded = case value
      when nil then return nil
      when true then "t"
      when false then "f"
      when String then value.to_s
      when Integer, Float then value.to_s
      when Rational
        encode_rational(value)
      when Time
        value.getutc.strftime("%Y-%m-%dT%H:%M:%S.%6NZ")
      else
        if defined?(::BigDecimal) && ::BigDecimal === value
          value.to_s
        elsif defined?(::DateTime) && ::DateTime === value
          value.new_offset(0).strftime("%Y-%m-%dT%H:%M:%S.%6NZ")
        elsif defined?(::Date) && ::Date === value
          encode_date(value)
        else
          klass = Kernel.instance_method(:class).bind_call(value)
          raise TypeError, "cannot encode #{klass} value"
        end
      end
      return encoded unless wire_encoding && !encoded.ascii_only?

      encoded.encode(wire_encoding).b
    rescue Encoding::UndefinedConversionError, Encoding::InvalidByteSequenceError
      raise StatementError, "Bind value cannot be encoded in PostgreSQL client_encoding #{wire_encoding.name}", cause: nil
    end

    def encode_date(value)
      gregorian = value.gregorian
      year = gregorian.year
      if year <= 0
        format("%04d-%02d-%02d BC", 1 - year, gregorian.month, gregorian.day)
      elsif year > 9999
        format("%04d-%02d-%02d", year, gregorian.month, gregorian.day)
      else
        gregorian.iso8601
      end
    end

    def encode_rational(value)
      return value.numerator.to_s if value.denominator == 1

      require "bigdecimal"
      d = value.denominator
      twos = 0
      while (d & 1) == 0 && twos <= 16_383
        d >>= 1
        twos += 1
      end
      fives = 0
      while (d % 5) == 0 && fives <= 16_383
        d /= 5
        fives += 1
      end
      if d == 1
        scale = (twos > fives) ? twos : fives
        int_digits = (value.numerator.abs >= value.denominator) ? value.numerator.abs.to_s.length : 1
        BigDecimal(value, int_digits + scale + 1).to_s("F")
      else
        int_digits = (value.numerator.abs / value.denominator).to_s.length
        BigDecimal(value, int_digits + 38).to_s("F")
      end
    end

    def decode(value, oid, wire_encoding: nil)
      return if value.nil?

      case oid
      when 16 then value == true || value == "t"
      when 20, 21, 23 then value.is_a?(Integer) ? value : Integer(value, 10)
      when 700, 701 then value.is_a?(Float) ? value : SPECIAL_FLOATS.fetch(value) { Float(value) }
      else
        return value unless value.is_a?(String)

        text = wire_encoding ? value.dup.force_encoding(wire_encoding) : value
        text.encode(Encoding::UTF_8).freeze
      end
    end
  end
end
