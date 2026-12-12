# frozen_string_literal: true

require "spec_helper"
require "value_record"

RSpec.describe "PostgreSQL connection ownership" do
  let(:config) { ValueRecord::Config.new(dbname: "postgres", pool_size: 1, checkout_timeout: 0.2) }
  let(:opened) { [] }
  let(:connector) { ->(_) { connection_class.new.tap { |connection| opened << connection } } }
  let(:pool) { ValueRecord::ConnectionPool.new(config, connector:) }

  let(:connection_class) do
    Class.new do
      attr_accessor :broken

      def alive?
        !broken
      end

      def finished?
        !!@finished
      end

      def close
        @finished = true
      end
    end
  end

  describe ValueRecord::Config do
    it "requires a URL or database name" do
      expect { described_class.new }.to raise_error(ValueRecord::ConfigurationError)
    end

    it "keeps immutable settings and passes only driver parameters to PostgreSQL" do
      db = +"books"
      config = described_class.new(dbname: db, user: "reader", password: "secret")
      db.clear
      expect(config).to be_frozen
      expect(config.pool_size).to eq(5)
      expect(config.checkout_timeout).to eq(5.0)
      expect(config.to_pg_params).to eq(dbname: "books", user: "reader", password: "secret",
        connect_timeout: 5, application_name: "value_record")

      minimal = described_class.new(dbname: "books", connect_timeout: nil, application_name: nil)
      expect(minimal.to_pg_params).to eq(dbname: "books")
    end

    it "rejects invalid pool limits, timeouts and application names without including credentials" do
      [{pool_size: 0}, {pool_size: 1.5}, {checkout_timeout: -1}, {checkout_timeout: nil},
        {connect_timeout: 0}, {connect_timeout: "5"}, {application_name: 123}].each do |options|
        expect {
          described_class.new(dbname: "books", password: "secret", **options)
        }.to raise_error(ValueRecord::ConfigurationError) { |error| expect(error.message).not_to include("secret") }
      end
    end

    it "rejects invalid PostgreSQL URLs without exposing the URL in the exception chain" do
      ["https://user:topsecret@host/db", "postgres://user:topsecret@bad host/db",
        "postgres://user:topsecret@host:bad/db", "postgres:invalid"].each do |url|
        expect { described_class.new(url:) }.to raise_error(ValueRecord::ConfigurationError) do |error|
          expect(error.full_message).not_to include("topsecret")
        end
      end
    end

    it "decodes PostgreSQL URLs and gives explicit options precedence over URL parameters" do
      config = described_class.new(url: "postgres://user:top%40secret@localhost:5432/my%20db?sslmode=require",
        host: "override", user: "reader")
      expect(config.to_pg_params).to eq(host: "override", port: 5432, dbname: "my db", user: "reader",
        password: "top@secret", sslmode: "require", connect_timeout: 5, application_name: "value_record")

      local = described_class.new(url: "postgresql:///books?application_name=app&connect_timeout=3",
        password: "explicit", connect_timeout: 2)
      expect(local.to_pg_params).to eq(dbname: "books", password: "explicit", application_name: "app", connect_timeout: 2)
    end

    it "filters explicit, embedded and query passwords from configuration summaries" do
      [described_class.new(dbname: "books", password: "secret"),
        described_class.new(url: "postgres://user:topsecret@localhost/db"),
        described_class.new(url: "postgres:///db?password=secret")].each do |config|
        [config.inspect, config.to_s].each do |summary|
          expect(summary).to include("[FILTERED]")
          expect(summary).not_to include("secret")
        end
      end
    end

    it "preserves literal plus signs in URL query parameters like PostgreSQL" do
      config = described_class.new(url: "postgres:///db?password=a+b%26c")
      expect(config.to_pg_params[:password]).to eq("a+b&c")
    end

    it "rejects malformed query pairs without exposing their values" do
      expect {
        described_class.new(url: "postgres:///db?&password=topsecret")
      }.to raise_error(ValueRecord::ConfigurationError) { |error| expect(error.full_message).not_to include("topsecret") }
    end
  end

  describe ValueRecord::ConnectionPool do
    it "opens an owned connection only on checkout and returns the block result" do
      expect(pool.size).to eq(0)
      expect(opened).to be_empty
      expect { pool.with_connection }.to raise_error(ArgumentError)
      result = pool.with_connection do |connection|
        expect(opened).to eq([connection])
        expect(pool.stats).to eq(size: 1, checked_out: 1, idle: 0, pool_size: 1)
        :done
      end
      expect(result).to eq(:done)
      expect(pool.stats).to be_frozen
      expect(pool.stats).to eq(size: 1, checked_out: 0, idle: 1, pool_size: 1)
      expect(pool.with_connection(&:itself)).to equal(opened.first)
    end

    it "keeps a single checkout until the outer block exits, even when a nested block raises" do
      pool.with_connection do |outer|
        expect {
          pool.with_connection do |inner|
            expect(inner).to equal(outer)
            raise "nested"
          end
        }.to raise_error(RuntimeError, "nested")
        expect(pool.stats).to include(checked_out: 1, idle: 0)
      end
      expect(pool.stats).to include(checked_out: 0, idle: 1)
    end

    it "gives two threads distinct connections and times out a third when both are busy" do
      settings = ValueRecord::Config.new(dbname: "postgres", pool_size: 2, checkout_timeout: 0.05)
      limited = described_class.new(settings, connector:)
      ready = Queue.new
      release = Queue.new
      limited.with_connection do |first|
        worker = Thread.new do
          limited.with_connection do |second|
            ready << second
            release.pop
          end
        end
        begin
          second = ready.pop(timeout: 2)
          expect(second).to be_a(connection_class)
          expect(second).not_to equal(first)
          expect(limited.stats).to include(size: 2, checked_out: 2)
          Thread.new do
            start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            expect { limited.with_connection {} }.to raise_error(ValueRecord::ConnectionTimeoutError)
            expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - start).to be >= settings.checkout_timeout
          end.value
        ensure
          release << true
          worker.value
        end
      end
    end

    it "propagates block errors, reuses healthy connections and discards broken ones" do
      expect { pool.with_connection { raise "query" } }.to raise_error(RuntimeError, "query")
      expect(pool.with_connection(&:itself)).to equal(opened.first)
      expect {
        pool.with_connection do |connection|
          connection.broken = true
          raise "lost"
        end
      }.to raise_error(RuntimeError, "lost")
      expect(opened.first).to be_finished
      expect(pool.size).to eq(0)
      expect(pool.with_connection(&:itself)).not_to equal(opened.first)
    end

    it "replaces dead idle connections even if closing them fails" do
      dead = pool.with_connection(&:itself)
      dead.broken = true
      allow(dead).to receive(:close).and_raise(IOError)
      replacement = pool.with_connection(&:itself)
      expect(replacement).not_to equal(dead)
      replacement.close
      expect(pool.with_connection(&:itself)).not_to equal(replacement)
      expect(pool.size).to eq(1)
    end

    it "hides credentials on connection failure and frees capacity for a retry" do
      attempts = 0
      retrying = described_class.new(config, connector: lambda do |_|
        attempts += 1
        raise "password=secret" if attempts == 1
        connection_class.new
      end)
      expect { retrying.with_connection {} }.to raise_error(ValueRecord::ConnectionError) do |error|
        expect(error.full_message).not_to include("secret")
      end
      expect(retrying.size).to eq(0)
      expect(retrying.with_connection(&:itself)).to be_a(connection_class)
    end

    it "closes idle connections once and rejects later checkouts" do
      idle = pool.with_connection(&:itself)
      expect(pool).not_to be_closed
      2.times { pool.close }
      expect(pool).to be_closed
      expect(idle).to be_finished
      expect(pool.size).to eq(0)
      expect { pool.with_connection {} }.to raise_error(ValueRecord::ConnectionClosedError)
    end

    it "wakes waiting threads on close and closes a busy connection only after release" do
      busy = pool.with_connection do |connection|
        waiter = Thread.new do
          expect { pool.with_connection {} }.to raise_error(ValueRecord::ConnectionClosedError)
        end
        Thread.pass until waiter.status == "sleep" || !waiter.alive?
        pool.close
        waiter.value
        expect { pool.with_connection {} }.to raise_error(ValueRecord::ConnectionClosedError)
        expect(connection).not_to be_finished
        connection
      end
      expect(busy).to be_finished
      expect(pool.size).to eq(0)
    end

    it "allows shutdown during a slow connection attempt and discards the late result" do
      started = Queue.new
      release = Queue.new
      late = connection_class.new
      slow = described_class.new(config, connector: lambda do |_|
        started << true
        release.pop
        late
      end)
      worker = Thread.new do
        expect { slow.with_connection {} }.to raise_error(ValueRecord::ConnectionClosedError)
      end
      begin
        expect(started.pop(timeout: 2)).to be(true)
        expect(slow.stats).to include(size: 0, checked_out: 0)
        closer = Thread.new { slow.close }
        expect(closer.join(1)).to equal(closer)
      ensure
        release << true
        worker.value
        closer&.value
      end
      expect(late).to be_finished
      expect(slow.size).to eq(0)
    end

    it "can check out a connection inside an exception handler" do
      raise "original"
    rescue RuntimeError
      pool.with_connection { |connection| expect(connection).not_to be_finished }
    end

    it "includes pool statistics and filtered settings in pool summaries" do
      settings = ValueRecord::Config.new(url: "postgres://user:topsecret@localhost/db")
      secured = described_class.new(settings, connector:)
      [secured.inspect, secured.to_s].each do |summary|
        expect(summary).to include("checked_out", "[FILTERED]")
        expect(summary).not_to include("topsecret")
      end
    end

    it "rejects unvalidated pool settings before they can appear in pool summaries" do
      expect {
        described_class.new({dbname: "postgres", password: "secret"})
      }.to raise_error(ValueRecord::ConfigurationError) { |error| expect(error.message).not_to include("secret") }
    end

    it "rejects a missing connection from the opener and releases its reservation" do
      invalid = described_class.new(config, connector: ->(_) {})
      expect { invalid.with_connection {} }.to raise_error(ValueRecord::ConnectionError)
      expect(invalid.size).to eq(0)
    end

    it "checks out a real PostgreSQL connection and runs a read-only query" do
      live = described_class.new(ValueRecord::Config.new(dbname: "postgres"))
      begin
        value = live.with_connection { |connection| connection.exec("SELECT 1").getvalue(0, 0) }
        expect(value).to eq("1")
      ensure
        live.close
      end
      expect(live.size).to eq(0)
    end
  end

  describe ValueRecord::ConnectionProvider do
    it "owns a lazy pool for a Config or a settings hash and closes it on request" do
      [config, {dbname: "postgres", password: "secret"}].each do |settings|
        provider = described_class.from_config(settings, connector:)
        expect(provider).to be_owned
        expect(provider).not_to be_closed
        expect(provider.inspect).not_to include("secret")
        expect(provider.to_s).not_to include("secret")
        expect { provider.with_connection }.to raise_error(ArgumentError)
        expect(opened).to be_empty
        owned = provider.with_connection(&:itself)
        expect(opened.pop).to equal(owned)
        provider.close
        expect(owned).to be_finished
        expect(provider).to be_closed
        expect { provider.with_connection {} }.to raise_error(ValueRecord::ConnectionClosedError)
      end
    end

    it "borrows a connection for nested blocks without taking ownership on errors or close" do
      connection = connection_class.new
      allow(connection).to receive(:inspect).and_return("password=secret")
      provider = described_class.from_connection(connection)
      expect(provider).not_to be_owned
      expect(provider.inspect).not_to include("secret")
      expect(provider.to_s).not_to include("secret")
      expect { provider.with_connection }.to raise_error(ArgumentError)
      expect {
        provider.with_connection do |outer|
          expect(outer).to equal(connection)
          expect(provider.with_connection(&:itself)).to equal(outer)
          raise "failure"
        end
      }.to raise_error(RuntimeError, "failure")
      expect(provider.with_connection(&:itself)).to equal(connection)
      provider.close
      expect(provider).to be_closed
      expect { provider.with_connection {} }.to raise_error(ValueRecord::ConnectionClosedError)
      expect(connection).not_to be_finished
    end

    it "rejects a borrowed connection closed by its owner" do
      connection = connection_class.new
      provider = described_class.from_connection(connection)
      connection.close
      expect { provider.with_connection {} }.to raise_error(ValueRecord::ConnectionClosedError)
    end

    it "serializes borrowed checkouts and releases the next thread after an error" do
      connection = connection_class.new
      provider = described_class.from_connection(connection)
      events = Queue.new
      worker = nil
      expect {
        provider.with_connection do
          worker = Thread.new { provider.with_connection { events << :second } }
          Thread.pass until worker.status == "sleep" || !worker.alive?
          events << :first
          raise "query"
        end
      }.to raise_error(RuntimeError, "query")
      expect(worker.join(2)).to equal(worker)
      worker.value
      expect(events.pop).to eq(:first)
      expect(events.pop).to eq(:second)
      expect(connection).not_to be_finished
    end
  end
end
