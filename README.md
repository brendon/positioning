# Positioning

[![Ruby](https://github.com/brendon/positioning/actions/workflows/main.yml/badge.svg)](https://github.com/brendon/positioning/actions/workflows/main.yml)

The aim of this gem is to allow you to easily position Active Record model instances within a scope of your choosing. In an ideal world this gem will give your model instances sequential integer positions beginning with `1`. Attempts are made to make all changes within a transaction so that position integers remain consistent. To this end, directly assigning a position is discouraged, instead you can move items by declaring an item's prior or subsequent item in the list and your item will be moved to be relative to that item.

Positioning supports multiple lists per model with global, simple, and complex scopes.

## Installation

Add this line to your application's Gemfile:

```ruby
gem 'positioning'
```

And then execute:

    $ bundle install

Or install it yourself as:

    $ gem install positioning

## Usage

In the simplest case our database column should be named `position` and not allow `NULL` as a value:

`add_column :items, :position, :integer, null: false`

You should also add an index to ensure that the `position` column value is unique within its scope:

`add_index :items, [:list_id, :position], unique: true`

The above assumes that your items are scoped to a parent table called `lists`.

If you have a polymorphic `belongs_to` then you'll want to add the type column to the index also:

`add_index :items, [:listable_id, :listable_type, :position], unique: true`

The Positioning gem uses `0` and negative integers to rearrange the lists it manages so don't add database validations to restrict the usage of these. You are also restricted from using `0` and negative integers as position values. If you try, the position value will become `1`. If you try to set an explicit position value that is greater than the next available list position, it will be rounded down to that value.

Likewise, don't validate the position column in your model (e.g. `validates :position, presence: true`). A new record doesn't have a position until one is assigned in a `before_create` callback, which runs after validation.

### Declaring Positioning

To declare that your model should keep track of the position of its records you can use the `positioned` method. Here are some examples:

```ruby
# The scope is global (all records will belong to the same list) and the database column
# is 'position'
positioned

# The scope is on the belongs_to relationship 'list' and the database column is 'position'
# We check if the scope is a belongs_to relationship and use its declared foreign_key as
# the scope value. In this case it would be 'list_id' since we haven't overridden the
# default foreign key.
belongs_to :list
positioned on: :list

# If you want to change the database column used to record positions you can do so via the
# ':column' parameter. This is most useful when you are keeping track of more than one
# list on a model.
belongs_to :list
belongs_to :category
positioned on: :list
positioned on: :category, column: :category_position

# A scope need not be a belongs_to relationship; it can be any column in the database table.
positioned on: :type

# Finally, you can have more complex scopes defined as an array of relationships and/or
# columns.
belongs_to :list
belongs_to :category
positioned on: [:list, :category, :enabled]

# If your belongs_to is polymorphic positioning will automatically add the type to the scope
belongs_to :listable, polymorphic: true
positioned on: :listable
```

### Initialising a List

If you are adding `positioning` to a model with existing database records, or you're migrating from another gem like `acts_as_list` or `ranked-model` and have an existing position column, you will need to do some work to ensure you have well formed position values for your records. `positioning` has a helper method per `positioned` declaration that allows you to 'heal' the position column, ensuring that positions are positive integers starting at 1 with no gaps.

For example, in the usual case:

```
belongs_to :list
positioned on: :list
```

you'll have a method called `heal_position_column!`. **This method is named after the column used to store position values, so if you've overridden the column name the method name changes to match** (see [below](#heal-method-naming)). You can call this method and it will cycle through every existing scope combination in your database (every list with items in this case) and reset those items' position based on their current position order by default. You can pass in a custom order if you don't trust (or don't have) an existing order column. The custom order is passed through to the Active Record `reorder` method, so you can provide anything that that method accepts:

```
Item.heal_position_column! name: :desc
```

You may need to introduce your database constraints after healing your position column:

* We recommend a `null: false` constraint on the position column but if your existing column has `NULL` values, you'll need to fix those first. The heal method will heal `NULL` positions but depending on your database engine `NULL` positioned items might be placed at the start of the returned records or at the end (if positioning on the position column). Some databases allow this behaviour to be customised.
* We also recommend a unique index on the scope columns and the position column. If you have repeated position integers per scope you'll need to use the heal method to fix these first before applying the unique index in a separate migration step.

#### Heal Method Naming

The heal method name is named after the column used to store position values. By default this is `position`, so the method is `heal_position_column!`. If you override the column name then the method name changes to match. For example:

```
positioned on: :category, column: :category_position
```

will have a class method named `heal_category_position_column!`.

### Manipulating Positioning

The tools for manipulating the position of records in your list have been kept intentionally terse. Priority has also been given to minimal pollution of the model namespace. Only two class methods are defined on all models (`positioning_columns` and `positioned`), and two instance methods are defined on models that call `positioned`:

#### Accessing Relative List Items

The two instance methods that we add are for finding the prior and subsequent items relative to the current item in the list. These methods are named after the database column used to track positioning. By default the methods are named `prior_position` and `subsequent_position`. In the example above where we used the column `category_position` then the methods would be named `prior_category_position` and `subsequent_category_position`.

#### Assigning Positions

If you don't provide a position when creating a record, your record will be added to the end of the list.

To assign a specific position when creating or updating a record you can simply declare a specific value for the database column tracking the position of records (by default this is `position`). The valid options for this column are:

* A specific integer value as an `Integer` or a `String`. Values are automatically clamped to between `1` and the next available position at the end of the list (inclusive). You should use explicit position values as a last resort, instead you can use:
* `:first` or `"first"` places the record at the start of the list.
* `:last` or `"last"` places the record at the end of the list.
* `nil` and `""` also places the record at the end of the list.
* `before:` and `after:` allow you to define the position relative to other records in the list. You can define the relative record by its primary key (usually `id`) or by providing the record itself. You can also provide `nil` or `""` in which case the item will be placed at the start or end of the list (see below).

**You can provide the position value as a JSON string and it will be decoded first. This could be useful if you have no other way to provide `before:` or `after:` as a hash (e.g. `"{\"after\":33}"`). See below for a technique to provide `before:` and `after:` using form helpers.**

Position parameters can be strings or symbols, so you can provide them from the browser.

If you define your own writer for the position column in your model (e.g. `position=`), call `super` to pass the value on to positioning.

Here are some examples:

##### Creating

```ruby
# Added to the third position, other records are moved out of the way
list.items.create name: 'Item', position: 3

# Added to the end of the list
list.items.create name: 'Item'
list.items.create name: 'Item', position: :last
list.items.create name: 'Item', position: nil
list.items.create name: 'Item', position: {before: nil}

# Added to the start of the list
list.items.create name: 'Item', position: :first
list.items.create name: 'Item', position: {after: nil}

# Added before other_item
list.items.create name: 'Item', position: {before: other_item}
# or
other_item.id # => 22
list.items.create name: 'Item', position: {before: 22}

# Added after other_item
list.items.create name: 'Item', position: {after: other_item}
# or
other_item.id # => 11
list.items.create name: 'Item', position: {after: 11}
```

##### Updating

```ruby
# Moved to the third position, other records are moved out of the way
item.update position: 3

# Moved to the end of the list
item.update position: :last
item.update position: nil
item.update position: {before: nil}

# Moved to the start of the list
item.update position: :first
item.update position: {after: nil}

# Moved to before other_item
item.update position: {before: other_item}
# or
other_item.id # => 22
item.update position: {before: 22}

# Moved to after other_item
item.update position: {after: other_item}
# or
other_item.id # => 11
item.update position: {after: 11}
```

##### Duplicating (`dup`)

When you call `dup` on an instance in the list, all position columns on the duplicate will be set to `nil` so that when this duplicate is saved it will be added either to the end of the current scopes (if unchanged) or to the end of any new scopes. Of course you can then override the position of the duplicate before you save it if necessary.

##### Relative Positioning in Forms

It can be tricky to provide the hash forms of relative positioning using Rails form helpers, but it is possible. We've declared a special `Struct` for you to use for this purpose.

Firstly you need to allow both scalar and nested Strong Parameters for the `position` column like so:

```ruby
def item_params
  params.require(:item).permit :name, :position, { position: :before }
end
```

In the example above we're always declaring what item (by its `id`) we want to position our item **before**. You could change this to `:after` if you'd rather.

Next, in your `new` method you may wish to initialise the `position` column with a value supplied by incoming parameters:

```ruby
def new
  item.position = { before: params[:before] }
end
```

You can now just pass the `before` parameter (the `id` of the item you want to add this record before) via the URL to the `new` action. For example: `items/new?before=22`.

In the form itself, so that your intended position survives a failed `create` attempt and form redisplay you can declare the `position` value like so:

```
  <% if item.new_record? %>
    <%= form.fields :position, model: Positioning::RelativePosition.new(item.position_before_type_cast) do |fields| %>
      <%= fields.hidden_field :before %>
    <% end %>
  <% end %>
```

The key part here is `Positioning::RelativePosition.new(item.position_before_type_cast)`. `Positioning::RelativePosition` is a `Struct` that can take `before` and `after` as parameters. You should only provide one or the other. Because `position` is an `Integer` column, the hash structure is obliterated when it is assigned but we can still access it with `position_before_type_cast`. Remember to adjust the method if your position column has a different name (e.g. `category_position_before_type_cast`). The `Struct` provides the correct methods for `fields` to display the nested value.

#### Destroying

When a record is destroyed, the positions of relative items in the scope will be shuffled to close the gap left by the destroyed record. If we detect that records are being destroyed via a scope dependency (e.g. `has_many :items, dependent: :destroy`) then we skip closing the gaps because all records in the scope will eventually be destroyed anyway.

#### Scopes
Positioning handles things for you when you change the scope of a record. If you move a record from one scope to another, the gap in the position column will be healed in the scope the record is leaving, and by default (unless you specify an explicit position) the record will be added to the end of the list in the new scope.

Here are some examples of scope management:

```ruby
# Moved to being the third item in other_list
item.update list: other_list, position: 3

# Moved to the end of other_list
item.update list: other_list
item.update list: other_list, position: :last
item.update list: other_list, position: nil
item.update list: other_list, position: {before: nil}

# Moved to the start of other_list
item.update list: other_list, position: :first
item.update list: other_list, position: {after: nil}

# Moved to before other_item in other_list
item.update list: other_list, position: {before: other_item}
# or
other_item.id # => 22
item.update list: other_list, position: {before: 22}

# Moved to after other_item in other_list
item.update list: other_list, position: {after: other_item}
# or
other_item.id # => 11
item.update list: other_list, position: {after: 11}
```

It's important to note that in the examples above, `other_item` must already belong to the `other_list` scope.

##### Single Table Inheritance and Abstract Models
Positioning requires a concrete table to work with and considers all records within that table as being in some scope. Therefore, it currently isn't possible to use `positioned` on abstract subclasses or when using STI. All calls to `position` must be on the base class.

If you must position child models separately, scope their position by the `type` column.

```rb
positioned on: [:type]
```

#### Callbacks

Positions are rearranged in `before_create` and `before_update` callbacks. Declare `positioned` after any `before_create` or `before_update` callbacks of your own that might halt the save (e.g. with `throw :abort`). Otherwise, if the save runs inside a transaction that's already open and your code carries on after `save` returns `false`, the outer transaction commits with the other records in the list already moved to make room for a change that didn't happen. Destroys don't need this, since the records after a destroyed record are only moved up once it has actually been destroyed.

Other records in the list are moved with `update_all`, so their callbacks don't run and their `updated_at` and `lock_version` don't change. If you cache list items, consider `belongs_to :list, touch: true` so that the parent's `updated_at` (and so its cache key) changes whenever one of its items is saved or destroyed.

#### Bypassing Positioning

Positioning works through model callbacks, so anything that skips them skips positioning too: `insert_all`, `upsert_all`, `update_all`, `update_column(s)`, `delete`, `delete_all`, and associations declared with `dependent: :delete_all` or `dependent: :nullify`. (`dependent: :delete_all` on the scope's parent is fine, since the whole list gets deleted with it.) If you use these to change positions or scopes, heal the position column afterwards.

## Concurrency

The queries that this gem runs (especially those that seek the next position integer available) are vulnerable to race conditions. To this end, we lock the scope records to ensure that our model callbacks that determine and assign positions run sequentially. Previously we used an Advisory Lock for this purpose but this was difficult to test and a bit overkill in most situations. Where a scope doesn't exist, we lock all the records in the table.

Locking a parent record takes a single row lock and works even when the list is empty, so where you can, scope on a `belongs_to` association. When a record's parent is `nil` (e.g. the roots of a tree), there's no parent to lock, so we lock the records in its scope, as we do for scopes without a `belongs_to` association. When we lock the records in a scope, there's nothing to lock in an empty list, so two transactions adding the first records to the same list at the same time can both find it empty and choose the same position. With a unique index on your scope and position columns, the second insert fails with `ActiveRecord::RecordNotUnique`. On MySQL, two transactions locking rows in the same list can also occasionally deadlock under heavy contention. MySQL then rolls back one of them and Rails raises `ActiveRecord::Deadlocked`. In either case you can retry the failed transaction. Note that `NULL` values never conflict in a unique index, so if part of your scope can be `NULL` (e.g. the root of a tree), index a generated column such as `coalesce(parent_id, 0)` instead.

Two transactions can also deadlock on a parent's lock if each one writes a row that references the parent through a foreign key (e.g. a comment on the list) and then positions a record in that list. PostgreSQL and MySQL lock the parent while the transaction that wrote that row is open, so that the parent can't be deleted, and our lock on the parent has to wait until that lock is released. Each transaction then waits for the other to finish, so the database rolls back one of them and Rails raises `ActiveRecord::Deadlocked`. To avoid this, lock the parent before writing rows that reference it (e.g. call `list.lock!` at the start of the transaction), or position the record first.

**Please Note SQLite Users:** Row locking isn't supported by SQLite. Since writes are non-concurrent by default, the worst you'll probably see are errors about the database being locked under high load.

**Please Note MySQL Users:** At MySQL's default isolation level (REPEATABLE READ), a transaction's first read fixes what its later reads see, which could hide changes other transactions committed while we waited for the lock. So if your transaction has already sent something when we take the lock (a validation, a callback, or your own query), we read positions with a shared lock, which sees what's current.

We hold these locks until your transaction ends, and we read as little as we can. The end of the list and the record you're positioning relative to get a shared lock. The record's own row gets an exclusive lock, since we're about to write to it anyway. With a unique index on your scope and position columns, the lock on the end of the list is only on its index entry, so editing other columns of that record isn't held up, unless a default scope makes us read its row. Without that index, reading the end of the list locks every record in the list, and with an index on the position column alone, it can lock records in other lists too. Anything writing to the locked entries (`delete`, `update_column(:position, ...)`, an `update_all` across the list) waits until your transaction ends.

If that other transaction is holding something we need, one of you gets `ActiveRecord::Deadlocked`. These locks make that more likely when:

- a bulk write runs across a list (`update_all`, `in_batches`) while a record in that list is being positioned.
- records are positioned in neighbouring lists at the same time. The lock on the end of one list also covers the gap just before the next list's first record, which is where that list's positions go while they're being shifted.
- your model has a default scope, and a transaction edits the last record in a list and then touches its parent while another transaction appends to that list.

Keep those transactions short, and retry them.

If you'd rather avoid this, run MySQL at READ COMMITTED. Reads are always current there, so we don't take these locks. The other deadlocks described above can still happen, so still retry.

You can set it for every transaction in `database.yml` with `variables: { transaction_isolation: READ-COMMITTED }`, or for one transaction you start yourself with `transaction(isolation: :read_committed)`. `list.with_lock(isolation: :read_committed) { ... }` does the same and locks the list first, which also avoids the foreign key deadlock above. Rails only lets you choose the isolation level when the transaction starts, so `transaction(isolation:)` and `with_lock(isolation:)` raise `ActiveRecord::TransactionIsolationError` inside another transaction. It's also why we can't choose it for you: by the time our callbacks run, the save's transaction has already started.

It changes more than this gem, though:

- locking a row that doesn't exist yet no longer stops another transaction from inserting it, so two transactions running `lock.find_by(...) || create!(...)` can both create the row. A unique index still raises `ActiveRecord::RecordNotUnique` for the second one.
- two plain reads in one transaction can return different data, as they can on PostgreSQL.
- MySQL refuses writes at READ COMMITTED when `binlog_format` is `STATEMENT`. `ROW` is the default.

If you have any concerns or improvements please file a GitHub issue.

## Development

After checking out the repo, run `bin/setup` to install dependencies. Then, run `rake test` to run the tests. You can also run `bin/console` for an interactive prompt that will allow you to experiment.

This gem is tested against SQLite, PostgreSQL and MySQL. The default database for testing is MySQL. You can target other databases by prepending the environment variable `DB=sqlite` or `DB=postgresql` before `rake test`. For example: `DB=sqlite rake test`.

The PostgreSQL and MySQL environments are configured under `test/support/database.yml`. You can edit this file, or preferably adjust your environment to support password-less socket based connections to these two database engines. You'll also need to manually create a database named `positioning_test` in each.

To install this gem onto your local machine, run `bundle exec rake install`. To release a new version, update the version number in `version.rb`, and then run `bundle exec rake release`, which will create a git tag for the version, push git commits and the created tag, and push the `.gem` file to [rubygems.org](https://rubygems.org).

## Contributing

Bug reports and pull requests are welcome on GitHub at https://github.com/brendon/positioning.

## License

The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).
