# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Relation#merge with joined table aliases" do
  let(:authors) { Post.joins(:author) }
  let(:editors) { Post.joins(:editor) }
  let(:active) { ValueRecord::SqlExpression.new("users.active = ?", true) }

  before do
    stub_const("User", Class.new(ValueRecord::Record))
    stub_const("Post", Class.new(ValueRecord::Record))
    Post.belongs_to :author, class_name: "User"
    Post.belongs_to :editor, class_name: "User"
  end

  it "rejects literal SQL in WHERE when the editor join needs an alias" do
    incoming = editors.where(active)
    expect { authors.merge(incoming) }.to raise_error(ArgumentError, /joined table aliases are remapped/)
  end

  it "rejects literal SQL nested in a negated branch of OR" do
    incoming = editors.where(id: 1).where.not(active).or(editors.where(id: 2))
    expect { authors.merge(incoming) }.to raise_error(ArgumentError, /joined table aliases are remapped/)
  end

  %i[having group select].each do |clause|
    it "rejects literal SQL in #{clause.upcase} when the editor join needs an alias" do
      incoming = editors.public_send(clause, active)
      expect { authors.merge(incoming) }.to raise_error(ArgumentError, /joined table aliases are remapped/)
    end
  end

  it "rejects literal SQL inside an ORDER BY function" do
    incoming = editors.order(ValueRecord::Arel::Nodes::NamedFunction.new("BOOL_OR", [active]).asc)
    expect { authors.merge(incoming) }.to raise_error(ArgumentError, /joined table aliases are remapped/)
  end

  it "rejects an unbound SQL literal inside a projection" do
    incoming = editors.select(ValueRecord::Arel::Nodes::Count.new([ValueRecord::Arel.star]))
    expect { authors.merge(incoming) }.to raise_error(ArgumentError, /joined table aliases are remapped/)
  end

  context "with different author and editor activity" do
    before(:context) { TestSupport::TestDatabase.ensure_database! }

    around do |example|
      TestSupport::TestDatabase.with_connection do |connection|
        @adapter = ValueRecord::Adapter.from_connection(connection)
        connection.exec(<<~SQL)
          CREATE TEMP TABLE users (id bigint PRIMARY KEY, active boolean NOT NULL);
          CREATE TEMP TABLE posts (id bigint PRIMARY KEY, author_id bigint, editor_id bigint);
          INSERT INTO users VALUES (1, true), (2, false);
          INSERT INTO posts VALUES (10, 1, 2), (20, 2, 1);
        SQL
        example.run
      end
    end

    before { Post.adapter = User.adapter = @adapter }

    it "keeps literal SQL when both relations join the author" do
      expect(authors.merge(authors.where(active)).to_a.map(&:id)).to eq([10])
    end

    it "remaps a structured predicate to the editor join" do
      incoming = editors.where(users: {active: true})
      expect(authors.merge(incoming).to_a.map(&:id)).to eq([20])
    end
  end
end
