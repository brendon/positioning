## [Unreleased]

- Fix gaps, duplicate positions, misplaced records and unique index violations on MySQL when saves to the same list overlap. A transaction's first read fixes what it sees at REPEATABLE READ, and when that read came before our lock, the transaction couldn't see what others committed while it waited. A scope's `belongs_to` parent is now locked by its key without being loaded first (or going through its default scope), so a save on its own reads nothing before the lock. When something else has read first (a validation, a callback, your own query), positions are read with locks. That can make other writers wait, and makes some deadlocks more likely. See the Concurrency section of the README.
- Healing now reads the records it renumbers with locks. On MySQL, healing inside a transaction that had already read could miss records others had just added to the list, and leave them with negative positions.
- Fix moving a record to another list when another transaction has moved it to a different list since it was loaded. The list it was actually in wasn't locked while its records were moved up, so a save to that list at the same time could leave a gap. That list is now locked too.

## [0.5.1] - 2026-12-15

- Fix moving a record (changing its position or its scope) raising `ActiveRecord::StaleObjectError` on models with optimistic locking (a `lock_version` column). Before the record was saved, we set its position to 0 with an `update_all` that also incremented its `lock_version` in the database, so the record's own save then matched no rows. Healing also no longer increments `lock_version` on the records it renumbers, so copies of them that are already loaded can still be saved. Thanks @dsatch!
- Fix saves to a list whose `belongs_to` parent is `nil` (e.g. the roots of a tree) taking no lock at all, so that on PostgreSQL concurrent saves to that list could give records the same position. The records in the scope are now locked instead, as for scopes without a `belongs_to` association.
- When a scope has no `belongs_to` association, lock the records in it without loading them. Before, every create, update and destroy loaded every record in the scope (for a model with no scope, every record in the table) just to lock them.
- When healing a scope that has no `belongs_to` association (or whose parent is `nil`), lock its records in primary key order. On MySQL, healing next to saves to the same list deadlocked more often without it.
- Document how to avoid a deadlock between transactions that each write a row referencing a list's parent by foreign key and then position a record in that list.

## [0.5.0] - 2026-11-11

- Require Active Record 7.2+ and Ruby 3.3+, matching what's tested. Bundler will keep apps on older versions on 0.4.10.
- `prior_*` and `subsequent_*` now return `nil` (rather than raising) for records without a position.
- A position writer defined in the model now composes with positioning's via `super`.
- `belongs_to` scopes are now recognised even when declared after `positioned` (e.g. in a concern included later).
- Don't write anything when an assigned position doesn't change. `updated_at` is no longer bumped and `saved_change_to_position?` is false in that case.
- Fix a destroy halted by a callback declared after `positioned` (e.g. `dependent: :restrict_with_error`), inside a transaction that's already open, leaving the record at position 0 and the records after it moved up.
- Add tests for behaviour that mutation testing showed was untested.
- Document caveats around validating the position column, halting callbacks, operations that bypass positioning, and the limits of row locking.

## [0.4.10] - 2026-11-09

- Fix MySQL deadlocks when adding a record to the end of a list while another transaction holds the list's first row and then waits on the scope lock, such as a `touch: true` chain from a child. When nothing needs to move, we no longer run the query that locked that row.

## [0.4.9] - 2026-11-06

- Fix the healer not locking scopes without a `belongs_to` association (or with a nil one).
- Fix scope changes for records hidden by, or partially selected by, a default scope, and when changing part of a composite primary key.
- A default on the position column no longer places new records at the start of the list.
- Raise when `positioned` is called on an abstract class, as the error message already said.
- Fix `dup` not clearing positions, and `heal_*_column!` raising, on STI subclasses.
- Fix healing raising a unique index violation with a custom order, or with existing zero or negative positions. Tied positions are now healed in primary key order.
- Fix lists being corrupted when a record with a NULL position (or whose row is already gone) is updated or destroyed.

## [0.4.8] - 2026-03-28

- Fix `belongs_to` scopes with a composite foreign key, both when positioning records and when they're destroyed through their scope's parent.

## [0.4.7] - 2025-08-09

- Fix `solidify_position` so that it properly raises an error for an invalid string position.

## [0.4.6] - 2025-05-01

- Fix healing for positioning with nullable scope (parent in trees, for example). Thanks @pyromaniac!

## [0.4.5] - 2024-12-04

- Fix healing a list with a default scope `:order` and/or `:select`. Thanks @LukasSkywalker!

## [0.4.4] - 2024-11-20

- Add `funding_uri` to gemspec.

## [0.4.3] - 2024-11-18

- Add support for polymorphic `belongs_to` where we add both the `id` and the `type` to the scope.

## [0.4.2] - 2024-11-08

NOTE: Versions 0.4.0 and 0.4.1 contain fatal flaws with the locking logic. Upgrade as soon as you can.

- Fix cases where locking wasn't executed where there were no associated scopes.
- Fix locking causing the in-memory record to be reloaded from the database. We only need the lock, not the reloaded record.

## [0.4.1] - 2024-11-07

- Fix locking where a `belongs_to` association is `optional: true`.

## [0.4.0] - 2024-11-07

- BREAKING CHANGE: Advisory Lock has been removed. If you explicitly define `advisory_lock: false` in your `positioned` call, you'll need to remove this.
- CAUTION: The Advisory Lock replacement is row locking. Where `belongs_to` associations exist, we lock the associated record(s), and that limits the locking scope down to the record's current scope, and potentially the scope it belonged to before a change in scope. If there are no `belongs_to` associations then the records that belong to the current (and potentially new) scope are locked, or all the records in the table are locked if there is no scope. Please report any deadlock issues.

## [0.3.0] - 2024-10-12

- POSSIBLY BREAKING: Clear all position columns on a duplicate created with `dup`.

## [0.2.6] - 2024-08-21

- Implement list healing so that existing lists can be fixed up when implementing `positioned` or if the list somehow gets corrupted.
- Tidy up Advisory Lock code.

## [0.2.5] - 2024-08-10

- Implemented composite primary key support. Thanks @jackozi for the original PR and the nudge to get this done!

## [0.2.4] - 2024-07-31

- Avoid unnecessary SQL queries when the position hasn't changed.

## [0.2.3] - 2024-07-06

- Advisory Lock can now be optionally turned off via `advisory_lock: false` on your `positioned` call. See the README for more details. Advisory Lock remains on by default. Thanks @joaomarcos96!

## [0.2.2] - 2024-05-17

- When destroying a positioned item, first move it out of the way (position = 0) then contract the scope. Do this before destruction. Moving the item out of the way memoizes its original position to cope with the case where multiple items are destroyed with `destroy_all` as they'll have their position column cached. Thanks @james-reading for the report.

## [0.2.1] - 2024-04-08

- Fetch the adapter_name from #connection_db_config (@tijn)
- Use `quote_table_name_for_assignment` in `update_all` calls to guard against reserved word column names.

## [0.2.0] - 2024-03-12

- Add an Advisory Lock to ensure isolation for the entirety of the create, update, and destroy cycles.
- Add SQLite Advisory Lock support using a file lock.

## [0.1.7] - 2024-03-06

- Separated the Concern that is included into ActiveRecord::Base into its own submodule so that Mechanisms isn't also included.
- Added the RelativePosition Struct and documentation to make it easier to supply relative positions via form helpers.

## [0.1.6] - 2024-03-05

- Allow the position to be passed as a JSON object so that we can pass in complex positions from the browser more easily.

## [0.1.5] - 2024-03-04

- Allow empty strings to represent nil for the purposes of solidifying a position

## [0.1.4] - 2024-03-04

- Fix bug relating to relative position hash coming from Rails being a Hash With Indifferent Access

## [0.1.3] - 2024-03-04

- Internal refactoring of Mechanisms for clarity
- Additional unit testing of Mechanisms
- Added additional Ruby and Rails versions to the Github Actions matrix

## [0.1.2] - 2024-02-29

- Fix a bug related to the scope changing with an explicitly set position value that is the same as the original position.

## [0.1.1] - 2024-02-25

- Fix issues with STI based models

## [0.1.0] - 2024-02-24

- Initial release
