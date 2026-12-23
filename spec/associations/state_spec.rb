# frozen_string_literal: true

require "bundler"
require "open3"
require "spec_helper"
require "value_record/associations"
require "value_record/record"

RSpec.describe ValueRecord::Record, "association state" do
  def model(name, *fields)
    type = stub_const(name, Class.new(ValueRecord::Record).extend(ValueRecord::Associations::Declarations))
    type.fields(*fields)
    type
  end

  def load_associations(record, values)
    record.class.send(:with_loaded_associations, record, values)
  end

  def expect_same_value(loaded, original)
    expect(loaded).to eq(original)
    expect(loaded).to eql(original)
    expect(loaded.hash).to eq(original.hash)
    expect(loaded.to_h).to eq(original.to_h)
    expect(loaded.members).to eq(original.members)
    expect(loaded.deconstruct).to eq(original.deconstruct)
    expect(loaded.deconstruct_keys(nil)).to eq(original.to_h)
    expect(loaded.deconstruct_keys(loaded.loaded_associations.keys)).to eq({})
    expect(loaded.changes).to eq(original.changes)
    expect(loaded.changed?).to be(original.changed?)
    expect(loaded.persisted?).to be(original.persisted?)
    expect(loaded.instance_variable_get(:@__vr_baseline)).to equal(original.instance_variable_get(:@__vr_baseline))
  end

  before do
    model("User", :id, :company_id, :first_name)
    User.belongs_to :company
    User.has_one :profile
    User.has_many :posts
  end

  let(:user) { User.send(:from_read_row, {id: 1, company_id: 2, first_name: "Sam"}) }

  it "starts unloaded and reports the model and association on access" do
    expect(user.loaded_associations).to eq({}).and be_frozen
    expect(User.new.loaded_associations).to equal(user.loaded_associations)
    expect(user.association_loaded?("company")).to be(false)
    expect { user.association(:company) }
      .to raise_error(ValueRecord::Associations::AssociationNotLoadedError, /company.*User/)
  end

  it "rejects undeclared names even on a model without declarations" do
    plain = Class.new(ValueRecord::Record) { fields :id }.new
    [user, plain].each do |record|
      [:missing, "missing", nil, 1].each do |name|
        expect { record.association_loaded?(name) }.to raise_error(ValueRecord::Associations::AssociationError)
        expect { record.association(name) }.to raise_error(ValueRecord::Associations::AssociationError)
      end
    end
  end

  it "distinguishes loaded nil and empty results from missing entries across successive loads" do
    expect(User).not_to respond_to(:with_loaded_associations)
    singular = load_associations(user, "company" => nil, "profile" => nil)
    loaded = load_associations(singular, posts: [])

    expect(loaded).to be_frozen
    expect(loaded).not_to equal(singular)
    expect(loaded.loaded_associations).to eq(company: nil, profile: nil, posts: []).and be_frozen
    expect(loaded.association_loaded?(:company)).to be(true)
    expect(loaded.association("company")).to be_nil
    expect(loaded.association_loaded?("profile")).to be(true)
    expect(loaded.association(:profile)).to be_nil
    expect(loaded.association_loaded?(:posts)).to be(true)
    expect(loaded.association("posts")).to eq([]).and be_frozen
    expect(singular.association_loaded?(:posts)).to be(false)
    expect(user.loaded_associations).to be_empty
  end

  it "requires an exact owner instance, a Hash and distinct declared names" do
    subclass = Class.new(User) { fields :id }
    expect { User.send(:with_loaded_associations, subclass.new, {}) }.to raise_error(TypeError)
    expect { load_associations(user, []) }.to raise_error(ArgumentError, /Hash/)
    expect { load_associations(user, unknown: nil) }
      .to raise_error(ValueRecord::Associations::AssociationError, /unknown.*User/)
    expect { load_associations(user, :company => nil, "company" => nil) }
      .to raise_error(ValueRecord::Associations::InvalidAssociationError, /duplicate.*company/)
  end

  it "checks singular targets and each collection member against the declared class" do
    model("Company", :id)
    model("Profile", :id)
    model("Post", :id)
    post = Post.new(id: 3)
    [{company: []}, {company: post}, {profile: "bad"}, {profile: user},
      {posts: nil}, {posts: post}, {posts: [post, nil]}, {posts: [post, user]}].each do |values|
      expect { load_associations(user, values) }.to raise_error(TypeError, /#{values.keys.first}/)
    end

    company = Class.new(Company) { fields :id }.new(id: 2)
    profile = Profile.new(id: 4)
    posts = [post]
    loaded = load_associations(user, company:, profile:, posts:)
    posts.clear

    expect(loaded.association(:company)).to equal(company)
    expect(loaded.association(:profile)).to equal(profile)
    expect(loaded.association(:posts)).to eq([post]).and be_frozen
    expect(loaded.association(:posts).first).to equal(post)
    expect(loaded).not_to respond_to(:company, :profile, :posts)
  end

  it "still requires records when the target class cannot be resolved" do
    User.belongs_to :manager, class_name: "MissingManager"
    User.has_many :reports, class_name: "MissingReport"
    expect { load_associations(user, manager: "bad") }.to raise_error(TypeError)
    expect { load_associations(user, reports: [1]) }.to raise_error(TypeError)

    loaded = load_associations(user, manager: user, reports: [user])
    expect(loaded.association(:manager)).to equal(user)
    expect(loaded.association(:reports)).to eq([user])
  end

  it "keeps mutable record copies out of the frozen graph without freezing caller data" do
    company = model("Company", :id).new(id: 2).dup
    post = model("Post", :id).new(id: 3).dup
    loaded = load_associations(user, company:, posts: [post])

    expect(loaded.association(:company)).to eql(company).and be_frozen
    expect(loaded.association(:posts).first).to eql(post).and be_frozen
    expect(company).not_to be_frozen
    expect(post).not_to be_frozen
  end

  it "copies even an empty collection supplied by a previous load" do
    loaded = load_associations(user, posts: [])
    reloaded = load_associations(loaded, loaded.loaded_associations)

    expect(reloaded.association(:posts)).to eq([]).and be_frozen
    expect(reloaded.association(:posts)).not_to equal(loaded.association(:posts))
  end

  it "keeps unrelated associations and compares foreign keys to the current value with eql?" do
    company = model("Company", :id).new(id: 2)
    loaded = load_associations(user, company:, profile: nil, posts: [])
    renamed = loaded.with(first_name: "Samuel", company_id: 2)

    expect(renamed.association(:company)).to equal(company)
    expect(renamed.changes).to eq(first_name: ["Sam", "Samuel"])
    [nil, 99, 2.0].each do |key|
      changed = renamed.with("company_id" => key)
      expect(changed.loaded_associations).to eq(profile: nil, posts: []).and be_frozen
      expect { changed.association(:company) }.to raise_error(ValueRecord::Associations::AssociationNotLoadedError)
    end
    expect(loaded.association(:company)).to equal(company)

    missing = load_associations(user.with(company_id: nil), company: nil)
    reverted = missing.with(company_id: 2)
    expect(reverted.changed?).to be(false)
    expect(reverted.association_loaded?(:company)).to be(false)
  end

  it "invalidates has_one and has_many by the owner key, including custom keys" do
    User.has_many :articles, primary_key: :first_name
    User.has_one :badge, primary_key: :first_name
    User.belongs_to :sponsor, foreign_key: :company_id
    loaded = load_associations(User.new(id: 1, first_name: "Sam"),
      profile: nil, posts: [], articles: [], badge: nil, sponsor: nil)

    reassigned = loaded.with(id: 2)
    expect(reassigned.loaded_associations).to eq(articles: [], badge: nil, sponsor: nil)
    expect(reassigned).to be_new_record
    expect(reassigned.changes).to eq({})
    expect(loaded.with(first_name: "Samuel").loaded_associations).to eq(profile: nil, posts: [], sponsor: nil)
    expect(loaded.with(company_id: 1).association_loaded?(:sponsor)).to be(false)
    expect(loaded.with(id: 1).loaded_associations).to eq(loaded.loaded_associations)
  end

  it "clears loaded state when writing or rebaselining a clean snapshot" do
    loaded = load_associations(user, company: nil, posts: [])
    written = User.send(:from_write_row, loaded, user.to_h)
    clean = User.send(:rebaseline_unchanged, loaded)
    reverted = User.send(:rebaseline_unchanged, loaded.with(first_name: "Sam"))

    [written, clean, reverted].each do |snapshot|
      expect(snapshot.loaded_associations).to equal(user.loaded_associations)
      expect(snapshot).to be_persisted
      expect(snapshot).not_to be_changed
    end
    expect(loaded.association_loaded?(:company)).to be(true)
  end

  it "keeps fields named like association accessors available through the attribute hash" do
    model("Entry", :id, :association, :loaded_associations).has_many :posts
    attributes = {id: 1, association: "owner", loaded_associations: nil}
    entry = Entry.send(:from_read_row, attributes)
    expect(Entry.send(:rebaseline_unchanged, entry)).to equal(entry)

    loaded = load_associations(entry, posts: [])
    expect(loaded.association(:posts)).to eq([])
    expect(loaded.loaded_associations).to eq(posts: [])
    expect(loaded.to_h).to eq(attributes)
    expect(Entry.send(:rebaseline_unchanged, loaded).association_loaded?(:posts)).to be(false)
  end

  it "keeps a nested graph out of the record value and prints only direct association names" do
    model("Company", :id).has_many :users
    model("Post", :id, :author_id).belongs_to :author, class_name: "User"
    post = load_associations(Post.new(id: 5, author_id: 1), author: user)
    author = load_associations(user, posts: [post])
    company = load_associations(Company.new(id: 2), users: [author])
    edited = user.with(first_name: "Samuel")
    loaded = load_associations(edited, company:, posts: [post])

    expect_same_value(loaded, edited)
    expect(loaded.changes).to eq(first_name: ["Sam", "Samuel"])
    expect(loaded.inspect).to eq('#<User id=1, company_id=2, first_name="Samuel", loaded_associations=[:company, :posts]>')
    expect(loaded.to_s).to eq(loaded.inspect)
  end

  it "never traverses a cycle for equality, hashing, inspection, attributes or changes" do
    User.belongs_to :manager, class_name: "User"
    cyclic = user.dup
    cyclic.instance_variable_set(:@__vr_loaded_associations, {manager: cyclic}.freeze)
    cyclic.freeze

    expect(cyclic.association(:manager)).to equal(cyclic)
    expect_same_value(cyclic, user)
    expect(cyclic.inspect).to eq('#<User id=1, company_id=2, first_name="Sam", loaded_associations=[:manager]>')
    expect(cyclic.to_s).to eq(cyclic.inspect)
  end

  it "loads and reads associations without pg, Rails or Sequel", :isolation do
    script = <<~'RUBY'
      require "value_record/record"
      require "value_record/associations"

      class User < ValueRecord::Record
        extend ValueRecord::Associations::Declarations
        fields :id
        has_many :friends, class_name: "User"
      end

      user = User.new(id: 1)
      abort if user.association_loaded?(:friends)
      loaded = User.send(:with_loaded_associations, user, friends: [user])
      abort unless loaded.association("friends").first.equal?(user)
      abort unless loaded.with(id: 2).loaded_associations.empty?

      forbidden = %w[pg rails railties active_record activerecord active_model activemodel active_support activesupport sequel]
      gems = Gem.loaded_specs.keys & forbidden
      features = $LOADED_FEATURES.grep(%r{/(?:#{Regexp.union(forbidden)})(?:/|\.rb\z)})
      abort "Unexpected dependencies: #{gems + features}" unless gems.empty? && features.empty?
    RUBY

    Bundler.with_unbundled_env do
      _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-e", script)
      expect(status).to be_success, stderr
    end
  end
end
