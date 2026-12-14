require "test_helper"

class TestRelativePositionStruct < Minitest::Test
  def test_struct_takes_keyword_arguments
    relative_position = Positioning::RelativePosition.new(before: 1)
    assert_equal 1, relative_position.before
    assert_nil relative_position.after

    relative_position = Positioning::RelativePosition.new(after: 1)
    assert_equal 1, relative_position.after
    assert_nil relative_position.before

    relative_position = Positioning::RelativePosition.new(before: 2, after: 1)
    assert_equal 2, relative_position.before
    assert_equal 1, relative_position.after
  end
end

class TestTransactionSafety < Minitest::Test
  def test_no_duplicate_row_values_when_creating
    ActiveRecord::Base.connection_handler.clear_all_connections!

    list = List.create name: "List"
    students = []

    4.times do
      threads = 5.times.map do
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            students << list.authors.create(name: "Student", type: "Author::Student")
          end
        end
      end
      threads.each(&:join)
    end

    assert_equal (1..students.length).to_a, list.authors.map(&:position)

    list.destroy
  end

  def test_no_duplicate_row_values_when_updating
    ActiveRecord::Base.connection_handler.clear_all_connections!

    list = List.create name: "List"
    first_student = list.authors.create name: "First Student", type: "Author::Student"
    second_student = list.authors.create name: "Second Student", type: "Author::Student"
    third_student = list.authors.create name: "Third Student", type: "Author::Student"

    students = []

    first_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        third_student.update(position: 1)
        students << third_student
      end
    end

    second_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        second_student.update(position: 1)
        students << second_student
      end
    end

    third_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        first_student.update(position: 1)
        students << first_student
      end
    end

    [first_thread, second_thread, third_thread].each(&:join)

    students.each(&:reload)

    assert_equal [1, 2, 3], students.reverse.map(&:position)

    list.destroy
  end

  def test_no_duplicate_row_values_when_destroying
    ActiveRecord::Base.connection_handler.clear_all_connections!

    list = List.create name: "List"
    students = []

    ["A", "B", "C", "D", "E", "F", "G", "H"].each do |name|
      students << list.authors.create(name: name, type: "Author::Student")
    end

    2.times do
      threads = 3.times.map do
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            student = students.shift
            student.destroy
          end
        end
      end
      threads.each(&:join)
    end

    students.each(&:reload)

    assert_equal [[1, "G"], [2, "H"]], students.sort_by(&:position).pluck(:position, :name)
    assert_equal [[1, "G"], [2, "H"]], list.authors.order(:position).pluck(:position, :name)

    list.destroy
  end

  def test_no_duplicate_row_values_when_creating_without_a_parent
    skip "SQLite doesn't support row locking" if ENV["DB"] == "sqlite"

    ActiveRecord::Base.connection_handler.clear_all_connections!

    categories = [Category.create(name: "Root")]

    4.times do
      threads = 5.times.map do
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            categories << Category.create(name: "Root")
          rescue ActiveRecord::Deadlocked
          end
        end
      end
      threads.each(&:join)
    end

    assert_equal (1..categories.length).to_a, Category.where(id: categories.map(&:id)).order(:position).pluck(:position)

    Category.where(id: categories.map(&:id)).delete_all
  end

  def test_appending_does_not_wait_for_a_lock_on_the_first_item
    skip "Tests MySQL's locking" unless ENV["DB"] == "mysql"

    ActiveRecord::Base.connection_handler.clear_all_connections!

    list = List.create name: "List"
    first_item = list.items.create name: "First"
    locked = Queue.new
    release = Queue.new

    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Item.transaction do
          Item.lock.find(first_item.id)
          locked << true
          release.pop
        end
      end
    end

    locked.pop

    begin
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        connection.execute "SET SESSION innodb_lock_wait_timeout = 1"
        list.items.create name: "Last"
      ensure
        connection.execute "SET SESSION innodb_lock_wait_timeout = DEFAULT"
      end
    ensure
      release << true
      holder.join
    end

    assert_equal [[1, "First"], [2, "Last"]], list.items.pluck(:position, :name)

    list.destroy
  end

  def test_no_deadlock_when_moving_records_concurrently_without_a_scope_association
    skip "SQLite doesn't support row locking" if ENV["DB"] == "sqlite"

    ActiveRecord::Base.connection_handler.clear_all_connections!

    products = 10.times.map { |index| Product.create name: "Product #{index}" }

    products.each_slice(4) do |slice|
      threads = slice.map do |product|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            Product.find(product.id).update position: 1
          end
        end
      end
      threads.each(&:join)
    end

    assert_equal (1..10).to_a, Product.where(id: products.map(&:id)).pluck(:position)
  ensure
    Product.where(id: products.map(&:id)).delete_all if products
  end
end

class TestReadsAfterTheLock < Minitest::Test
  def setup
    skip "SQLite doesn't allow concurrent writers" if ENV["DB"] == "sqlite"
  end

  def test_moving_when_the_list_changes_after_a_validation_reads
    list, students = list_of_students
    student = Author.find(students["C"].id)
    read_during_validation student

    after_first_query(-> { add_student list, "New", position: 1 }) { student.update position: 5 }

    assert_list ["New", "A", "B", "D", "C", "E"], list

    list.destroy
  end

  def test_destroying_when_the_list_changes_after_a_callback_reads
    blogs = ["A", "B", "C", "D", "E"].map { |name| Blog.create name: name }
    blog = Blog.find(blogs[2].id)
    blog.posts.create name: "Post"

    after_first_query(-> { Blog.find(blogs[0].id).update position: :last }) { blog.destroy }

    assert_equal [[1, "B"], [2, "D"], [3, "E"], [4, "A"]], Blog.pluck(:position, :name)

    Blog.destroy_all
  end

  def test_moving_when_the_list_changes_during_attribute_assignment
    list, students = list_of_students
    student = Author.find(students["C"].id)

    def student.assign_attributes(*)
      Author.where(list_id: list_id).exists?
      super
    end

    after_first_query(-> { add_student list, "New", position: 1 }) { student.update position: 5 }

    assert_list ["New", "A", "B", "D", "C", "E"], list

    list.destroy
  end

  def test_creating_through_an_association_when_a_validation_reads
    list, = list_of_students

    after_first_query(-> { add_student list, "New", position: 1 }) do
      list.authors.create(name: "F", type: "Author::Student") { |author| read_during_validation author }
    end

    assert_list ["New", "A", "B", "C", "D", "E", "F"], list

    list.destroy
  end

  def test_autosaving_when_the_parents_validation_reads
    list, = list_of_students
    author = list.authors.build name: "F", type: "Author::Student"
    read_during_validation author
    list.name = "Renamed"

    after_first_query(-> { add_student list, "New", position: 1 }) { list.save }

    assert_list ["New", "A", "B", "C", "D", "E", "F"], list

    list.destroy
  end

  def test_saving_in_a_transaction_that_has_already_read
    list, students = list_of_students
    student = Author.find(students["C"].id)

    after_first_query(-> { add_student list, "New", position: 1 }) do
      List.transaction do
        List.where(id: list.id).exists?
        student.update position: 5
      end
    end

    assert_list ["New", "A", "B", "D", "C", "E"], list

    list.destroy
  end

  def test_appending_when_the_end_of_the_list_has_been_destroyed_since_the_snapshot
    list, students = list_of_students

    after_first_query(-> { Author.find(students["E"].id).destroy }) do
      Author.transaction do
        Author.where(list_id: list.id).exists?
        add_student list, "F"
      end
    end

    assert_list ["A", "B", "C", "D", "F"], list

    list.destroy
  end

  def test_positioning_relative_to_a_record_that_has_moved_since_the_snapshot
    list, students = list_of_students

    after_first_query(-> { add_student list, "New", position: 1 }) do
      Author.transaction do
        Author.where(list_id: list.id).exists?
        add_student list, "F", position: {after: students["B"].id.to_s}
      end
    end

    assert_list ["New", "A", "B", "F", "C", "D", "E"], list

    list.destroy
  end

  def test_positioning_relative_to_a_record_destroyed_since_the_snapshot
    list, students = list_of_students

    assert_raises Positioning::Error do
      after_first_query(-> { Author.find(students["B"].id).destroy }) do
        Author.transaction do
          Author.where(list_id: list.id).exists?
          add_student list, "F", position: {after: students["B"].id}
        end
      end
    end

    assert_list ["A", "C", "D", "E"], list

    list.destroy
  end

  def test_moving_between_scopes_when_both_change_after_a_read
    list, students = list_of_students
    other_list = List.create name: "Other"
    add_student other_list, "X"
    student = Author.find(students["C"].id)
    read_during_validation student

    concurrent = lambda do
      add_student list, "New", position: 1
      add_student other_list, "Y"
    end
    after_first_query(concurrent) { student.update list_id: other_list.id }

    assert_list ["New", "A", "B", "D", "E"], list
    assert_list ["X", "Y", "C"], other_list

    [list, other_list].each(&:destroy)
  end

  def test_a_second_position_column_when_the_list_changes_after_the_first_columns_reads
    blog = Blog.create name: "Blog"
    other_blog = Blog.create name: "Other Blog"
    Post.create name: "Seed"

    after_first_query(-> { other_blog.posts.create name: "Theirs" }, matching: /MAX/) { blog.posts.create name: "Ours" }

    assert_equal ["Seed", "Theirs", "Ours"], Post.pluck(:name)
    assert_equal [1, 2, 3], Post.pluck(:order)

    Post.delete_all
    Blog.destroy_all
  end

  def test_reading_the_end_of_a_list_does_not_wait_for_an_edit_of_its_last_record
    list, students = list_of_students

    assert_not_held_up_by_an_edit_of(students["E"]) do
      Author.transaction do
        Author.where(list_id: list.id).exists?
        add_student list, "F"
      end
    end

    list.destroy
  end

  def test_reading_a_relative_record_does_not_wait_for_an_edit_of_it
    list, students = list_of_students

    assert_not_held_up_by_an_edit_of(students["B"]) do
      Author.transaction do
        Author.where(list_id: list.id).exists?
        add_student list, "F", position: {after: students["B"]}
      end
    end

    list.destroy
  end

  def test_moving_past_the_end_of_a_list_that_has_grown_since_the_snapshot
    list, students = list_of_students

    after_first_query(-> { add_student list, "New" }) do
      Author.transaction do
        Author.where(list_id: list.id).exists?
        Author.find(students["C"].id).update position: 99
      end
    end

    assert_list ["A", "B", "D", "E", "New", "C"], list

    list.destroy
  end

  def test_a_move_does_not_hold_up_a_move_in_the_next_list
    list, students = list_of_students
    next_list = List.create name: "Next"
    next_student = 3.times.map { |i| add_student next_list, i.to_s }.last
    moved = Queue.new
    finish = Queue.new

    mover = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Author.transaction do
          Author.where(list_id: list.id).exists?
          Author.find(students["D"].id).update position: 2
          moved << true
          finish.pop
        end
      end
    end
    moved.pop

    other = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Author.transaction do
          Author.where(list_id: next_list.id).exists?
          Author.find(next_student.id).update position: 1
        end
      end
    end

    assert other.join(3), "was held up by the move in the other list"
  ensure
    finish << true
    [mover, other].compact.each(&:join)
    [list, next_list].compact.each(&:destroy)
  end

  class ItemWithADefaultScope < ActiveRecord::Base
    self.table_name = "items"

    belongs_to :list

    positioned on: :list

    default_scope { where.not(name: nil) }
  end

  def test_a_default_scope_does_not_lock_the_whole_list
    list = List.create name: "List"
    records = ["A", "B", "C", "D", "E"].map { |name| ItemWithADefaultScope.create! list: list, name: name }

    assert_not_held_up_by_an_edit_of(records[1]) do
      ItemWithADefaultScope.transaction do
        ItemWithADefaultScope.where(list_id: list.id).exists?
        ItemWithADefaultScope.create! list: list, name: "F"
      end
    end

    ItemWithADefaultScope.unscoped.where(list_id: list.id).delete_all
    list.destroy
  end

  def test_a_move_does_not_deadlock_with_a_transaction_that_shares_a_lock_on_the_record_and_then_edits_it
    list, students = list_of_students
    shared = Queue.new

    sharer = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Author.transaction do
          Author.lock("FOR SHARE").find(students["C"].id)
          shared << true
          sleep 0.5
          Author.where(id: students["C"].id).update_all(name: "Edited")
        end
      end
    end
    shared.pop

    student = Author.find(students["C"].id)
    read_during_validation student
    student.update position: 1
    sharer.join

    assert_list ["Edited", "A", "B", "D", "E"], list
  ensure
    sharer&.join
    list&.destroy
  end

  def test_appending_when_the_list_changes_while_the_parents_schema_loads
    list, students = list_of_students
    list_id = list.id
    List.reset_column_information

    after_first_query(-> { Author.where(id: students["E"].id).delete_all }, skipping: ["TRANSACTION"]) do
      Author.create! list_id: list_id, name: "F", type: "Author::Student"
    end

    assert_list ["A", "B", "C", "D", "F"], list

    list.destroy
  end

  def test_healing_when_the_list_grows_after_a_read
    list, _students = list_of_students

    Author.transaction do
      Author.where(list_id: list.id).exists?
      Thread.new { ActiveRecord::Base.connection_pool.with_connection { add_student list, "F" } }.join
      Author.heal_position_column!
    end

    assert_list ["A", "B", "C", "D", "E", "F"], list

    list.destroy
  end

  def test_moving_between_scopes_after_another_transaction_moved_it_to_a_third_list
    list, students = list_of_students
    other_list = List.create name: "Other"
    third_list = List.create name: "Third"
    add_student third_list, "X"
    student = Author.find(students["C"].id)
    move_to_third_list = -> { Author.find(students["C"].id).update list_id: third_list.id, position: 1 }

    thread = Thread.current
    list_locks = []
    count_list_locks = lambda do |*, payload|
      list_locks << payload[:sql] if Thread.current == thread && payload[:sql].match?(/FROM .lists. .*FOR UPDATE/i)
    end

    ActiveSupport::Notifications.subscribed(count_list_locks, "sql.active_record") do
      after_first_query(move_to_third_list, matching: /FROM .authors. WHERE .authors.\..id./) do
        student.update list_id: other_list.id
      end
    end

    assert_equal 3, list_locks.size, "didn't lock the list it was moved out of"
    assert_list ["A", "B", "D", "E"], list
    assert_list ["X"], third_list
    assert_list ["C"], other_list

    [list, other_list, third_list].each(&:destroy)
  end

  private

  def list_of_students
    ActiveRecord::Base.connection_handler.clear_all_connections!

    list = List.create name: "List"
    [list, ["A", "B", "C", "D", "E"].to_h { |name| [name, add_student(list, name)] }]
  end

  def add_student(list, name, **attributes)
    list.authors.create!(name: name, type: "Author::Student", **attributes)
  end

  def read_during_validation(author)
    def author.valid?(*)
      Author.where(list_id: list_id).exists?
      super
    end
  end

  def assert_list(names, list)
    assert_equal names, Author.where(list_id: list.id).order(:position).pluck(:name)
    assert_equal (1..names.length).to_a, Author.where(list_id: list.id).order(:position).pluck(:position)
  end

  def after_first_query(concurrent, matching: //, skipping: ["SCHEMA", "TRANSACTION"])
    thread = Thread.current
    other_thread = nil

    run_concurrent = lambda do |*, payload|
      next if Thread.current != thread || other_thread || skipping.include?(payload[:name])
      next unless payload[:sql].match?(matching)

      other_thread = Thread.new { ActiveRecord::Base.connection_pool.with_connection { concurrent.call } }
      assert other_thread.join(3), "the concurrent change hadn't finished when the save carried on"
    end

    ActiveSupport::Notifications.subscribed(run_concurrent, "sql.active_record") { yield }
  ensure
    other_thread&.join
  end

  def assert_not_held_up_by_an_edit_of(record, &block)
    edited = Queue.new
    finish = Queue.new

    editor = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        record.class.transaction do
          record.class.unscoped.where(id: record.id).update_all(name: "Edited")
          edited << true
          finish.pop
        end
      end
    end
    edited.pop

    ours = Thread.new { ActiveRecord::Base.connection_pool.with_connection(&block) }

    assert ours.join(3), "was held up by the other transaction's edit"
  ensure
    finish << true
    [editor, ours].compact.each(&:join)
  end
end

class TestSnapshot < Minitest::Test
  def setup
    @list = List.create name: "List"
    @student = @list.authors.create name: "A", type: "Author::Student"
    @connection = ActiveRecord::Base.connection_pool.lease_connection
  end

  def teardown
    @list.destroy
  end

  def test_not_stale_outside_a_transaction
    refute Positioning::Snapshot.may_be_stale?(@connection)
  end

  def test_not_stale_when_a_transaction_has_sent_nothing
    Author.transaction do
      refute Positioning::Snapshot.may_be_stale?(@connection)
    end
  end

  def test_may_be_stale_on_mysql_once_a_transaction_has_read
    Author.transaction do
      Author.where(list_id: @list.id).exists?

      assert_equal mysql?, Positioning::Snapshot.may_be_stale?(@connection)
    end
  end

  def test_may_be_stale_on_mysql_in_a_nested_transaction
    Author.transaction do
      Author.where(list_id: @list.id).exists?

      Author.transaction(requires_new: true) do
        assert_equal mysql?, Positioning::Snapshot.may_be_stale?(@connection)
      end
    end
  end

  def test_current_only_changes_how_a_stale_snapshot_reads
    relation = Author.where(list_id: @list.id)

    Author.transaction do
      mechanisms = Positioning::Mechanisms.new(@student, :position)
      mechanisms.send(:lock_positioning_scope!)
      assert_nil mechanisms.send(:current, relation).lock_value

      Author.where(list_id: @list.id).exists?
      mechanisms = Positioning::Mechanisms.new(@student, :position)
      mechanisms.send(:lock_positioning_scope!)
      lock = mechanisms.send(:current, relation).lock_value

      mysql? ? assert_equal("LOCK IN SHARE MODE", lock) : assert_nil(lock)
    end
  end

  def test_nothing_changes_for_a_save_that_has_not_read_before_the_lock
    student = @student

    locking_reads = shared_locks_during do
      student.update position: 1
      student.update name: "Renamed"
      @list.authors.create! name: "B", type: "Author::Student"
      student.destroy
    end

    assert_empty locking_reads
  end

  def test_not_stale_in_a_transaction_opened_at_read_committed
    skip "SQLite only supports read_uncommitted" if ENV["DB"] == "sqlite"

    Author.transaction(isolation: :read_committed) do
      Author.where(list_id: @list.id).exists?
      refute Positioning::Snapshot.may_be_stale?(@connection)

      if @connection.current_transaction.respond_to?(:isolation)
        Author.transaction(requires_new: true) do
          refute Positioning::Snapshot.may_be_stale?(@connection)
        end
      end
    end
  end

  def test_not_stale_when_the_connection_is_at_read_committed
    skip "MySQL only" unless mysql?

    @connection.execute("SET SESSION transaction_isolation = 'READ-COMMITTED'")

    Author.transaction do
      Author.where(list_id: @list.id).exists?
      refute Positioning::Snapshot.may_be_stale?(@connection)
    end
  ensure
    @connection.execute("SET SESSION transaction_isolation = 'REPEATABLE-READ'") if mysql?
  end

  def test_moving_to_a_taken_position_does_not_read_the_end_of_the_list
    other = @list.authors.create! name: "B", type: "Author::Student"

    locking_reads = shared_locks_during do
      Author.transaction do
        Author.where(list_id: @list.id).exists?
        other.update! position: 1
      end
    end

    assert_empty locking_reads.grep(/DESC|MAX/)
  end

  def test_only_mysql_reads_with_a_shared_lock_after_a_read
    locking_reads = shared_locks_during do
      Author.transaction do
        Author.where(list_id: @list.id).exists?
        @list.authors.create! name: "B", type: "Author::Student"
      end
    end

    assert_equal mysql?, locking_reads.any?
  end

  private

  def mysql?
    ENV["DB"] == "mysql"
  end

  def shared_locks_during
    statements = []
    listener = ->(*, payload) { statements << payload[:sql] if payload[:sql].include?("SHARE") }
    ActiveSupport::Notifications.subscribed(listener, "sql.active_record") { yield }
    statements
  end
end

class TestPositioningMechanisms < Minitest::Test
  include Minitest::Hooks

  def around
    ActiveRecord::Base.transaction do
      super
      raise ActiveRecord::Rollback
    end
  end

  def test_active_record_is_not_polluted
    refute Item.const_defined?(:Mechanisms)
  end

  def test_base_class
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"
    teacher = list.authors.create name: "Teacher", type: "Author::Teacher"

    mechanisms = Positioning::Mechanisms.new(student, :position)
    assert_equal Author, mechanisms.send(:base_class)

    mechanisms = Positioning::Mechanisms.new(teacher, :position)
    assert_equal Author, mechanisms.send(:base_class)
  end

  def test_primary_key
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"

    mechanisms = Positioning::Mechanisms.new(student, :position)
    assert_equal "id", mechanisms.send(:primary_key)
  end

  def test_record_scope
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"

    mechanisms = Positioning::Mechanisms.new(student, :position)
    assert_equal Author.where(id: student.id).to_sql, mechanisms.send(:record_scope).to_sql
  end

  def test_position
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"
    teacher = list.authors.create name: "Teacher", type: "Author::Teacher"

    mechanisms = Positioning::Mechanisms.new(student, :position)
    assert_equal 1, mechanisms.send(:position)

    mechanisms = Positioning::Mechanisms.new(teacher, :position)
    assert_equal 2, mechanisms.send(:position)
  end

  def test_position=
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"

    mechanisms = Positioning::Mechanisms.new(student, :position)
    mechanisms.send(:position=, 2)
    assert_equal 2, student.position
  end

  def test_clear_position
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"

    mechanisms = Positioning::Mechanisms.new(student, :position)
    mechanisms.send(:clear_position)
    assert_nil student.position
  end

  def test_position_changed?
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"

    mechanisms = Positioning::Mechanisms.new(student, :position)
    student.position = 2
    assert mechanisms.send(:position_changed?)
  end

  def test_position_was
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"

    mechanisms = Positioning::Mechanisms.new(student, :position)
    student.position = 2

    assert_equal 1, mechanisms.send(:position_was)
    assert mechanisms.instance_variable_defined? :@position_was
  end

  def test_move_out_of_the_way
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"

    mechanisms = Positioning::Mechanisms.new(student, :position)
    mechanisms.send(:move_out_of_the_way)

    assert_equal 0, Author.where(id: student.id).pick(:position)
  end

  def test_expand
    list = List.create name: "List"
    list.authors.create name: "Student", type: "Author::Student"
    teacher = list.authors.create name: "Teacher", type: "Author::Teacher"
    list.authors.create name: "Student", type: "Author::Student"

    mechanisms = Positioning::Mechanisms.new(teacher, :position)
    mechanisms.send(:expand, list.authors, 2..)
    assert_equal [1, 3, 4], list.authors.pluck(:position)
  end

  def test_contract
    list = List.create name: "List"
    list.authors.create name: "Student", type: "Author::Student"
    teacher = list.authors.create name: "Teacher", type: "Author::Teacher"
    list.authors.create name: "Student", type: "Author::Student"

    mechanisms = Positioning::Mechanisms.new(teacher, :position)
    Author.where(id: teacher.id).update_all position: 0
    mechanisms.send(:contract, list.authors, 2..)
    assert_equal [0, 1, 2], list.authors.pluck(:position)
  end

  def test_expand_with_nothing_to_move
    list = List.create name: "List"
    list.authors.create name: "Student", type: "Author::Student"
    teacher = list.authors.create name: "Teacher", type: "Author::Teacher"

    mechanisms = Positioning::Mechanisms.new(teacher, :position)
    assert_equal 1, update_count { mechanisms.send(:expand, list.authors, 3..) }
    assert_equal [1, 2], list.authors.pluck(:position)
  end

  def test_contract_with_nothing_to_move
    list = List.create name: "List"
    list.authors.create name: "Student", type: "Author::Student"
    teacher = list.authors.create name: "Teacher", type: "Author::Teacher"

    mechanisms = Positioning::Mechanisms.new(teacher, :position)
    Author.where(id: teacher.id).update_all position: 0
    assert_equal 1, update_count { mechanisms.send(:contract, list.authors, 3..) }
    assert_equal [0, 1], list.authors.pluck(:position)
  end

  def test_solidify_position_integer
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"
    list.authors.create name: "Teacher", type: "Author::Teacher"

    mechanisms = Positioning::Mechanisms.new(student, :position)

    [0, "0", 0.to_json].each do |position|
      student.reload
      student.position = position
      mechanisms.send(:solidify_position)
      assert_equal 1, student.position
    end

    student.reload
    student.position = 2
    mechanisms.send(:solidify_position)
    assert_equal 2, student.position

    [3, "3", 3.to_json].each do |position|
      student.reload
      student.position = position
      mechanisms.send(:solidify_position)
      assert_equal 2, student.position
    end
  end

  def test_solidify_position_first_and_after_nil
    list = List.create name: "List"
    list.authors.create name: "Student", type: "Author::Student"
    teacher = list.authors.create name: "Teacher", type: "Author::Teacher"

    mechanisms = Positioning::Mechanisms.new(teacher, :position)

    [:first, "first", "first".to_json,
      {after: nil}, {after: nil}.to_json,
      {after: ""}, {after: ""}.to_json].each do |position|
      teacher.reload
      teacher.position = position
      mechanisms.send(:solidify_position)
      assert_equal 1, teacher.position
    end
  end

  def test_solidify_position_nil_last_and_before_nil
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"
    list.authors.create name: "Teacher", type: "Author::Teacher"

    mechanisms = Positioning::Mechanisms.new(student, :position)

    [nil, nil.to_json, "", "".to_json,
      :last, "last", "last".to_json,
      {before: nil}, {before: nil}.to_json,
      {before: ""}, {before: ""}.to_json].each do |position|
      student.reload
      student.position = position
      mechanisms.send(:solidify_position)
      assert_equal 2, student.position
    end
  end

  def test_solidify_position_before
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"
    teacher = list.authors.create name: "Teacher", type: "Author::Teacher"
    list.authors.create name: "Teacher", type: "Author::Teacher"
    last_teacher = list.authors.create name: "Teacher", type: "Author::Teacher"

    mechanisms = Positioning::Mechanisms.new(teacher, :position)

    [{before: student}, {before: student.id}, {before: student.id}.to_json].each do |position|
      teacher.reload
      teacher.position = position
      mechanisms.send(:solidify_position)
      assert_equal 1, teacher.position
    end

    [{before: teacher}, {before: teacher.id}, {before: teacher.id}.to_json].each do |position|
      teacher.reload
      teacher.position = position
      mechanisms.send(:solidify_position)
      assert_equal 2, teacher.position
    end

    [{before: last_teacher}, {before: last_teacher.id}, {before: last_teacher.id}.to_json].each do |position|
      teacher.reload
      teacher.position = position
      mechanisms.send(:solidify_position)
      assert_equal 3, teacher.position
    end
  end

  def test_solidify_position_after
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"
    list.authors.create name: "Teacher", type: "Author::Teacher"
    teacher = list.authors.create name: "Teacher", type: "Author::Teacher"
    last_teacher = list.authors.create name: "Teacher", type: "Author::Teacher"

    mechanisms = Positioning::Mechanisms.new(teacher, :position)

    [{after: student}, {after: student.id}, {after: student.id}.to_json].each do |position|
      teacher.reload
      teacher.position = position
      mechanisms.send(:solidify_position)
      assert_equal 2, teacher.position
    end

    [{after: teacher}, {after: teacher.id}, {after: teacher.id}.to_json].each do |position|
      teacher.reload
      teacher.position = position
      mechanisms.send(:solidify_position)
      assert_equal 3, teacher.position
    end

    [{after: last_teacher}, {after: last_teacher.id}, {after: last_teacher.id}.to_json].each do |position|
      teacher.reload
      teacher.position = position
      mechanisms.send(:solidify_position)
      assert_equal 4, teacher.position
    end
  end

  def test_solidify_position_before_new_scope
    list = List.create name: "List"
    second_list = List.create name: "List"
    list.authors.create name: "Student", type: "Author::Student"
    teacher = list.authors.create name: "Teacher", type: "Author::Teacher"
    list.authors.create name: "Teacher", type: "Author::Teacher"
    other_teacher = second_list.authors.create name: "Teacher", type: "Author::Teacher"

    mechanisms = Positioning::Mechanisms.new(other_teacher, :position)

    [{before: teacher}, {before: teacher.id}, {before: teacher.id}.to_json].each do |position|
      other_teacher.reload
      other_teacher.position = position
      other_teacher.list = list
      mechanisms.send(:solidify_position)
      assert_equal 2, other_teacher.position
    end
  end

  def test_solidify_position_after_new_scope
    list = List.create name: "List"
    second_list = List.create name: "List"
    list.authors.create name: "Student", type: "Author::Student"
    teacher = list.authors.create name: "Teacher", type: "Author::Teacher"
    list.authors.create name: "Teacher", type: "Author::Teacher"
    other_teacher = second_list.authors.create name: "Teacher", type: "Author::Teacher"

    mechanisms = Positioning::Mechanisms.new(other_teacher, :position)

    [{after: teacher}, {after: teacher.id}, {after: teacher.id}.to_json].each do |position|
      other_teacher.reload
      other_teacher.position = position
      other_teacher.list = list
      mechanisms.send(:solidify_position)
      assert_equal 3, other_teacher.position
    end
  end

  def test_solidify_position_with_has_with_indifferent_access
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"
    teacher = list.authors.create name: "Teacher", type: "Author::Teacher"

    mechanisms = Positioning::Mechanisms.new(teacher, :position)

    teacher.position = {before: student}.with_indifferent_access
    mechanisms.send(:solidify_position)
    assert_equal 1, teacher.position
  end

  def test_last_position
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"
    list.authors.create name: "Student", type: "Author::Student"
    list.authors.create name: "Student", type: "Author::Student"

    mechanisms = Positioning::Mechanisms.new(student, :position)
    assert_equal 3, mechanisms.send(:last_position)
  end

  def test_scope_columns
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"

    mechanisms = Positioning::Mechanisms.new(student, :position)
    assert_equal ["list_id", "enabled"], mechanisms.send(:scope_columns)
  end

  def test_scope_associations
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"

    mechanisms = Positioning::Mechanisms.new(student, :position)
    assert_equal [:list], mechanisms.send(:scope_associations)
  end

  def test_lock_positioning_scope_with_new_record_and_scope_association
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"

    mechanisms = Positioning::Mechanisms.new(student, :position)

    ActiveRecord::Relation.any_instance.expects(:lock).once.returns(List)
    mechanisms.send(:lock_positioning_scope!)
  end

  def test_lock_positioning_scope_with_persisted_record_and_scope_association_change
    first_list = List.create name: "First List"
    second_list = List.create name: "Second List"
    student = first_list.authors.create name: "Student", type: "Author::Student"
    student.list = second_list

    mechanisms = Positioning::Mechanisms.new(student, :position)
    mechanisms.stubs(:lock_the_scope_it_has_moved_to)

    ActiveRecord::Relation.any_instance.expects(:lock).twice.returns(List)
    mechanisms.send(:lock_positioning_scope!)
  end

  def test_lock_positioning_scope_with_only_scope_columns
    blog = Blog.create name: "Blog"
    mechanisms = Positioning::Mechanisms.new(blog, :position)

    ActiveRecord::Relation.any_instance.expects(:lock).once.returns(Blog)
    mechanisms.send(:lock_positioning_scope!)
  end

  def test_lock_positioning_scope_with_only_scope_columns_on_persisted_record_and_scope_change
    blog = Blog.create name: "Blog"
    blog.enabled = false
    mechanisms = Positioning::Mechanisms.new(blog, :position)
    mechanisms.stubs(:lock_the_scope_it_has_moved_to)

    ActiveRecord::Relation.any_instance.expects(:lock).twice.returns(Blog)
    mechanisms.send(:lock_positioning_scope!)
  end

  def test_lock_positioning_scope_without_scope_association
    product = Product.create name: "Product"
    mechanisms = Positioning::Mechanisms.new(product, :position)

    ActiveRecord::Relation.any_instance.expects(:lock).once.returns(Product)
    mechanisms.send(:lock_positioning_scope!)
  end

  def test_lock_positioning_scope_does_not_instantiate_the_records_it_locks
    3.times { |index| Product.create name: "Product #{index}" }
    product = Product.new name: "New Product"
    mechanisms = Positioning::Mechanisms.new(product, :position)

    instantiated = 0
    callback = ->(*, payload) { instantiated += payload[:record_count] }

    ActiveSupport::Notifications.subscribed(callback, "instantiation.active_record") do
      mechanisms.send(:lock_positioning_scope!)
    end

    assert_equal 0, instantiated
  end

  def test_lock_positioning_scope_with_optional_scope_association
    skip "SQLite doesn't support row locking" if ENV["DB"] == "sqlite"

    blog = Blog.create name: "Blog"
    blog.posts.create name: "First Post"
    second_post = Post.create name: "Second Post"
    second_post.blog = blog

    mechanisms = Positioning::Mechanisms.new(second_post, :position)

    queries = []
    callback = ->(*, payload) { queries << payload[:sql] }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      mechanisms.send(:lock_positioning_scope!)
    end

    assert_match(/FROM .posts. WHERE .posts.\..blog_id. IS NULL .*FOR UPDATE/i, queries.join("\n"))
    assert_match(/FROM .blogs. WHERE .blogs.\..id. = \S+ .*FOR UPDATE/i, queries.join("\n"))
  end

  def test_lock_positioning_scope_locks_the_parent_without_loading_it
    list = List.create name: "List"
    item = Item.find(list.items.create(name: "Item").id)
    mechanisms = Positioning::Mechanisms.new(item, :position)

    queries = []
    callback = ->(*, payload) { queries << payload[:sql] }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      mechanisms.send(:lock_positioning_scope!)
    end

    list_queries = queries.grep(/FROM .lists./)

    assert_equal 1, list_queries.size
    assert_match(/SELECT .lists.\..id. FROM .lists. WHERE .lists.\..id. = /i, list_queries.first)
    refute item.association(:list).loaded?
  end

  def test_lock_positioning_scope_with_a_missing_parent
    skip "SQLite doesn't support row locking" if ENV["DB"] == "sqlite"

    item = Item.new name: "Item", list_id: 0
    mechanisms = Positioning::Mechanisms.new(item, :position)

    queries = []
    callback = ->(*, payload) { queries << payload[:sql] }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      mechanisms.send(:lock_positioning_scope!)
    end

    assert_match(/FROM .items. WHERE .items.\..list_id. = \S+ .*FOR UPDATE/i, queries.join("\n"))
  end

  def test_lock_positioning_scope_with_nil_scope_association
    skip "SQLite doesn't support row locking" if ENV["DB"] == "sqlite"

    Category.create name: "First Category"
    category = Category.new name: "Second Category"
    mechanisms = Positioning::Mechanisms.new(category, :position)

    queries = []
    callback = ->(*, payload) { queries << payload[:sql] }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      mechanisms.send(:lock_positioning_scope!)
    end

    assert_match(/FROM .categories. WHERE .categories.\..parent_id. IS NULL .*FOR UPDATE/i, queries.join("\n"))
  end

  def test_lock_positioning_scope_with_composite_primary_key_and_nil_scope_association
    item = CompositePrimaryKeyItem.new item_id: 1, account_id: 1, name: "Item"
    mechanisms = Positioning::Mechanisms.new(item, :position)

    queries = []
    callback = ->(*, payload) { queries << payload[:sql] }

    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      mechanisms.send(:lock_positioning_scope!)
    end

    assert_match(/ORDER BY .*item_id.*account_id/i, queries.join("\n"))
  end

  def test_positioning_scope
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"

    mechanisms = Positioning::Mechanisms.new(student, :position)
    assert_equal Author.where(list: list, enabled: true).to_sql, mechanisms.send(:positioning_scope).to_sql
  end

  def test_positioning_scope_was
    first_list = List.create name: "List"
    second_list = List.create name: "List"
    student = first_list.authors.create name: "Student", type: "Author::Student"

    mechanisms = Positioning::Mechanisms.new(student, :position)
    student.list = second_list

    assert_equal Author.where(list: second_list, enabled: true).to_sql, mechanisms.send(:positioning_scope).to_sql

    assert_equal Author.where(list: first_list, enabled: true).to_sql, mechanisms.send(:positioning_scope_was).to_sql
  end

  def test_in_positioning_scope?
    first_list = List.create name: "List"
    second_list = List.create name: "List"
    student = first_list.authors.create name: "Student", type: "Author::Student"

    mechanisms = Positioning::Mechanisms.new(student, :position)
    assert mechanisms.send(:in_positioning_scope?)

    student.list = second_list
    refute mechanisms.send(:in_positioning_scope?)
  end

  def test_positioning_scope_changed?
    first_list = List.create name: "List"
    second_list = List.create name: "List"
    student = first_list.authors.create name: "Student", type: "Author::Student"

    mechanisms = Positioning::Mechanisms.new(student, :position)
    refute mechanisms.send(:positioning_scope_changed?)

    student.list = second_list
    assert mechanisms.send(:positioning_scope_changed?)
  end

  def test_destroyed_via_positioning_scope?
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"
    teacher = list.authors.create name: "Teacher", type: "Author::Teacher"

    mechanisms = Positioning::Mechanisms.new(student, :position)
    refute mechanisms.send(:destroyed_via_positioning_scope?)

    mechanisms = Positioning::Mechanisms.new(teacher, :position)
    teacher.destroy
    refute mechanisms.send(:destroyed_via_positioning_scope?)

    list.destroy
    assert mechanisms.send(:destroyed_via_positioning_scope?)
  end

  def test_destroyed_via_positioning_scope_with_composite_foreign_key
    list = List.create(name: "List")
    parent = CompositePrimaryKeyItem.create(item_id: 1, account_id: 1, list: list, name: "Parent")
    child1 = parent.composite_foreign_key_items.create(name: "Child 1")
    child2 = parent.composite_foreign_key_items.create(name: "Child 2")

    mechanisms = Positioning::Mechanisms.new(child1, :position)
    refute mechanisms.send(:destroyed_via_positioning_scope?)

    mechanisms = Positioning::Mechanisms.new(child2, :position)
    child2.destroy
    refute mechanisms.send(:destroyed_via_positioning_scope?)

    parent.destroy
    assert mechanisms.send(:destroyed_via_positioning_scope?)
  end

  private

  def update_count(&block)
    count = 0
    callback = ->(*, payload) { count += 1 if payload[:sql].start_with?("UPDATE") }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &block)
    count
  end
end

class TestPositioningScopes < Minitest::Test
  include Minitest::Hooks

  def around
    ActiveRecord::Base.transaction do
      super
      raise ActiveRecord::Rollback
    end
  end

  def test_that_it_has_a_version_number
    refute_nil ::Positioning::VERSION
  end

  def test_that_position_columns_starts_empty
    assert_equal({}, List.positioning_columns)
  end

  def test_that_position_columns_has_default_column
    assert_equal({position: {scope_columns: ["list_id"], scope_associations: [:list]}}, Item.positioning_columns)
  end

  def test_that_position_columns_does_not_need_a_scope
    assert_equal({position: {scope_columns: [], scope_associations: []}}, Product.positioning_columns)
  end

  def test_that_position_columns_can_have_multiple_entries
    assert_equal({position: {scope_columns: ["list_id"], scope_associations: [:list]}, category_position: {scope_columns: ["list_id", "category_id"], scope_associations: [:list, :category]}}, CategorisedItem.positioning_columns)
  end

  def test_that_position_columns_will_cope_with_standard_columns
    assert_equal({position: {scope_columns: ["list_id", "enabled"], scope_associations: [:list]}}, Author.positioning_columns)
  end

  def test_that_position_columns_will_cope_with_polymorphic_belong_to
    assert_equal({position: {scope_columns: ["includable_id", "includable_type"], scope_associations: [:includable]}}, Entity.positioning_columns)
  end

  def test_that_position_columns_will_cope_with_composite_foreign_key
    assert_equal(
      {position: {scope_columns: ["cpki_item_id", "cpki_account_id"], scope_associations: [:list]}},
      CompositeForeignKeyItem.positioning_columns
    )
  end

  def test_that_position_columns_will_cope_with_belongs_to_declared_after_positioned
    assert_equal({position: {scope_columns: ["list_id"], scope_associations: [:list]}}, PositionedFirstItem.positioning_columns)
  end

  def test_that_position_columns_are_only_cached_once_resolved
    model = Class.new(ActiveRecord::Base) do
      self.table_name = "positioned_first_items"
      positioned on: :list
    end

    assert_equal({position: {scope_columns: ["list"], scope_associations: []}}, model.positioning_columns)
    refute_same model.positioning_columns, model.positioning_columns

    model.belongs_to :list

    assert_equal({position: {scope_columns: ["list_id"], scope_associations: [:list]}}, model.positioning_columns)
    assert_same model.positioning_columns, model.positioning_columns

    # A column is resolved too
    assert_same Author.positioning_columns, Author.positioning_columns
  end

  def test_that_scope_changes_work_with_belongs_to_declared_after_positioned
    first_list = List.create name: "First List"
    second_list = List.create name: "Second List"
    first_item = PositionedFirstItem.create list: first_list, name: "First Item"
    second_item = PositionedFirstItem.create list: first_list, name: "Second Item"

    first_item.update list: second_list

    assert_equal [1, 1], [first_item.reload, second_item.reload].map(&:position)
  end

  def test_that_position_columns_must_have_unique_keys
    assert_raises(Positioning::Error) do
      Item.send :positioned, on: :list
    end
  end

  def test_that_an_error_is_raised_when_initialising_on_non_base_class
    assert_raises(Positioning::Error) do
      Author::Student.send :positioned
    end
  end

  def test_that_an_error_is_raised_when_initialising_on_an_abstract_class
    abstract_class = Class.new(ActiveRecord::Base) { self.abstract_class = true }

    assert_raises(Positioning::Error) do
      abstract_class.send :positioned
    end
  end

  def test_that_the_default_list_scope_works
    list = List.create name: "First List"
    first_item = list.items.create name: "First Item"
    second_item = list.items.create name: "Second Item"
    third_item = list.items.create name: "Third Item"

    assert_equal [first_item, second_item, third_item],
      Positioning::Mechanisms.new(second_item, :position).send(:positioning_scope).order(:position)
  end

  def test_that_a_custom_position_writer_composes_with_ours
    first_list = List.create name: "First List"
    second_list = List.create name: "Second List"
    first_item = CustomWriterItem.create list: first_list, name: "First Item"
    second_item = CustomWriterItem.create list: first_list, name: "Second Item"
    third_item = CustomWriterItem.create list: second_list, name: "Third Item"
    fourth_item = CustomWriterItem.create list: second_list, name: "Fourth Item"

    second_item.update position: "top"
    assert_equal [1, 2], [second_item.reload, first_item.reload].map(&:position)

    # Assigning the same position it already has still counts as an explicit position in the new scope
    second_item.update list: second_list, position: 1
    assert_equal [1, 2, 3], [second_item.reload, third_item.reload, fourth_item.reload].map(&:position)
  end

  def test_that_destroyed_via_positioning_scope_does_not_call_contract
    list = List.create name: "First List"
    list.items.create name: "First Item"
    list.items.create name: "Second Item"
    list.items.create name: "Third Item"

    Positioning::Mechanisms.any_instance.expects(:contract).never

    list.destroy
  end

  def test_that_not_destroyed_via_positioning_scope_calls_contract
    list = List.create name: "First List"
    list.items.create name: "First Item"
    second_item = list.items.create name: "Second Item"
    list.items.create name: "Third Item"

    Positioning::Mechanisms.any_instance.expects(:contract).once

    second_item.destroy
  end

  def test_that_not_destroyed_via_positioning_scope_closes_gap
    list = List.create name: "First List"
    first_item = list.items.create name: "First Item"
    second_item = list.items.create name: "Second Item"
    third_item = list.items.create name: "Third Item"

    second_item.destroy

    assert_equal [1, 2], [first_item.reload, third_item.reload].map(&:position)
  end

  def test_that_a_halted_destroy_leaves_the_list_intact
    list = List.create name: "First List"
    first_item = RestrictedItem.create list: list, name: "First Item"
    second_item = RestrictedItem.create list: list, name: "Second Item"
    third_item = RestrictedItem.create list: list, name: "Third Item"

    second_item.restrictions.create

    refute second_item.destroy

    assert_equal [1, 2, 3], [first_item.reload, second_item.reload, third_item.reload].map(&:position)

    third_item.destroy

    assert_equal [1, 2], [first_item.reload, second_item.reload].map(&:position)
  end

  def test_that_a_soft_deleted_record_leaves_the_list
    list = List.create name: "First List"
    first_item = SoftDeletableItem.create list: list, name: "First Item"
    second_item = SoftDeletableItem.create list: list, name: "Second Item"
    third_item = SoftDeletableItem.create list: list, name: "Third Item"

    second_item.destroy

    assert_equal [1, 0, 2], [first_item.reload, second_item.reload, third_item.reload].map(&:position)
  end
end

class TestRecordScope < Minitest::Test
  include Minitest::Hooks

  def around
    ActiveRecord::Base.transaction do
      super
      raise ActiveRecord::Rollback
    end
  end

  def test_that_a_default_scope_select_does_not_prevent_a_scope_change
    first_list = List.create name: "First List"
    second_list = List.create name: "Second List"
    first_list.default_scope_items.create name: "First Item"
    second_item = first_list.default_scope_items.create name: "Second Item"

    second_item = DefaultScopeItem.unscoped.find(second_item.id)
    second_item.update list: second_list

    assert_equal [[second_list.id, 1]], DefaultScopeItem.unscoped.where(id: second_item.id).pluck(:list_id, :position)
  end

  def test_that_a_record_hidden_by_a_default_scope_can_change_scope
    list = List.create name: "List"
    first_item = ArchivableItem.create list: list, name: "First Item"
    second_item = ArchivableItem.create list: list, name: "Second Item"
    third_item = ArchivableItem.create list: list, name: "Third Item"

    second_item.update archived_at: Time.current
    assert_equal [1, 2], [first_item.reload, third_item.reload].map(&:position)

    second_item = ArchivableItem.unscoped.find(second_item.id)
    second_item.update archived_at: nil

    assert_equal [1, 2, 3], [first_item.reload, third_item.reload, second_item.reload].map(&:position)
  end

  def test_that_a_primary_key_change_does_not_lose_track_of_the_record
    list = List.create name: "List"
    first_item = list.composite_primary_key_items.create item_id: 1, account_id: 1, name: "First Item"
    second_item = list.composite_primary_key_items.create item_id: 2, account_id: 2, name: "Second Item"
    third_item = list.composite_primary_key_items.create item_id: 3, account_id: 3, name: "Third Item"

    first_item.update account_id: 4, position: 3

    assert_equal [1, 2, 3], [second_item.reload, third_item.reload, first_item.reload].map(&:position)
  end
end

class TestPositioningColumns < Minitest::Test
  include Minitest::Hooks

  def around
    ActiveRecord::Base.transaction do
      super
      raise ActiveRecord::Rollback
    end
  end

  def test_that_a_column_named_order_works
    first_post = Post.create name: "First Post"
    second_post = Post.create name: "Second Post"
    third_post = Post.create name: "Third Post"

    assert_equal [1, 2, 3], [first_post.reload, second_post.reload, third_post.reload].map(&:order)

    second_post.update order: {before: first_post}

    assert_equal [1, 2, 3], [second_post.reload, first_post.reload, third_post.reload].map(&:order)

    first_post.update order: {after: third_post}

    assert_equal [1, 2, 3], [second_post.reload, third_post.reload, first_post.reload].map(&:order)

    third_post.destroy

    assert_equal [1, 2], [second_post.reload, first_post.reload].map(&:order)
  end
end

class TestColumnDefaults < Minitest::Test
  include Minitest::Hooks

  def around
    ActiveRecord::Base.transaction do
      super
      raise ActiveRecord::Rollback
    end
  end

  def test_that_a_column_default_does_not_determine_the_position
    list = List.create name: "List"
    first_item = DefaultPositionItem.create list: list, name: "First Item"
    second_item = DefaultPositionItem.create list: list, name: "Second Item"
    third_item = DefaultPositionItem.create list: list, name: "Third Item"

    assert_equal [1, 2, 3], [first_item.reload, second_item.reload, third_item.reload].map(&:position)
  end

  def test_that_an_explicit_position_equal_to_the_column_default_is_respected
    list = List.create name: "List"
    first_item = DefaultPositionItem.create list: list, name: "First Item"
    second_item = DefaultPositionItem.create list: list, name: "Second Item", position: 0

    assert_equal [1, 2], [second_item.reload, first_item.reload].map(&:position)
  end
end

class TestDuplication < Minitest::Test
  include Minitest::Hooks

  def around
    ActiveRecord::Base.transaction do
      super
      raise ActiveRecord::Rollback
    end
  end

  def test_that_dup_clears_position
    first_list = List.create name: "First List"
    first_item = first_list.items.create name: "First Item"
    second_item = first_list.items.create name: "Second Item"
    third_item = first_list.items.create name: "Third Item"

    assert_equal [1, 2, 3], [first_item.reload, second_item.reload, third_item.reload].map(&:position)

    last_item = first_item.dup
    last_item.save

    assert_equal [1, 2, 3, 4], [first_item.reload, second_item.reload, third_item.reload, last_item.reload].map(&:position)

    fifth_item = first_item.dup
    assert_nil fifth_item.position

    fourth_item = second_item.dup
    sixth_item = third_item.dup

    second_list = first_list.dup
    second_list.save
    second_list.items = fourth_item, fifth_item, sixth_item

    assert_equal [1, 2, 3], [fourth_item.reload, fifth_item.reload, sixth_item.reload].map(&:position)
  end

  def test_that_dup_clears_position_on_sti_subclasses
    list = List.create name: "List"
    student = list.authors.create name: "Student", type: "Author::Student"
    teacher = list.authors.create name: "Teacher", type: "Author::Teacher"

    copy = student.dup
    assert_nil copy.position

    copy.save

    assert_equal [1, 2, 3], [student.reload, teacher.reload, copy.reload].map(&:position)
  end
end

class TestPositioning < Minitest::Test
  include Minitest::Hooks

  def around
    ActiveRecord::Base.transaction do
      super
      raise ActiveRecord::Rollback
    end
  end

  def configure
    @association = :items

    @id = Enumerator.new do |yielder|
      loop do
        yielder.yield(nil)
      end
    end
  end

  def setup
    configure

    @first_list = List.create name: "First List"
    @second_list = List.create name: "Second List"
    @first_item = @first_list.send(@association).create id: @id.next, name: "First Item"
    @second_item = @first_list.send(@association).create id: @id.next, name: "Second Item"
    @third_item = @first_list.send(@association).create id: @id.next, name: "Third Item"
    @fourth_item = @second_list.send(@association).create id: @id.next, name: "Fourth Item"
    @fifth_item = @second_list.send(@association).create id: @id.next, name: "Fifth Item"
    @sixth_item = @second_list.send(@association).create id: @id.next, name: "Sixth Item"

    @models = [
      @first_list, @second_list, @first_item, @second_item,
      @third_item, @fourth_item, @fifth_item, @sixth_item
    ]

    reload_models
  end

  def reload_models
    @models.map(&:reload)
  end

  def test_that_updating_an_item_does_not_change_its_position
    @second_item.update name: "Focus Item"
    reload_models

    assert_equal [1, 2, 3], [@first_item, @second_item, @third_item].map(&:position)
  end

  def test_that_assigning_the_current_position_does_not_write_anything
    [2, {after: @first_item}, {before: @third_item}].each do |position|
      queries = []
      callback = ->(*, payload) { queries << payload[:sql] }

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        @second_item.update position: position
      end

      assert_empty queries.grep(/\AUPDATE/i)
      refute @second_item.saved_change_to_position?
    end

    reload_models

    assert_equal [1, 2, 3], [@first_item, @second_item, @third_item].map(&:position)
  end

  def test_that_prior_item_is_found
    assert_nil @first_item.prior_position
    assert_equal @first_item, @second_item.prior_position
    assert_equal @second_item, @third_item.prior_position
  end

  def test_that_subsequent_item_is_found
    assert_equal @second_item, @first_item.subsequent_position
    assert_equal @third_item, @second_item.subsequent_position
    assert_nil @third_item.subsequent_position
  end

  def test_that_prior_and_subsequent_items_are_nil_without_a_position
    item = @first_list.send(@association).build name: "New Item"

    assert_nil item.prior_position
    assert_nil item.subsequent_position
  end

  def test_that_positions_are_automatically_assigned
    assert_equal [1, 2, 3], [@first_item, @second_item, @third_item].map(&:position)
    assert_equal [1, 2, 3], [@fourth_item, @fifth_item, @sixth_item].map(&:position)
  end

  def test_that_an_item_is_added_to_the_end_of_a_new_scope_by_default
    @second_item.update list: @second_list
    reload_models

    assert_equal [1, 2], [@first_item, @third_item].map(&:position)
    assert_equal [1, 2, 3, 4], [@fourth_item, @fifth_item, @sixth_item, @second_item].map(&:position)
  end

  def test_that_an_item_is_added_to_position_of_a_new_scope_when_explicitly_set
    @second_item.update list: @second_list, position: 2 # NOTE: The same position it already had
    @third_item.update list: @second_list, position: 1
    @first_item.update list: @second_list, position: nil
    reload_models

    assert @first_list.send(@association).empty?
    assert_equal @second_list.send(@association), [@third_item, @fourth_item, @second_item, @fifth_item, @sixth_item, @first_item]
    assert_equal [1, 2, 3, 4, 5, 6], [@third_item, @fourth_item, @second_item, @fifth_item, @sixth_item, @first_item].map(&:position)
  end

  def test_that_position_is_assignable_on_create
    seventh_item = @first_list.send(@association).create id: @id.next, name: "Seventh Item", position: 2
    reload_models

    assert_equal [1, 2, 3, 4], [@first_item, seventh_item, @second_item, @third_item].map(&:position)
  end

  def test_that_position_is_assignable_on_update
    @first_item.update position: 2
    reload_models

    assert_equal [1, 2, 3], [@second_item, @first_item, @third_item].map(&:position)
  end

  def test_that_position_is_assignable_on_update_in_new_scope
    @first_item.update list: @second_list, position: 2
    reload_models

    assert_equal [1, 2], [@second_item, @third_item].map(&:position)
    assert_equal [1, 2, 3, 4], [@fourth_item, @first_item, @fifth_item, @sixth_item].map(&:position)
  end

  def test_that_item_position_is_clamped_up_to_1_on_create
    seventh_item = @first_list.send(@association).create id: @id.next, name: "Seventh Item", position: 0
    reload_models

    assert_equal [1, 2, 3, 4], [seventh_item, @first_item, @second_item, @third_item].map(&:position)
  end

  def test_that_item_position_is_clamped_down_to_max_plus_1_on_create
    seventh_item = @first_list.send(@association).create id: @id.next, name: "Seventh Item", position: 100
    reload_models

    assert_equal [1, 2, 3, 4], [@first_item, @second_item, @third_item, seventh_item].map(&:position)
  end

  def test_that_item_position_is_clamped_up_to_1_on_update
    @second_item.update position: 0
    reload_models

    assert_equal [1, 2, 3], [@second_item, @first_item, @third_item].map(&:position)
  end

  def test_that_item_position_is_clamped_down_to_max_plus_1_on_update
    @second_item.update position: 100
    reload_models

    assert_equal [1, 2, 3], [@first_item, @third_item, @second_item].map(&:position)
  end

  def test_that_item_position_is_clamped_up_to_1_on_update_scope
    @second_item.update list: @second_list, position: 0
    reload_models

    assert_equal [1, 2], [@first_item, @third_item].map(&:position)
    assert_equal [1, 2, 3, 4], [@second_item, @fourth_item, @fifth_item, @sixth_item].map(&:position)
  end

  def test_that_item_position_is_clamped_down_to_max_plus_1_on_update_scope
    @second_item.update list: @second_list, position: 100
    reload_models

    assert_equal [1, 2], [@first_item, @third_item].map(&:position)
    assert_equal [1, 2, 3, 4], [@fourth_item, @fifth_item, @sixth_item, @second_item].map(&:position)
  end

  def test_that_item_is_at_start_of_list_on_create_with_first
    seventh_item = @first_list.send(@association).create id: @id.next, name: "Seventh Item", position: :first
    reload_models

    assert_equal [1, 2, 3, 4], [seventh_item, @first_item, @second_item, @third_item].map(&:position)
  end

  def test_that_item_is_at_start_of_list_on_update_with_first
    @second_item.update position: :first
    reload_models

    assert_equal [1, 2, 3], [@second_item, @first_item, @third_item].map(&:position)
  end

  def test_that_item_is_at_end_of_list_on_create_with_last
    seventh_item = @first_list.send(@association).create id: @id.next, name: "Seventh Item", position: :last
    reload_models

    assert_equal [1, 2, 3, 4], [@first_item, @second_item, @third_item, seventh_item].map(&:position)
  end

  def test_that_item_is_at_end_of_list_on_update_with_last
    @second_item.update position: :last
    reload_models

    assert_equal [1, 2, 3], [@first_item, @third_item, @second_item].map(&:position)
  end

  def test_that_item_is_at_end_of_list_on_create_with_nil
    seventh_item = @first_list.send(@association).create id: @id.next, name: "Seventh Item", position: nil
    reload_models

    assert_equal [1, 2, 3, 4], [@first_item, @second_item, @third_item, seventh_item].map(&:position)
  end

  def test_that_item_is_at_end_of_list_on_update_with_nil
    @second_item.update position: nil
    reload_models

    assert_equal [1, 2, 3], [@first_item, @third_item, @second_item].map(&:position)
  end

  def test_that_items_are_moved_out_of_the_way_on_create_with_before
    seventh_item = @first_list.send(@association).create id: @id.next, name: "Seventh Item", position: {before: @second_item}
    reload_models

    assert_equal [1, 2, 3, 4], [@first_item, seventh_item, @second_item, @third_item].map(&:position)
  end

  def test_that_items_are_moved_out_of_the_way_on_create_with_before_id
    seventh_item = @first_list.send(@association).create id: @id.next, name: "Seventh Item", position: {before: @second_item.id}
    reload_models

    assert_equal [1, 2, 3, 4], [@first_item, seventh_item, @second_item, @third_item].map(&:position)
  end

  def test_that_items_are_moved_out_of_the_way_on_create_with_before_nil
    seventh_item = @first_list.send(@association).create id: @id.next, name: "Seventh Item", position: {before: nil}
    reload_models

    assert_equal [1, 2, 3, 4], [@first_item, @second_item, @third_item, seventh_item].map(&:position)
  end

  def test_that_items_are_moved_out_of_the_way_on_create_with_after
    seventh_item = @first_list.send(@association).create id: @id.next, name: "Seventh Item", position: {after: @second_item}
    reload_models

    assert_equal [1, 2, 3, 4], [@first_item, @second_item, seventh_item, @third_item].map(&:position)
  end

  def test_that_items_are_moved_out_of_the_way_on_create_with_after_id
    seventh_item = @first_list.send(@association).create id: @id.next, name: "Seventh Item", position: {after: @second_item.id}
    reload_models

    assert_equal [1, 2, 3, 4], [@first_item, @second_item, seventh_item, @third_item].map(&:position)
  end

  def test_that_items_are_moved_out_of_the_way_on_create_with_after_nil
    seventh_item = @first_list.send(@association).create id: @id.next, name: "Seventh Item", position: {after: nil}
    reload_models

    assert_equal [1, 2, 3, 4], [seventh_item, @first_item, @second_item, @third_item].map(&:position)
  end

  def test_that_items_are_moved_out_of_the_way_on_update_with_before
    @first_item.update position: {before: @third_item}
    reload_models

    assert_equal [1, 2, 3], [@second_item, @first_item, @third_item].map(&:position)
  end

  def test_that_items_are_moved_out_of_the_way_on_update_with_before_id
    @first_item.update position: {before: @third_item.id}
    reload_models

    assert_equal [1, 2, 3], [@second_item, @first_item, @third_item].map(&:position)
  end

  def test_that_items_are_moved_out_of_the_way_on_update_with_before_nil
    @first_item.update position: {before: nil}
    reload_models

    assert_equal [1, 2, 3], [@second_item, @third_item, @first_item].map(&:position)
  end

  def test_that_items_are_moved_out_of_the_way_on_update_with_after
    @third_item.update position: {after: @first_item}
    reload_models

    assert_equal [1, 2, 3], [@first_item, @third_item, @second_item].map(&:position)
  end

  def test_that_items_are_moved_out_of_the_way_on_update_with_after_id
    @third_item.update position: {after: @first_item.id}
    reload_models

    assert_equal [1, 2, 3], [@first_item, @third_item, @second_item].map(&:position)
  end

  def test_that_items_are_moved_out_of_the_way_on_update_with_after_nil
    @third_item.update position: {after: nil}
    reload_models

    assert_equal [1, 2, 3], [@third_item, @first_item, @second_item].map(&:position)
  end

  def test_that_items_are_moved_out_of_the_way_on_update_scope_with_before
    @second_item.update list: @second_list, position: {before: @sixth_item}
    reload_models

    assert_equal [1, 2], [@first_item, @third_item].map(&:position)
    assert_equal [1, 2, 3, 4], [@fourth_item, @fifth_item, @second_item, @sixth_item].map(&:position)
  end

  def test_that_items_are_moved_out_of_the_way_on_update_scope_with_before_id
    @second_item.update list: @second_list, position: {before: @sixth_item.id}
    reload_models

    assert_equal [1, 2], [@first_item, @third_item].map(&:position)
    assert_equal [1, 2, 3, 4], [@fourth_item, @fifth_item, @second_item, @sixth_item].map(&:position)
  end

  def test_that_items_are_moved_out_of_the_way_on_update_scope_with_before_nil
    @second_item.update list: @second_list, position: {before: nil}
    reload_models

    assert_equal [1, 2], [@first_item, @third_item].map(&:position)
    assert_equal [1, 2, 3, 4], [@fourth_item, @fifth_item, @sixth_item, @second_item].map(&:position)
  end

  def test_that_items_are_moved_out_of_the_way_on_update_scope_with_after
    @second_item.update list: @second_list, position: {after: @fourth_item}
    reload_models

    assert_equal [1, 2], [@first_item, @third_item].map(&:position)
    assert_equal [1, 2, 3, 4], [@fourth_item, @second_item, @fifth_item, @sixth_item].map(&:position)
  end

  def test_that_items_are_moved_out_of_the_way_on_update_scope_with_after_id
    @second_item.update list: @second_list, position: {after: @fourth_item.id}
    reload_models

    assert_equal [1, 2], [@first_item, @third_item].map(&:position)
    assert_equal [1, 2, 3, 4], [@fourth_item, @second_item, @fifth_item, @sixth_item].map(&:position)
  end

  def test_that_items_are_moved_out_of_the_way_on_update_scope_with_after_nil
    @second_item.update list: @second_list, position: {after: nil}
    reload_models

    assert_equal [1, 2], [@first_item, @third_item].map(&:position)
    assert_equal [1, 2, 3, 4], [@second_item, @fourth_item, @fifth_item, @sixth_item].map(&:position)
  end

  def test_that_an_item_must_belong_to_the_scope_of_before_on_create
    assert_raises(Positioning::Error) do
      @second_list.send(@association).create id: @id.next, name: "Seventh Item", position: {before: @second_item}
    end
  end

  def test_that_an_item_id_must_belong_to_the_scope_of_before_on_create
    assert_raises(Positioning::Error) do
      @second_list.send(@association).create id: @id.next, name: "Seventh Item", position: {before: @second_item.id}
    end
  end

  def test_that_an_item_must_belong_to_the_scope_of_after_on_create
    assert_raises(Positioning::Error) do
      @second_list.send(@association).create id: @id.next, name: "Seventh Item", position: {after: @first_item}
    end
  end

  def test_that_an_item_id_must_belong_to_the_scope_of_after_on_create
    assert_raises(Positioning::Error) do
      @second_list.send(@association).create id: @id.next, name: "Seventh Item", position: {after: @first_item.id}
    end
  end

  def test_that_an_item_must_belong_to_the_scope_of_before_on_update
    assert_raises(Positioning::Error) do
      @fifth_item.update position: {before: @second_item}
    end
  end

  def test_that_an_item_id_must_belong_to_the_scope_of_before_on_update
    assert_raises(Positioning::Error) do
      @fifth_item.update position: {before: @second_item.id}
    end
  end

  def test_that_an_item_must_belong_to_the_scope_of_after_on_update
    assert_raises(Positioning::Error) do
      @fifth_item.update position: {after: @first_item}
    end
  end

  def test_that_an_item_id_must_belong_to_the_scope_of_after_on_update
    assert_raises(Positioning::Error) do
      @fifth_item.update position: {after: @first_item.id}
    end
  end

  def test_that_an_error_is_raised_with_invalid_relative_key
    assert_raises(Positioning::Error) do
      @first_list.send(@association).create id: @id.next, name: "Seventh Item", position: {wrong: @second_item.id}
    end

    assert_raises(Positioning::Error) do
      @first_item.update position: {wrong: @second_item.id}
    end
  end

  def test_that_an_error_is_raised_with_invalid_position
    assert_raises(Positioning::Error) do
      @first_list.send(@association).create id: @id.next, name: "Seventh Item", position: :other
    end

    assert_raises(Positioning::Error) do
      @first_item.update position: :other
    end
  end

  def test_destroying_multiple_items
    @first_list.send(@association).limit(2).destroy_all
    @third_item.reload

    assert_equal 1, @third_item.position
  end
end

class TestCompositePrimaryKeyPositioning < TestPositioning
  def configure
    @association = :composite_primary_key_items
    @id = Enumerator.new do |yielder|
      number = 1

      loop do
        yielder.yield([number, number])
        number += 1
      end
    end
  end
end

class TestCompositeForeignKeyPositioning < TestPositioning
  def configure
    @association = :composite_foreign_key_items
    @id = Enumerator.new do |yielder|
      loop do
        yielder.yield(nil)
      end
    end
  end

  def setup
    configure

    list = List.create name: "List"
    @first_list = CompositePrimaryKeyItem.create(item_id: 1, account_id: 1, list: list, name: "First List")
    @second_list = CompositePrimaryKeyItem.create(item_id: 2, account_id: 2, list: list, name: "Second List")
    @first_item = @first_list.send(@association).create id: @id.next, name: "First Item"
    @second_item = @first_list.send(@association).create id: @id.next, name: "Second Item"
    @third_item = @first_list.send(@association).create id: @id.next, name: "Third Item"
    @fourth_item = @second_list.send(@association).create id: @id.next, name: "Fourth Item"
    @fifth_item = @second_list.send(@association).create id: @id.next, name: "Fifth Item"
    @sixth_item = @second_list.send(@association).create id: @id.next, name: "Sixth Item"

    @models = [
      @first_list, @second_list, @first_item, @second_item,
      @third_item, @fourth_item, @fifth_item, @sixth_item
    ]

    reload_models
  end
end

class TestNoScopePositioning < Minitest::Test
  include Minitest::Hooks

  def around
    ActiveRecord::Base.transaction do
      super
      raise ActiveRecord::Rollback
    end
  end

  def setup
    @first_product = Product.create name: "First Product"
    @second_product = Product.create name: "Second Product"
    @third_product = Product.create name: "Third Product"

    @models = [
      @first_product, @second_product, @third_product
    ]

    reload_models
  end

  def reload_models
    @models.map(&:reload)
  end

  def test_initial_positioning
    assert_equal [1, 2, 3], [@first_product, @second_product, @third_product].map(&:position)
  end

  def test_absolute_positioning_create
    positions = [1, 2, 3]

    4.times do |position|
      model = Product.create name: "New Product", position: position
      @models.insert position.clamp(1..3) - 1, model
      positions.push positions.length + 1

      reload_models
      assert_equal Product.all, @models
      assert_equal positions, @models.map(&:position)
    end
  end

  def test_relative_positioning_create
    positions = [1, 2, 3]

    [:before, :after].each do |relative_position|
      [@first_product, @second_product, @third_product, nil].each do |relative_model|
        model = Product.create name: "New Product", position: {"#{relative_position}": relative_model}

        if !relative_model
          if relative_position == :before
            @models.insert @models.length, model
          elsif relative_position == :after
            @models.insert 0, model
          end
        elsif model != relative_model
          if relative_position == :before
            @models.insert @models.index(relative_model), model
          elsif relative_position == :after
            @models.insert @models.index(relative_model) + 1, model
          end
        end

        positions.push positions.length + 1

        reload_models
        assert_equal Product.all, @models
        assert_equal positions, @models.map(&:position)
      end
    end

    [:first, :last, nil].each do |relative_position|
      model = Product.create name: "New Product", position: relative_position

      case relative_position
      when :first
        @models.insert 0, model
      when :last, nil
        @models.insert @models.length, model
      end

      positions.push positions.length + 1

      reload_models
      assert_equal Product.all, @models
      assert_equal positions, @models.map(&:position)
    end
  end

  def test_absolute_positioning_update
    4.times do |position|
      [@first_product, @second_product, @third_product].each do |model|
        model.update position: position
        @models.delete_at @models.index(model)
        @models.insert position.clamp(1..3) - 1, model

        reload_models
        assert_equal Product.all, @models
        assert_equal [1, 2, 3], @models.map(&:position)
      end
    end
  end

  def test_relative_positioning_update
    [:before, :after].each do |relative_position|
      [@first_product, @second_product, @third_product].each do |model|
        [@first_product, @second_product, @third_product, nil].each do |relative_model|
          model.update position: {"#{relative_position}": relative_model}

          if !relative_model
            @models.delete_at @models.index(model)

            if relative_position == :before
              @models.insert @models.length, model
            elsif relative_position == :after
              @models.insert 0, model
            end
          elsif model != relative_model
            @models.delete_at @models.index(model)

            if relative_position == :before
              @models.insert @models.index(relative_model), model
            elsif relative_position == :after
              @models.insert @models.index(relative_model) + 1, model
            end
          end

          reload_models
          assert_equal Product.all, @models
          assert_equal [1, 2, 3], @models.map(&:position)
        end
      end
    end

    [:first, :last, nil].each do |relative_position|
      [@first_product, @second_product, @third_product].each do |model|
        model.update position: relative_position

        @models.delete_at @models.index(model)

        case relative_position
        when :first
          @models.insert 0, model
        when :last, nil
          @models.insert @models.length, model
        end

        reload_models
        assert_equal Product.all, @models
        assert_equal [1, 2, 3], @models.map(&:position)
      end
    end
  end

  def test_destruction
    positions = [1, 2, 3]

    [@second_product, @first_product, @third_product].each do |model|
      index = @models.index(model)
      model.destroy

      @models.delete_at index
      positions.pop

      reload_models
      assert_equal Product.all, @models
      assert_equal positions, @models.map(&:position)
    end
  end
end

class TestNullPositions < Minitest::Test
  include Minitest::Hooks

  def around
    ActiveRecord::Base.transaction do
      super
      raise ActiveRecord::Rollback
    end
  end

  def setup
    @list = List.create name: "List"
    @other_list = List.create name: "Other List"
    @legacy_item = @list.new_items.create name: "Legacy Item"
    @first_item = @list.new_items.create name: "First Item"
    @second_item = @list.new_items.create name: "Second Item"

    # A row that predates positioning (or hasn't been healed yet)
    @legacy_item.update_columns position: nil
    @first_item.update_columns position: 1
    @second_item.update_columns position: 2
  end

  def test_that_a_null_position_can_be_given_a_position
    @legacy_item.update position: 1

    assert_equal [1, 2, 3], [@legacy_item.reload, @first_item.reload, @second_item.reload].map(&:position)
  end

  def test_that_a_null_position_can_be_moved_to_the_end
    @legacy_item.update position: :last

    assert_equal [1, 2, 3], [@first_item.reload, @second_item.reload, @legacy_item.reload].map(&:position)
  end

  def test_that_a_null_position_can_be_positioned_relatively
    @legacy_item.update position: {after: @first_item}

    assert_equal [1, 2, 3], [@first_item.reload, @legacy_item.reload, @second_item.reload].map(&:position)
  end

  def test_that_destroying_a_null_position_leaves_the_list_intact
    @legacy_item.destroy

    assert_equal [1, 2], [@first_item.reload, @second_item.reload].map(&:position)
  end

  def test_that_moving_a_null_position_to_another_scope_leaves_the_list_intact
    @legacy_item.update list: @other_list

    assert_equal [1, 2], [@first_item.reload, @second_item.reload].map(&:position)
    assert_equal 1, @legacy_item.reload.position
  end

  def test_that_destroying_a_record_whose_row_is_already_gone_does_not_raise
    item = @list.items.create name: "Item"
    Item.where(id: item.id).delete_all

    item.destroy

    assert item.destroyed?
  end
end

class TestSTIPositioning < Minitest::Test
  include Minitest::Hooks

  def around
    ActiveRecord::Base.transaction do
      super
      raise ActiveRecord::Rollback
    end
  end

  def setup
    @first_list = List.create name: "First List"
    @second_list = List.create name: "Second List"

    @first_student = @first_list.authors.create name: "First Student", type: "Author::Student"
    @first_teacher = @first_list.authors.create name: "First Teacher", type: "Author::Teacher"
    @second_student = @first_list.authors.create name: "Second Student", type: "Author::Student"
    @second_teacher = @first_list.authors.create name: "Second Teacher", type: "Author::Teacher"
    @third_student = @first_list.authors.create name: "Third Student", type: "Author::Student"
    @third_teacher = @first_list.authors.create name: "Third Teacher", type: "Author::Teacher"
    @fourth_student = @second_list.authors.create name: "Fourth Student", type: "Author::Student"
    @fourth_teacher = @second_list.authors.create name: "Fourth Teacher", type: "Author::Teacher"
    @fifth_student = @second_list.authors.create name: "Fifth Student", type: "Author::Student"
    @fifth_teacher = @second_list.authors.create name: "Fifth Teacher", type: "Author::Teacher"
    @sixth_student = @second_list.authors.create name: "Sixth Student", type: "Author::Student"
    @sixth_teacher = @second_list.authors.create name: "Sixth Teacher", type: "Author::Teacher"

    @first_list_models = [
      @first_student, @first_teacher, @second_student,
      @second_teacher, @third_student, @third_teacher
    ]

    @second_list_models = [
      @fourth_student, @fourth_teacher, @fifth_student,
      @fifth_teacher, @sixth_student, @sixth_teacher
    ]

    reload_models
  end

  def reload_models
    [@first_list, @second_list].map(&:reload)
    @first_list_models.map(&:reload)
    @second_list_models.map(&:reload)
  end

  def test_initial_positioning
    assert_equal [1, 2, 3, 4, 5, 6], [
      @first_student, @first_teacher, @second_student,
      @second_teacher, @third_student, @third_teacher
    ].map(&:position)

    assert_equal [1, 2, 3, 4, 5, 6], [
      @fourth_student, @fourth_teacher, @fifth_student,
      @fifth_teacher, @sixth_student, @sixth_teacher
    ].map(&:position)
  end

  def test_absolute_positioning_create
    types = ["Author::Student", "Author::Teacher"].cycle

    [[@first_list, @first_list_models], [@second_list, @second_list_models]].each do |(list, models)|
      positions = [1, 2, 3, 4, 5, 6]

      4.times do |position|
        model = list.authors.create name: "New Author", position: position, type: types.next
        models.insert position.clamp(1..3) - 1, model
        positions.push positions.length + 1

        reload_models
        assert_equal list.authors, models
        assert_equal positions, models.map(&:position)
      end
    end
  end

  def test_relative_positioning_create
    types = ["Author::Student", "Author::Teacher"].cycle

    [[@first_list, @first_list_models], [@second_list, @second_list_models]].each do |(list, models)|
      positions = [1, 2, 3, 4, 5, 6]

      [:before, :after].each do |relative_position|
        [*models.dup, nil].each do |relative_model|
          model = list.authors.create name: "New Author", position: {"#{relative_position}": relative_model},
            type: types.next

          if !relative_model
            if relative_position == :before
              models.insert models.length, model
            elsif relative_position == :after
              models.insert 0, model
            end
          elsif model != relative_model
            if relative_position == :before
              models.insert models.index(relative_model), model
            elsif relative_position == :after
              models.insert models.index(relative_model) + 1, model
            end
          end

          positions.push positions.length + 1

          reload_models
          assert_equal list.authors, models
          assert_equal positions, models.map(&:position)
        end
      end

      [:first, :last, nil].each do |relative_position|
        model = list.authors.create name: "New Author", position: relative_position, type: types.next

        case relative_position
        when :first
          models.insert 0, model
        when :last, nil
          models.insert models.length, model
        end

        positions.push positions.length + 1

        reload_models
        assert_equal list.authors, models
        assert_equal positions, models.map(&:position)
      end
    end
  end

  def test_absolute_positioning_update
    [[@first_list, @first_list_models, @second_list, @second_list_models],
      [@second_list, @second_list_models, @first_list, @first_list_models]]
      .each do |(list, models, other_list, other_models)|
      models.dup.each do |model|
        8.times do |position|
          model.update position: position
          models.delete_at models.index(model)
          models.insert position.clamp(1..6) - 1, model

          reload_models
          assert_equal list.authors, models
          assert_equal [1, 2, 3, 4, 5, 6], models.map(&:position)
        end
      end
    end
  end

  def test_absolute_positioning_update_scope
    positions = [1, 2, 3, 4, 5, 6]
    other_positions = [1, 2, 3, 4, 5, 6]

    [[@first_list, @first_list_models, @second_list, @second_list_models],
      [@second_list, @second_list_models, @first_list, @first_list_models]]
      .each do |(list, models, other_list, other_models)|
      models.dup.each do |model|
        8.times do |position|
          model.update position: position, list: other_list

          models.delete_at models.index(model)
          other_models.insert position.clamp(1..6) - 1, model
          positions.pop
          other_positions.push other_positions.length + 1

          reload_models
          assert_equal list.authors, models
          assert_equal other_list.authors, other_models
          assert_equal positions, models.map(&:position)
          assert_equal other_positions, other_models.map(&:position)

          list, other_list = other_list, list
          models, other_models = other_models, models
          positions, other_positions = other_positions, positions
        end
      end
    end
  end

  def test_relative_positioning_update
    [[@first_list, @first_list_models], [@second_list, @second_list_models]]
      .each do |(list, models)|
      models.dup.each do |model|
        [:before, :after].each do |relative_position|
          [*models.dup, nil].each do |relative_model|
            model.update position: {"#{relative_position}": relative_model}

            if !relative_model
              models.delete_at models.index(model)

              if relative_position == :before
                models.insert models.length, model
              elsif relative_position == :after
                models.insert 0, model
              end
            elsif model != relative_model
              models.delete_at models.index(model)

              if relative_position == :before
                models.insert models.index(relative_model), model
              elsif relative_position == :after
                models.insert models.index(relative_model) + 1, model
              end
            end

            reload_models
            assert_equal list.authors, models
            assert_equal [1, 2, 3, 4, 5, 6], models.map(&:position)
          end
        end

        [:first, :last, nil].each do |relative_position|
          model.update position: relative_position
          models.delete_at models.index(model)

          case relative_position
          when :first
            models.insert 0, model
          when :last, nil
            models.insert models.length, model
          end

          reload_models
          assert_equal list.authors, models
          assert_equal [1, 2, 3, 4, 5, 6], models.map(&:position)
        end
      end
    end
  end

  def test_relative_positioning_update_scope
    positions = [1, 2, 3, 4, 5, 6]
    other_positions = [1, 2, 3, 4, 5, 6]

    [[@first_list, @first_list_models, @second_list, @second_list_models],
      [@second_list, @second_list_models, @first_list, @first_list_models]]
      .each do |(list, models, other_list, other_models)|
      models.dup.each do |model|
        [:before, :after].each do |relative_position|
          other_models.dup.zip(models.dup).flatten.each do |relative_model|
            model.update position: {"#{relative_position}": relative_model}, list: relative_model.list
            list_changed = model.list_id_previously_changed?

            if model != relative_model
              models.delete_at models.index(model)

              if list_changed
                if relative_position == :before
                  other_models.insert other_models.index(relative_model), model
                elsif relative_position == :after
                  other_models.insert other_models.index(relative_model) + 1, model
                end

                positions.pop
                other_positions.push other_positions.length + 1
              elsif relative_position == :before
                models.insert models.index(relative_model), model
              elsif relative_position == :after
                models.insert models.index(relative_model) + 1, model
              end
            end

            reload_models
            assert_equal list.authors, models
            assert_equal other_list.authors, other_models
            assert_equal positions, models.map(&:position)
            assert_equal other_positions, other_models.map(&:position)

            if list_changed
              list, other_list = other_list, list
              models, other_models = other_models, models
              positions, other_positions = other_positions, positions
            end
          end
        end
      end
    end
  end

  def test_relative_positioning_update_scope_relative_nil
    positions = [1, 2, 3, 4, 5, 6]
    other_positions = [1, 2, 3, 4, 5, 6]

    [[@first_list, @first_list_models, @second_list, @second_list_models],
      [@second_list, @second_list_models, @first_list, @first_list_models]]
      .each do |(list, models, other_list, other_models)|
      models.dup.each do |model|
        [:before, :after].each do |relative_position|
          [other_list, list].each do |relative_list|
            model.update position: {"#{relative_position}": nil}, list: relative_list

            models.delete_at models.index(model)

            if relative_position == :before
              other_models.insert other_models.length, model
            elsif relative_position == :after
              other_models.insert 0, model
            end

            positions.pop
            other_positions.push other_positions.length + 1

            reload_models
            assert_equal list.authors, models
            assert_equal other_list.authors, other_models
            assert_equal positions, models.map(&:position)
            assert_equal other_positions, other_models.map(&:position)

            list, other_list = other_list, list
            models, other_models = other_models, models
            positions, other_positions = other_positions, positions
          end
        end

        [:first, :last, nil].each do |relative_position|
          [other_list, list].each do |relative_list|
            model.update position: relative_position, list: relative_list

            models.delete_at models.index(model)

            case relative_position
            when :first
              other_models.insert 0, model
            when :last, nil
              other_models.insert other_models.length, model
            end

            positions.pop
            other_positions.push other_positions.length + 1

            reload_models
            assert_equal list.authors, models
            assert_equal other_list.authors, other_models
            assert_equal positions, models.map(&:position)
            assert_equal other_positions, other_models.map(&:position)

            list, other_list = other_list, list
            models, other_models = other_models, models
            positions, other_positions = other_positions, positions
          end
        end
      end
    end
  end

  def test_destruction
    second_list_models_for_iteration = @second_list_models.slice(0, 3)
      .zip(@second_list_models.slice(3, 3)).flatten

    [[@first_list, @first_list_models, @first_list_models.dup],
      [@second_list, @second_list_models, second_list_models_for_iteration]]
      .each do |(list, models, models_for_iteration)|
      positions = [1, 2, 3, 4, 5, 6]

      models_for_iteration.each do |model|
        index = models.index(model)
        model.destroy

        models.delete_at index
        positions.pop

        reload_models
        assert_equal list.authors, models
        assert_equal positions, models.map(&:position)
      end
    end
  end
end

class TestScopeBehaviour < Minitest::Test
  include Minitest::Hooks

  def around
    ActiveRecord::Base.transaction do
      super
      raise ActiveRecord::Rollback
    end
  end

  def test_that_prior_and_subsequent_items_stay_within_their_scope
    first_list = List.create name: "First List"
    second_list = List.create name: "Second List"
    first_list.items.create name: "First Item"
    second_item = first_list.items.create name: "Second Item"
    third_item = second_list.items.create name: "Third Item"
    fourth_item = second_list.items.create name: "Fourth Item"
    fifth_item = second_list.items.create name: "Fifth Item"

    assert_equal third_item, fourth_item.prior_position
    assert_equal fifth_item, fourth_item.subsequent_position
    assert_nil third_item.prior_position
    assert_nil second_item.subsequent_position
  end

  def test_that_each_positioned_column_is_maintained_independently
    list = List.create name: "List"
    first_category = Category.create name: "First Category"
    second_category = Category.create name: "Second Category"
    first_item = CategorisedItem.create list: list, category: first_category, name: "First Item"
    second_item = CategorisedItem.create list: list, category: second_category, name: "Second Item"
    third_item = CategorisedItem.create list: list, category: first_category, name: "Third Item"

    assert_equal [[1, 1], [2, 1], [3, 2]], [first_item, second_item, third_item].map { |item| [item.position, item.category_position] }

    third_item.update category: second_category

    assert_equal [[1, 1], [2, 1], [3, 2]],
      [first_item, second_item, third_item].map { |item| item.reload.slice(:position, :category_position).values }

    first_item.update position: :last

    assert_equal [[3, 1], [1, 1], [2, 2]],
      [first_item, second_item, third_item].map { |item| item.reload.slice(:position, :category_position).values }
  end

  def test_that_destroying_via_an_association_outside_the_scope_closes_the_gap
    list = List.create name: "List"
    first_category = Category.create name: "First Category"
    second_category = Category.create name: "Second Category"
    first_item = CategorisedItem.create list: list, category: first_category, name: "First Item"
    CategorisedItem.create list: list, category: second_category, name: "Second Item"
    third_item = CategorisedItem.create list: list, category: first_category, name: "Third Item"

    second_category.destroy

    assert_equal [[1, 1], [2, 2]], [first_item, third_item].map { |item| item.reload.slice(:position, :category_position).values }
  end

  def test_that_dup_clears_every_positioned_column
    list = List.create name: "List"
    category = Category.create name: "Category"
    item = CategorisedItem.create list: list, category: category, name: "Item"

    copy = item.dup

    assert_nil copy.position
    assert_nil copy.category_position
  end

  def test_that_polymorphic_scopes_are_distinguished_by_type
    list = List.create id: 9001, name: "List"
    blog = Blog.create id: 9001, name: "Blog"
    first_entity = Entity.create includable: list, name: "First Entity"
    second_entity = Entity.create includable: blog, name: "Second Entity"
    third_entity = Entity.create includable: list, name: "Third Entity"

    assert_equal [1, 1, 2], [first_entity, second_entity, third_entity].map { |entity| entity.reload.position }

    first_entity.update includable: blog

    assert_equal [2, 1, 1], [first_entity, second_entity, third_entity].map { |entity| entity.reload.position }
  end

  def test_that_destroying_a_polymorphic_parent_does_not_reposition_its_children
    list = List.create name: "List"
    list.entities.create name: "First Entity"
    list.entities.create name: "Second Entity"

    Positioning::Mechanisms.any_instance.expects(:contract).never

    list.destroy
  end

  def test_that_a_column_scope_keeps_separate_lists
    first_blog = Blog.create name: "First Blog", enabled: true
    second_blog = Blog.create name: "Second Blog", enabled: false
    third_blog = Blog.create name: "Third Blog", enabled: true

    assert_equal [1, 1, 2], [first_blog, second_blog, third_blog].map { |blog| blog.reload.position }

    first_blog.update enabled: false

    assert_equal [2, 1, 1], [first_blog, second_blog, third_blog].map { |blog| blog.reload.position }
  end

  def test_that_a_nil_scope_is_a_list_of_its_own
    first_root = Category.create name: "First Root"
    second_root = Category.create name: "Second Root"
    child = Category.create name: "Child", parent: first_root

    assert_equal [1, 2, 1], [first_root, second_root, child].map { |category| category.reload.position }

    second_root.update parent: first_root

    assert_equal [1, 2, 1], [first_root, second_root, child].map { |category| category.reload.position }

    child.update parent: nil

    assert_equal [1, 1, 2], [first_root, second_root, child].map { |category| category.reload.position }
  end

  def test_that_records_without_an_optional_parent_form_a_list
    blog = Blog.create name: "Blog"
    first_post = Post.create name: "First Post"
    second_post = Post.create name: "Second Post"
    third_post = blog.posts.create name: "Third Post"

    assert_equal [1, 2, 1], [first_post, second_post, third_post].map { |post| post.reload.position }

    first_post.update blog: blog

    assert_equal [2, 1, 1], [first_post, second_post, third_post].map { |post| post.reload.position }
  end
end

class TestOptimisticLocking < Minitest::Test
  include Minitest::Hooks

  def around
    ActiveRecord::Base.transaction do
      super
      raise ActiveRecord::Rollback
    end
  end

  def setup
    @first_list = List.create name: "First List"
    @second_list = List.create name: "Second List"
    @first_item = LockVersionItem.create list: @first_list, name: "First Item"
    @second_item = LockVersionItem.create list: @first_list, name: "Second Item"
    @third_item = LockVersionItem.create list: @first_list, name: "Third Item"
  end

  def test_moving_a_record_within_its_list
    @third_item.update! position: 1

    assert_equal [[2, 0], [3, 0], [1, 1]], positions_and_lock_versions
  end

  def test_moving_a_record_to_another_list
    @second_item.update! list: @second_list

    assert_equal [[1, 0], [1, 1], [2, 0]], positions_and_lock_versions
  end

  def test_moving_a_stale_record_raises_and_moves_nothing
    stale_item = LockVersionItem.find(@third_item.id)
    @third_item.update! position: 1

    assert_raises(ActiveRecord::StaleObjectError) do
      LockVersionItem.transaction(requires_new: true) { stale_item.update! position: 2 }
    end

    assert_equal [[2, 0], [3, 0], [1, 1]], positions_and_lock_versions
  end

  private

  def positions_and_lock_versions
    [@first_item, @second_item, @third_item].map { |item| item.reload.slice(:position, :lock_version).values }
  end
end
