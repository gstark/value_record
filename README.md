# ValueRecord

ValueRecord is a proposed Ruby library for PostgreSQL. It pairs Active Record’s query syntax with immutable Ruby values. A query can read the database. Reading a field on a returned object never does.

**Status** · Design only. The examples below describe the proposed API. There is no installable gem yet.

## Find a user

```ruby
class User < ValueRecord::Record
  scope :active, -> { where(active: true) }

  def full_name
    "#{first_name} #{last_name}"
  end
end

user = User.active
           .where.not(email: nil)
           .order(id: :asc)
           .first!
```

The query returns a `User` with fields from the `users` table. The `active` filter applies only when you request it. The instance has no `save`, `reload`, or `destroy` method.

## Change a value

Suppose the query returned a user named Sam.

```ruby
renamed = user.with(first_name: "Samuel")

user.first_name     # => "Sam"
renamed.first_name  # => "Samuel"
renamed.changes     # => { first_name: ["Sam", "Samuel"] }

saved = User.update!(renamed)
saved.changes       # => {}
```

Only `update!` writes to the database. It writes the changed fields and returns a fresh snapshot. If you change a field back to its original value, it drops out of `changes`.

The short form is `User.update!(user.with(first_name: "Samuel"))`.

## Design

- Keep queries lazy and composable. Match Active Record behavior for the methods ValueRecord supports.
- Use Ruby’s `Data` semantics for values. Keep persistence methods on the class.
- Load associations explicitly. Reading an association must never issue a query.
- Leave out lifecycle callbacks and default scopes.

ValueRecord will adapt selected query and SQL generation code from [Active Record and Arel](https://github.com/rails/rails/tree/v8.1.4.1/activerecord). It will use the [pg driver](https://github.com/ged/ruby-pg) directly. Applications will not need Rails, Active Record, Active Model, or Active Support at runtime.
