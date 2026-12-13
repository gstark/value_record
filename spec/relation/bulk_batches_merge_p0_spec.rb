# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe ValueRecord::Relation, "bulk writes, batches and correlated merges" do
  before(:context) { TestSupport::TestDatabase.ensure_database! }

  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      @adapter = ValueRecord::Adapter.from_connection(connection)
      connection.exec(<<~SQL)
        CREATE TEMP TABLE users (id bigint PRIMARY KEY, active boolean, price$usd$ int);
        INSERT INTO users VALUES (1, true, 1), (2, false, 2);
      SQL
      example.run
    end
  end

  before do
    stub_const("User", Class.new(ValueRecord::Record))
    User.adapter = @adapter
  end

  [
    ["id = ? OR true", 1],
    ["id = :id OR true", {id: 1}],
    ["id = 1 -- note\r OR true"],
    ["(id = 1)OR(1 = 1)"],
    ["id = 1 OR(true)"],
    ["price$usd$ = 1 OR true"],
    ["TRUE AND TRUE"],
    ["1 = 1 AND (2 = 2)"],
    ["(true)AND(true)"],
    ["NOT (1 = 0)"],
    ["NOT FALSE"],
    ["NOT (1 = 2)"],
    ["NOT (id = ? AND FALSE)", 1]
  ].each do |sql, *binds|
    it "requires explicit permission for #{sql.inspect}" do
      expression = if binds.first.is_a?(Hash)
        ValueRecord::SqlExpression.new(sql, **binds.first)
      else
        ValueRecord::SqlExpression.new(sql, *binds)
      end
      scope = User.where(expression)
      expect { scope.update_all(active: false) }.to raise_error(ArgumentError, /allow_unfiltered/)
      expect { scope.delete_all }.to raise_error(ArgumentError, /allow_unfiltered/)
    end
  end

  it "keeps binds opaque and respects quoting and boolean precedence" do
    [
      ["id = ?", 1],
      ["id = ? OR id = ?", 1, 3],
      ["id = 1 OR true AND false"],
      ["NOT (id = 2 OR FALSE)"],
      ["id = 1 AND $tag$ OR true $tag$ = ' OR true '"]
    ].each do |sql, *binds|
      expect(User.where(ValueRecord::SqlExpression.new(sql, *binds)).update_all(active: true)).to eq(1)
    end
  end

  it "rolls back earlier writes when find_each exhausts application inputs" do
    inputs = [false].each
    seen = []
    expect do
      @adapter.transaction do
        User.find_each do |user|
          active = inputs.next
          seen << [user.id, active]
          User.where(id: user.id).update_all(active:)
        end
        :success
      end
    end.to raise_error(StopIteration)
    expect(seen).to eq([[1, false]])
    expect(User.find(1).active).to be(true)
  end

  it "propagates StopIteration from a find_in_batches block" do
    inputs = [1].each
    expect { User.find_in_batches(batch_size: 1) { inputs.next } }.to raise_error(StopIteration)
  end

  context "when merge gives the author join a new alias" do
    before do
      stub_const("Post", Class.new(ValueRecord::Record))
      Post.adapter = @adapter
      Post.belongs_to :author, class_name: "User"
      Post.belongs_to :editor, class_name: "User"
      @adapter.execute("CREATE TEMP TABLE posts (id bigint PRIMARY KEY, author_id bigint, editor_id bigint)")
      @adapter.execute("CREATE TEMP TABLE signoffs (post_id bigint, user_id bigint)")
      @adapter.execute("INSERT INTO posts VALUES (10, 1, 2), (20, 2, 1)")
      @adapter.execute("INSERT INTO signoffs VALUES (10, 1), (20, 1)")
    end

    let(:users) { User.arel_table }
    let(:posts) { Post.arel_table }
    let(:signoffs) { ValueRecord::Arel::Table.new(:signoffs) }

    def merged(subquery)
      Post.joins(:editor).merge(Post.joins(:author).where(posts[:id].in(subquery)))
    end

    it "checks signoffs from the author, not the editor" do
      query = signoffs.project(signoffs[:post_id]).where(signoffs[:user_id].eq(users[:id]))
      expect(merged(query).to_a.map(&:id)).to eq([10])
    end

    it "keeps references to users local when FROM defines users" do
      query = users.project(posts[:id]).where(users[:active].eq(true))
      expect(merged(query).to_a.map(&:id)).to contain_exactly(10, 20)
    end

    it "keeps references to users local when JOIN defines users" do
      query = signoffs.join(users).on(signoffs[:user_id].eq(users[:id])).project(signoffs[:post_id])
      expect(merged(query).to_a.map(&:id)).to contain_exactly(10, 20)
    end

    it "keeps the outer reference when the local users table has a different alias" do
      local = users.alias("reviewers")
      query = ValueRecord::Arel::SelectManager.new(local).project(posts[:id]).where(users[:active].eq(true))
      expect(merged(query).to_a.map(&:id)).to eq([10])
    end

    it "rejects opaque predicates when the subquery can reference the outer join" do
      query = signoffs.project(signoffs[:post_id]).where(ValueRecord::SqlExpression.new("users.id = ?", 1))
      expect { merged(query) }.to raise_error(ArgumentError, /joined table aliases are remapped/)
    end
  end
end
