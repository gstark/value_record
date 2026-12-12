# frozen_string_literal: true

require "bigdecimal"
require "spec_helper"
require "support/fixtures"
require "value_record"

# Adapted from Active Record 8.1.4.1 null_relation, relation/{or,and,where,merging},
# calculations, batches and finder tests. See THIRD_PARTY_NOTICES.md for the MIT license.
RSpec.describe "Active Record relation and calculation compatibility" do
  let(:connection) { TestSupport::TestDatabase.connect }
  let(:adapter) { ValueRecord::Adapter.from_connection(connection) }
  let(:cache) { ValueRecord::Schema::Cache.for_adapter(adapter) }

  before(:context) do
    TestSupport::TestDatabase.setup!
    TestSupport::TestDatabase.with_connection { |conn| TestSupport::Fixtures.seed!(conn) }
  end

  after(:context) { TestSupport::TestDatabase.reset! }

  before do
    connection.exec("BEGIN")
    stub_const("User", model(:users))
    stub_const("Post", model(:posts))
    User.has_many :posts
    Post.belongs_to :user
  end

  after do
    connection.exec("ROLLBACK")
    connection.close
  end

  def model(table)
    klass = Class.new(ValueRecord::Record)
    klass.table_name = table
    klass.adapter = adapter
    klass.schema_cache = cache
    klass
  end

  def expect_no_sql(&block)
    expect(adapter.capture_queries(&block).application_events).to be_empty
  end

  def expect_binds(relation, values)
    query = relation.compiled_query
    expect(query.sql.scan(/\$\d+/)).to eq((1..values.size).map { |n| "$#{n}" })
    expect(query.binds).to eq(values)
  end

  describe "none" do
    def check_finders(scope)
      expect(scope.to_a).to eq([])
      expect(scope.first).to be_nil
      expect(scope.first(2)).to eq([])
      expect(scope.last).to be_nil
      expect(scope.last(2)).to eq([])
      expect(scope.take).to be_nil
      expect(scope.take(2)).to eq([])
      expect(scope.find_by(id: 42)).to be_nil
      expect { scope.first! }.to raise_error(ValueRecord::RecordNotFound)
      expect { scope.last! }.to raise_error(ValueRecord::RecordNotFound)
      expect { scope.take! }.to raise_error(ValueRecord::RecordNotFound)
      expect { scope.find(42) }.to raise_error(ValueRecord::RecordNotFound)
      expect { scope.find([42, 43]) }.to raise_error(ValueRecord::RecordNotFound)
      expect { scope.find_by!(id: 42) }.to raise_error(ValueRecord::RecordNotFound)
      expect(scope.exists?).to be(false)
      expect(scope.exists?(42)).to be(false)
      expect(scope.any?).to be(false)
      expect(scope.none?).to be(true)
      expect(scope.empty?).to be(true)
    end

    def check_calculations(scope, grouped:)
      expect(scope.count).to eq(grouped ? {} : 0)
      expect(scope.sum(:id)).to eq(grouped ? {} : 0)
      expect(scope.minimum(:id)).to eq(grouped ? {} : nil)
      expect(scope.maximum(:id)).to eq(grouped ? {} : nil)
      expect(scope.average(:id)).to eq(grouped ? {} : nil)
      expect(scope.group(:company_id).count).to eq({})
      expect(scope.pluck(:id)).to eq([])
      expect(scope.pick(:id)).to be_nil
      expect(scope.ids).to eq([])
    end

    # ValueRecord rejects unsupported batch clauses (order, group, non-distinct
    # has_many joins) and unsupported bulk write clauses before execution, even
    # when the relation is empty.
    def check_batches(scope, unsupported:)
      if unsupported
        expect { scope.find_each.to_a }.to raise_error(ArgumentError, /batching cannot use/)
        expect { scope.find_in_batches.to_a }.to raise_error(ArgumentError, /batching cannot use/)
      else
        expect { |block| scope.find_each(&block) }.not_to yield_control
        expect { |block| scope.find_in_batches(&block) }.not_to yield_control
      end
    end

    def check_writes(scope, unsupported:)
      if unsupported
        expect { scope.update_all(bio: "x") }.to raise_error(ArgumentError, /Bulk writes do not support/)
        expect { scope.delete_all }.to raise_error(ArgumentError, /Bulk writes do not support/)
      else
        expect(scope.update_all(bio: "x")).to eq(0)
        expect(scope.delete_all).to eq(0)
      end
    end

    {
      plain: ->(r) { r },
      where: ->(r) { r.where(active: true) },
      order: ->(r) { r.order(:id) },
      limit: ->(r) { r.limit(2) },
      joins: ->(r) { r.joins(:posts) },
      includes: ->(r) { r.includes(:posts) },
      group: ->(r) { r.group(:company_id) },
      distinct: ->(r) { r.distinct },
      select: ->(r) { r.select(:id) },
      combined: ->(r) { r.where(active: true).order(:id).limit(2).joins(:posts).includes(:posts).group(:company_id).distinct.select(:id) }
    }.each do |chain, build|
      it "runs no application SQL for #{chain} and all terminal operations", :aggregate_failures do
        expect_no_sql do
          scope = build.call(User.none)
          check_finders(scope)
          check_calculations(scope, grouped: %i[group combined].include?(chain))
          check_batches(scope, unsupported: %i[order joins group combined].include?(chain))
          check_writes(scope, unsupported: !%i[plain where includes].include?(chain))
        end
      end
    end

    it "acts as the identity for OR and absorbs AND and merge" do
      user = User.where(id: 42)
      expect(User.none.or(user).ids).to eq([42])
      expect(user.or(User.none).ids).to eq([42])
      expect_no_sql do
        expect(User.none.or(User.none).to_a).to eq([])
        expect(user.and(User.none).to_a).to eq([])
        expect(User.none.and(user).to_a).to eq([])
        expect(user.merge(User.none).to_a).to eq([])
      end
    end

    it "matches no posts when used as a subquery" do
      expect(Post.count).to be_positive
      expect(Post.where(user_id: User.none.select(:id)).to_a).to eq([])
    end
  end

  describe "predicate composition" do
    it "removes restrictions when either OR operand has no filter" do
      filtered = User.where(id: 42)
      [User.all.or(filtered), filtered.or(User.all)].each do |relation|
        expect_binds(relation, [])
        expect(relation.order(:id).ids).to eq([42, 43, 44, 45, 46])
      end
      expect_binds(filtered.or(filtered), ["42"])
      expect(filtered.or(filtered).ids).to eq([42])
    end

    it "keeps the binds of 64 two-column branches in branch order" do
      pairs = (1..64).map { |id| [id, id.even? ? 1 : 2] }
      relation = pairs.map { |id, company| User.where(id: id, company_id: company) }.reduce(&:or)
      expect_binds(relation, pairs.flatten.map(&:to_s))
      expect(relation.order(:id).ids).to eq([42, 45])
    end

    it "renumbers nested and joined binds after replacing filters" do
      joined = User.joins(:posts)
      left = joined.where(id: 42).where(ValueRecord::SqlExpression.new("posts.title = ?", "News"))
      right = joined.where(posts: {id: 3}).where(ValueRecord::SqlExpression.new("users.first_name = :name", name: "Alex"))
      relation = left.or(right)
        .and(joined.where.not(last_name: "Kim").or(joined.where(id: 46)))
        .where(company_id: 2, active: false, posts: {published: false})
        .merge(Post.where(published: true))
        .merge(User.where(active: true))
        .rewhere(company_id: 1)
      expect_binds(relation, %w[42 News 3 Alex Kim 46 t t 1])
      expect(relation.order(:id).ids).to eq([42, 43])
    end

    it "keeps subquery binds between the surrounding filters" do
      authors = User.where.not(id: 43).where(ValueRecord::SqlExpression.new("company_id = :company", company: 1))
      posts = Post.where(published: true).where(user_id: authors.select(:id), title: "News")
      expect_binds(posts, ["t", "43", 1, "News"])
      expect(posts.ids).to eq([1])
    end

    it "distinguishes replacement, intersection and union of the same column" do
      left = User.where(id: [42, 43])
      right = User.where(id: [43, 44])
      expect(left.merge(right).order(:id).ids).to eq([43, 44])
      expect(left.and(right).ids).to eq([43])
      expect(left.or(right).order(:id).ids).to eq([42, 43, 44])
    end

    it "combines named scopes and preserves ordering inside a scope" do
      User.scope :inactive, -> { where(active: false) }
      User.scope :featured, -> { where(id: 42).or(inactive) }
      expect(User.where(id: 46).or(User.inactive).order(:id).ids).to eq([44, 46])
      expect(User.order(id: :desc).featured.ids).to eq([44, 42])
    end

    it "removes all or selected filters from the second branch" do
      left = User.where(company_id: 1).where(id: 42).where.not(id: 43)
      expect(left.or(left.unscope(:where).where(id: 44)).order(:id).ids).to eq([42, 44])
      combined = left.or(left.unscope(where: :id).where(first_name: "Alex"))
      expect_binds(combined, %w[1 42 43 Alex])
      expect(combined.order(:id).ids).to eq([42, 43])
    end

    context "with grouped filters" do
      let(:groups) { User.where(active: true).group(:company_id) }
      let(:large) { groups.having(ValueRecord::SqlExpression.new("COUNT(*) > ?", 1)) }
      let(:second) { groups.having(ValueRecord::SqlExpression.new("company_id = :id", id: 2)) }

      it "combines HAVING predicates with OR over the same rows" do
        combined = large.or(second)
        expect_binds(combined, ["t", 1, 2])
        expect(combined.count).to eq(1 => 2, 2 => 1)
        expect(large.or(groups).count).to eq(1 => 2, 2 => 1, nil => 1)
        expect(groups.or(large).count).to eq(1 => 2, 2 => 1, nil => 1)
      end

      it "combines HAVING predicates with AND over the same rows" do
        combined = large.and(second)
        expect_binds(combined, ["t", 1, 2])
        expect(combined.count).to eq({})
        expect(groups.and(large).count).to eq(1 => 2)
      end

      it "rejects changes to both WHERE and HAVING in the same operation" do
        other = second.rewhere(active: false)
        expect { large.or(other) }.to raise_error(ArgumentError, /structurally compatible.*:having/)
        expect { large.and(other) }.to raise_error(ArgumentError, /structurally compatible.*:having/)
      end
    end

    it "treats an empty table filter as false and an empty top-level hash as unfiltered" do
      expect(User.where({}).count).to eq(5)
      expect(User.where(users: {}).count).to eq(0)
      expect(User.where(users: {}).or(User.where(id: 42)).ids).to eq([42])
      expect(User.where.not(users: {}).count).to eq(5)
    end

    it "matches no rows for an empty joined table filter" do
      expect(User.joins(:posts).where(posts: {}).ids).to eq([])
    end
  end

  describe "calculations" do
    it "filters, orders and paginates groups before returning each aggregate" do
      groups = User.group(:company_id).having(ValueRecord::SqlExpression.new("COUNT(*) >= ?", 2))
      page = groups.order(:company_id).limit(1).offset(1)
      expect(page.count).to eq(2 => 2)
      expect(page.sum(:id)).to eq(2 => 89)
      expect(page.average(:id)).to eq(2 => BigDecimal("44.5"))
      expect(page.minimum(:id)).to eq(2 => 44)
      expect(page.maximum(:id)).to eq(2 => 45)
      expect(groups.order(:company_id).offset(2).count).to eq({})
    end

    it "orders by the aggregate with a tie breaker and retains null group keys" do
      groups = User.group(:company_id)
      expect(groups.order(User.arel_table[:id].count.desc, :company_id).limit(1).count).to eq(1 => 2)
      expect(groups.order(:company_id).limit(2).offset(1).count.to_a).to eq([[2, 2], [nil, 1]])
    end

    it "counts and sums joined rows or distinct values" do
      authors = User.joins(:posts)
      expect(authors.count).to eq(4)
      expect(authors.distinct.count).to eq(3)
      expect(authors.sum(:id)).to eq(171)
      expect(authors.distinct.sum(:id)).to eq(129)
      expect(authors.group(:company_id).sum(:id)).to eq(1 => 127, 2 => 44)
      expect(authors.group(:company_id).distinct.sum(:id)).to eq(1 => 85, 2 => 44)
    end

    it "preserves authors without posts in outer-join groups" do
      authors = User.left_joins(:posts).group(:id)
      post_id = Post.arel_table[:id]
      expect(authors.count).to eq(42 => 2, 43 => 1, 44 => 1, 45 => 1, 46 => 1)
      expect(authors.count(post_id)).to eq(42 => 2, 43 => 1, 44 => 1, 45 => 0, 46 => 0)
      expect(authors.sum(post_id)).to eq(42 => 3, 43 => 3, 44 => 4, 45 => 0, 46 => 0)
    end

    it "preserves exact decimals across negative, zero and fractional values" do
      connection.exec(<<~SQL)
        CREATE TABLE entries (id serial PRIMARY KEY, amount numeric(32, 18));
        INSERT INTO entries (amount) VALUES
          (-123456789.000000000000000001), (0), (123456789.000000000000000007)
      SQL
      entries = model(:entries)
      expect(entries.sum(:amount)).to eql(BigDecimal("0.000000000000000006"))
      expect(entries.average(:amount)).to eql(BigDecimal("0.000000000000000002"))
      expect(entries.minimum(:amount)).to eql(BigDecimal("-123456789.000000000000000001"))
      expect(entries.maximum(:amount)).to eql(BigDecimal("123456789.000000000000000007"))
    end
  end

  describe "keyset batches" do
    def check_batches_for(keys, expected, **options)
      rows = keys.find_each(batch_size: 2, **options)
      expect(rows.map(&:id)).to eq(expected)
      batches = keys.find_in_batches(batch_size: 2, **options)
      expect(batches.map { |batch| batch.map(&:id) }).to eq(expected.each_slice(2).to_a)
    end

    it "crosses zero in both directions with inclusive bounds" do
      connection.exec(<<~SQL)
        CREATE TABLE signed_keys (id bigint PRIMARY KEY);
        INSERT INTO signed_keys VALUES (1), (-100), (50), (-50), (0), (-1)
      SQL
      keys = model(:signed_keys)
      ids = [-100, -50, -1, 0, 1, 50]
      check_batches_for(keys, ids, order: :asc)
      check_batches_for(keys, ids.reverse, order: :desc)
      check_batches_for(keys, [-50, -1, 0, 1], start: -50, finish: 1, order: :asc)
      check_batches_for(keys, [1, 0, -1, -50], start: 1, finish: -50, order: :desc)
    end

    it "advances text cursors in lexical order" do
      connection.exec(<<~SQL)
        CREATE TABLE text_keys (id text COLLATE "C" PRIMARY KEY);
        INSERT INTO text_keys VALUES ('alpha'), ('beta'), ('gamma'), ('delta')
      SQL
      keys = model(:text_keys)
      check_batches_for(keys, %w[alpha beta delta gamma])
      check_batches_for(keys, %w[gamma delta beta], order: :desc, start: "gamma", finish: "beta")
    end

    it "visits each UUID once in both directions" do
      connection.exec(<<~SQL)
        CREATE TABLE uuid_keys (id uuid PRIMARY KEY);
        INSERT INTO uuid_keys SELECT md5(i::text)::uuid FROM generate_series(1, 7) AS i
      SQL
      keys = model(:uuid_keys)
      ids = connection.exec("SELECT id FROM uuid_keys ORDER BY id").column_values(0)
      check_batches_for(keys, ids)
      check_batches_for(keys, ids.reverse, order: :desc)
    end
  end

  describe "find" do
    it "casts keys before deduplication and preserves first occurrence order" do
      expect(User.find([42, "42", 43, "043"]).map(&:id)).to eq([42, 43])
      ids = ["043", 43, 42, "42", 45]
      expect(User.find(ids).map(&:id)).to eq([43, 42, 45])
      expect(User.limit(1).offset(1).find(ids).map(&:id)).to eq([42])
      expect(User.order(:id).find(ids).map(&:id)).to eq([42, 43, 45])
    end
  end
end
