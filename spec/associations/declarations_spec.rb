# frozen_string_literal: true

require "bundler"
require "open3"
require "spec_helper"
require "value_record/associations"
require "value_record/record"

RSpec.describe ValueRecord::Associations::Declarations do
  def model(name)
    stub_const(name, Class.new(ValueRecord::Record).extend(described_class))
  end

  it "describes a belongs_to join from the owner's foreign key to the target's primary key" do
    model("Company")
    model("User").belongs_to :company

    reflection = User.reflect_on_association(:company)
    expect(reflection).to be_a(ValueRecord::Associations::Reflection).and be_frozen
    expect(reflection).to have_attributes(macro: :belongs_to, name: :company, owner_class: User,
      class_name: "Company", target_class: Company, table_name: "companies",
      foreign_key: :company_id, primary_key: :id)
    expect(reflection.class_name).to be_frozen
    expect(reflection).to be_belongs_to
    expect(reflection).not_to be_collection
    expect(reflection.join_keys).to eq(owner_key: :company_id, target_key: :id).and be_frozen
  end

  it "describes a has_one join using the owner's snake case name" do
    model("Profile")
    model("SiteUser").has_one :profile

    reflection = SiteUser.reflect_on_association(:profile)
    expect(reflection).to be_has_one
    expect(reflection).not_to be_collection
    expect(reflection).to have_attributes(class_name: "Profile", target_class: Profile,
      table_name: "profiles", foreign_key: :site_user_id, primary_key: :id)
    expect(reflection.join_keys).to eq(owner_key: :id, target_key: :site_user_id).and be_frozen
  end

  it "infers the singular target and owner key for a has_many collection" do
    model("BlogPost")
    model("User").has_many :blog_posts

    reflection = User.reflect_on_association(:blog_posts)
    expect(reflection).to be_has_many.and be_collection
    expect(reflection).to have_attributes(class_name: "BlogPost", target_class: BlogPost,
      table_name: "blog_posts", foreign_key: :user_id, primary_key: :id)
    expect(reflection.join_keys).to eq(owner_key: :id, target_key: :user_id).and be_frozen
  end

  it "infers common singular class names and plural tables" do
    model("User")
    {companies: "Company", categories: "Category", posts: "Post", users: "User",
     addresses: "Address", statuses: "Status", boxes: "Box", entries: "Entry"}.each do |name, target|
      model(target) unless target == "User"
      User.has_many name
      reflection = User.reflect_on_association(name)
      expect(reflection.class_name).to eq(target)
      expect(reflection.table_name).to eq(name.to_s)
    end
  end

  [%w[Company User Post], %w[Post User Company]].each do |order|
    it "resolves circular declarations in #{order.join(" -> ")} order" do
      order.each do |name|
        type = model(name)
        case name
        when "Company"
          type.has_many :users
        when "User"
          type.belongs_to :company
          type.has_many :posts
        when "Post"
          type.belongs_to :user
        end
      end

      expect(Company.reflect_on_association!(:users)).to have_attributes(target_class: User, table_name: "users",
        foreign_key: :company_id, primary_key: :id, join_keys: {owner_key: :id, target_key: :company_id})
      expect(User.reflect_on_association!(:company)).to have_attributes(target_class: Company, table_name: "companies",
        foreign_key: :company_id, primary_key: :id, join_keys: {owner_key: :company_id, target_key: :id})
      expect(User.reflect_on_association!(:posts)).to have_attributes(target_class: Post, table_name: "posts",
        foreign_key: :user_id, primary_key: :id, join_keys: {owner_key: :id, target_key: :user_id})
      expect(Post.reflect_on_association!(:user)).to have_attributes(target_class: User, table_name: "users",
        foreign_key: :user_id, primary_key: :id, join_keys: {owner_key: :user_id, target_key: :id})
    end
  end

  it "returns nil for an unknown association unless strict lookup is requested" do
    model("User")
    expect(User.reflect_on_association(:company)).to be_nil
    expect { User.reflect_on_association!(:company) }
      .to raise_error(ValueRecord::Associations::AssociationError, /company.*User/)
  end

  it "supports self-references with a shared foreign key" do
    model("Category")
    Category.belongs_to :parent, class_name: "Category", foreign_key: :parent_id
    Category.has_many :children, class_name: "Category", foreign_key: :parent_id

    expect(Category.reflect_on_association(:parent)).to have_attributes(target_class: Category,
      table_name: "categories", join_keys: {owner_key: :parent_id, target_key: :id})
    expect(Category.reflect_on_association(:children)).to have_attributes(target_class: Category,
      table_name: "categories", join_keys: {owner_key: :id, target_key: :parent_id})
  end

  it "keeps explicit names and keys independent of caller-owned strings" do
    model("User")
    class_name = +"User"
    table_name = +"directory"
    model("Post").belongs_to "owner", class_name:, table_name:, foreign_key: "owner_uuid", primary_key: "uuid"

    class_name.clear
    table_name.clear
    reflection = Post.reflect_on_association("owner")
    expect(reflection).to have_attributes(name: :owner, target_class: User, table_name: "directory",
      foreign_key: :owner_uuid, primary_key: :uuid, join_keys: {owner_key: :owner_uuid, target_key: :uuid})
    expect(reflection.class_name).to eq("User").and be_frozen
    expect(reflection.explicit_table_name).to eq("directory").and be_frozen
  end

  it "resolves names relative to the owner with top-level fallback and absolute overrides" do
    model("Account")
    model("Currency")
    model("Billing::Account").has_many :invoices
    model("Billing::Invoice").belongs_to :account
    Billing::Invoice.belongs_to :currency
    Billing::Invoice.belongs_to :external, class_name: "::Account"
    Account.has_one :bill, class_name: "Billing::Invoice"

    expect(Billing::Invoice.reflect_on_association(:account).target_class).to be(Billing::Account)
    expect(Billing::Invoice.reflect_on_association(:currency).target_class).to be(Currency)
    expect(Billing::Invoice.reflect_on_association(:external).target_class).to be(Account)
    expect(Billing::Account.reflect_on_association(:invoices)).to have_attributes(
      target_class: Billing::Invoice, table_name: "invoices", foreign_key: :account_id
    )
    expect(Account.reflect_on_association(:bill)).to have_attributes(target_class: Billing::Invoice, table_name: "invoices")
  end

  it "uses the configured primary key on the referenced side and the target table" do
    model("User").belongs_to :company
    model("Company").has_many :users
    def Company.primary_key = "uuid"
    def Company.table_name = "firms"

    expect(User.reflect_on_association(:company)).to have_attributes(
      table_name: "firms", primary_key: :uuid, join_keys: {owner_key: :company_id, target_key: :uuid}
    )
    expect(Company.reflect_on_association(:users)).to have_attributes(
      primary_key: :uuid, join_keys: {owner_key: :uuid, target_key: :company_id}
    )
  end

  it "reports missing targets only on resolution and retries after the class is defined" do
    model("User").belongs_to :employer, class_name: "Company", table_name: "firms"
    reflection = User.associations.fetch(:employer)

    expect(reflection.table_name).to eq("firms")
    expect { reflection.target_class }
      .to raise_error(ValueRecord::Associations::TargetClassNotFoundError, /Company.*User.*employer/)
    model("Company")
    expect(reflection.target_class).to be(Company)
  end

  it "rejects constants other than Record subclasses on resolution" do
    model("User").has_one :profile
    [Object.new, Module.new, Class.new, ValueRecord::Record].each do |invalid|
      stub_const("Profile", invalid)
      expect { User.reflect_on_association(:profile).target_class }
        .to raise_error(ValueRecord::Associations::TargetClassNotFoundError, /Profile.*ValueRecord::Record/)
    end
  end

  it "rejects duplicate names across macros and preserves the first declaration" do
    model("User").has_many :posts
    expect { User.has_one "posts" }
      .to raise_error(ValueRecord::Associations::InvalidAssociationError, "association :posts is already declared on User")
    expect(User.reflect_on_association(:posts)).to be_has_many
  end

  it "rejects names that are not identifiers" do
    model("User")
    [nil, 7, "", "bad name", :"1st", :posts?, "bad.name"].each do |name|
      expect { User.has_many(name) }
        .to raise_error(ValueRecord::Associations::InvalidAssociationError, /invalid association name/)
    end
    expect(User.associations).to be_empty
  end

  it "rejects polymorphic associations explicitly" do
    model("Post")
    expect { Post.belongs_to :author, polymorphic: true }
      .to raise_error(ValueRecord::Associations::InvalidAssociationError, "polymorphic associations are not supported")
  end

  it "rejects through associations explicitly" do
    model("User")
    expect { User.has_many :teams, through: :memberships }
      .to raise_error(ValueRecord::Associations::InvalidAssociationError, "through associations are not supported")
  end

  it "lists unsupported options at declaration time" do
    model("User")
    expect { User.has_one :profile, optional: true, inverse_of: :user }
      .to raise_error(ValueRecord::Associations::InvalidAssociationError, "unsupported association option(s): optional, inverse_of")
  end

  it "rejects invalid values for supported options before storing a reflection" do
    model("User")
    {class_name: "bad::Name", table_name: "", foreign_key: 1, primary_key: "bad key"}.each do |option, value|
      expect { User.belongs_to :company, option => value }
        .to raise_error(ValueRecord::Associations::InvalidAssociationError, /#{option}/)
    end
    expect(User.associations).to be_empty
  end

  it "rejects associations that would hide a declared or bound field" do
    model("User").fields :id, :company
    model("Post").bind_schema %w[id user]

    expect { User.belongs_to :company }
      .to raise_error(ValueRecord::Associations::InvalidAssociationError, "association :company conflicts with field :company on User")
    expect { Post.belongs_to "user" }
      .to raise_error(ValueRecord::Associations::InvalidAssociationError, /:user conflicts with field :user on Post/)
  end

  it "checks fields and schema changes against existing associations before binding" do
    model("User").belongs_to :company
    User.fields :id, :company_id

    error = ValueRecord::Associations::InvalidAssociationError
    expect { User.validate_association_field_conflicts!([:company]) }.to raise_error(error, /:company/)
    expect { User.fields :id, "company" }.to raise_error(error, /:company/)
    expect { User.bind_schema %i[id company] }.to raise_error(error, /:company/)
    expect(User.members).to eq(%i[id company_id])
    expect(User.new).not_to respond_to(:company)
  end

  it "inherits frozen metadata and isolates declarations across subclasses" do
    model("User").has_many :posts
    admin = Class.new(User)
    guest = Class.new(User)
    admin.belongs_to :company

    expect(admin.associations).to be_frozen
    expect(admin.associations.keys).to contain_exactly(:posts, :company)
    expect(admin.reflect_on_association(:posts)).to be(User.reflect_on_association(:posts))
    expect(User.associations.keys).to eq([:posts])
    expect(guest.associations.keys).to eq([:posts])
    expect { guest.fields :posts }.to raise_error(ValueRecord::Associations::InvalidAssociationError, /:posts/)
  end

  it "keeps all association readers off instances" do
    model("User").fields :id, :company_id
    readers = User.instance_methods
    User.belongs_to :company
    User.has_one :profile
    User.has_many :posts

    expect(User.instance_methods).to match_array(readers)
    user = User.new(id: 1, company_id: 2)
    %i[company profile posts].each do |name|
      expect(user).not_to respond_to(name)
      expect { user.public_send(name) }.to raise_error(NoMethodError, /#{name}/)
    end
  end

  it "declares and resolves associations without loading pg or Rails", :isolation do
    script = <<~'RUBY'
      require "value_record/associations"
      require "value_record/record"

      class User < ValueRecord::Record
        extend ValueRecord::Associations::Declarations
        belongs_to :company
        has_one :profile
        has_many :posts
      end

      class Company < ValueRecord::Record
      end

      class Profile < ValueRecord::Record
      end

      class Post < ValueRecord::Record
      end

      User.associations.each_key do |name|
        reflection = User.reflect_on_association(name)
        reflection.target_class
        reflection.table_name
        reflection.join_keys
      end

      abort "Loaded pg" if defined?(PG) || $LOADED_FEATURES.any? { |path| path.end_with?("/pg.rb") }
      forbidden = %w[rails active_record activerecord active_model activemodel active_support activesupport]
      leaked = $LOADED_FEATURES.select { |path| forbidden.any? { |name| path.include?("/#{name}") } }
      abort "Unexpected features: #{leaked.inspect}" unless leaked.empty?
    RUBY

    Bundler.with_unbundled_env do
      _, stderr, status = Open3.capture3({"RUBYOPT" => ""}, RbConfig.ruby, "-Ilib", "-e", script)
      expect(status).to be_success, stderr
    end
  end

  it "infers the owner key after a Class.new declaration receives a name" do
    owner = Class.new(ValueRecord::Record).extend(described_class)
    owner.has_many :posts
    stub_const("APIUser", owner)

    expect(APIUser.reflect_on_association(:posts).foreign_key).to eq(:api_user_id)
  end

  it "reports an invalid namespace as a target resolution error" do
    stub_const("Billing", 42)
    model("User").belongs_to :account, class_name: "Billing::Account"
    expect { User.reflect_on_association(:account).target_class }
      .to raise_error(ValueRecord::Associations::TargetClassNotFoundError, /Billing::Account/)
  end
end
