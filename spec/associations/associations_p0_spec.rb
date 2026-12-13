# frozen_string_literal: true

require "spec_helper"
require "support/test_database"
require "value_record"

RSpec.describe "Association keys and alternate tables" do
  before(:context) { TestSupport::TestDatabase.setup! }
  after(:context) { TestSupport::TestDatabase.reset! }

  around do |example|
    TestSupport::TestDatabase.with_connection do |connection|
      @connection = connection
      @adapter = ValueRecord::Adapter.from_connection(connection)
      example.run
    end
  end

  def model(name, table, base = ValueRecord::Record)
    klass = stub_const(name, Class.new(base))
    klass.table_name = table
    klass.adapter = @adapter
    klass
  end

  it "uses the catalog key for joins and preloads before and after target hydration" do
    @connection.exec(<<~SQL)
      CREATE TEMP TABLE authors (code integer PRIMARY KEY, id integer);
      CREATE TEMP TABLE articles (id integer PRIMARY KEY, author_id integer);
      INSERT INTO authors VALUES (7, 99);
      INSERT INTO articles VALUES (1, 7);
    SQL
    model("Author", :authors)
    model("Article", :articles).belongs_to :author

    expect(Author).not_to be_schema_loaded
    queries = Array.new(2) do
      join = Article.joins(:author).to_sql
      capture = @adapter.capture_queries { Article.includes(:author).to_a }
      expect(capture.result.first.association(:author)).to eq(Author.first)
      [join, capture.application_events.last.sql]
    end
    expect(queries.first).to eq(queries.last)
    expect(queries.first.first).to include('ON "authors"."code" = "articles"."author_id"')
    expect(queries.first.last).to include('WHERE "authors"."code"')
  end

  it "binds inherited associations to the subclass table and primary key" do
    @connection.exec(<<~SQL)
      CREATE TEMP TABLE deriveds (id integer, code integer PRIMARY KEY);
      CREATE TEMP TABLE children (id integer PRIMARY KEY, parent_id integer);
      INSERT INTO deriveds VALUES (1, 7);
      INSERT INTO children VALUES (2, 7);
    SQL
    model("Base", :bases).has_many :children, class_name: "Child", foreign_key: :parent_id
    model("Derived", :deriveds, Base).fields :id, :code, primary_key: :code
    model("Child", :children)

    reflection = Derived.reflect_on_association(:children)
    expect(reflection.owner_class).to be(Derived)
    expect(Derived.reflect_on_association!(:children)).to equal(reflection).and be_frozen
    expect(Base.reflect_on_association(:children).owner_class).to be(Base)
    expect(Derived.joins(:children).to_sql).to include('ON "children"."parent_id" = "deriveds"."code"')
    expect(Derived.includes(:children).to_a.first.association(:children).map(&:id)).to eq([2])
  end

  context "with an alternate target table" do
    before do
      @connection.exec(<<~SQL)
        CREATE TEMP TABLE items (id integer PRIMARY KEY, name text);
        CREATE TEMP TABLE archived_items (id integer PRIMARY KEY, label text, owner_id integer);
        CREATE TEMP TABLE owners (id integer PRIMARY KEY, item_id integer);
        INSERT INTO items VALUES (1, 'live');
        INSERT INTO archived_items VALUES (1, 'archived', 9);
        INSERT INTO owners VALUES (9, 1);
      SQL
      model("Item", :items)
      model("Owner", :owners)
      schema = @connection.exec("SELECT pg_my_temp_schema()::regnamespace::text").getvalue(0, 0)
      options = {class_name: "Item", table_name: "#{schema}.archived_items"}
      Owner.belongs_to :item, **options
      Owner.has_many :archives, **options
      Owner.has_one :archive, **options
    end

    it "loads frozen projections that cannot update or delete live rows" do
      owner = Owner.includes(:item, :archives, :archive).to_a.first
      item = owner.association(:item)
      expect(item).to be_a(ValueRecord::Projection).and be_frozen
      expect(item.label).to eq("archived")
      expect(owner.association(:archive)).to eq(item)
      expect(owner.association(:archives)).to eq([item])
      expect { Item.update!(item, name: "changed") }.to raise_error(TypeError)
      expect { Item.delete!(item) }.to raise_error(TypeError)
      expect(Item.first.name).to eq("live")
    end

    it "preserves the target schema, types and generated readers" do
      live = Item.first
      members = Item.members
      types = Item.attribute_types
      Owner.includes(:item).to_a
      expect(Item.members).to equal(members)
      expect(Item.attribute_types).to equal(types)
      expect(live.name).to eq("live")
      expect(live).not_to respond_to(:label)
      expect(Item.new(id: 2, name: "ok").name).to eq("ok")
    end

    it "rejects nested preloads through a projection before loading targets" do
      Item.belongs_to :owner
      owners = Owner.all.to_a
      capture = @adapter.capture_queries do
        expect { ValueRecord::Associations::Preloader.preload(owners, {item: :owner}) }
          .to raise_error(ValueRecord::Associations::InvalidAssociationError, /item.*projection/)
      end
      expect(capture.count).to eq(0)
    end
  end

  %w[float8 numeric].each do |type|
    context "with #{type} NaN keys" do
      before do
        @connection.exec(<<~SQL)
          CREATE TEMP TABLE parents (id integer PRIMARY KEY, code #{type});
          CREATE TEMP TABLE children (id integer PRIMARY KEY, parent_code #{type});
          INSERT INTO parents VALUES (1, 'NaN');
          INSERT INTO children VALUES (2, 'NaN');
        SQL
        model("Parent", :parents)
        model("Child", :children)
        options = {primary_key: :code, foreign_key: :parent_code}
        Parent.has_many :children, class_name: "Child", **options
        Parent.has_one :child, **options
        Child.belongs_to :parent, **options
      end

      it "matches NaN in both directions for singular and collection preloads" do
        parent = Parent.includes(:children, :child).to_a.first
        expect(parent.association(:children).map(&:id)).to eq([2])
        expect(parent.association(:child).id).to eq(2)
        expect(Child.includes(:parent).to_a.first.association(:parent).id).to eq(1)
      end

      it "keeps ordinary keys in the same parameterized query as NaN" do
        @connection.exec("INSERT INTO parents VALUES (3, 4); INSERT INTO children VALUES (4, 4)")
        capture = @adapter.capture_queries { Parent.order(:id).includes(:children).to_a }
        expect(capture.application_events.map(&:bind_count)).to eq([0, 2])
        expect(capture.result.map { |parent| parent.association(:children).map(&:id) }).to eq([[2], [4]])
      end

      it "rejects ambiguous has_one matches" do
        @connection.exec("INSERT INTO children VALUES (3, 'NaN')")
        expect { Parent.includes(:child).to_a }.to raise_error(ValueRecord::Associations::AmbiguousHasOneError)
      end

      it "queries repeated NaN owner keys in one batch" do
        @connection.exec("INSERT INTO children VALUES (3, 'NaN')")
        children = Child.all.to_a
        capture = @adapter.capture_queries do
          ValueRecord::Associations::Preloader.preload(children, :parent, batch_size: 1)
        end
        expect(capture.count).to eq(1)
        expect(capture.result.map { |child| child.association(:parent).id }).to eq([1, 1])
      end
    end
  end
end
