module Positioning
  class Mechanisms
    def initialize(positioned, column)
      @positioned = positioned
      @column = column.to_sym
    end

    def prior
      positioning_scope.where(@column => position - 1).first unless position.nil?
    end

    def subsequent
      positioning_scope.where(@column => position + 1).first unless position.nil?
    end

    def create_position(skip_if: nil)
      return if takeable? && skip?(skip_if)

      lock_positioning_scope!

      clear_position unless position_changed?

      solidify_position

      expand(positioning_scope, position..)
    end

    def update_position(skip_if: nil)
      return if takeable? && skip?(skip_if)
      return unless positioning_scope_changed? || position_changed?

      lock_positioning_scope!
      position_was = self.position_was

      clear_position if positioning_scope_changed? && !position_changed?

      solidify_position

      return forget_position_change if staying_put?

      move_out_of_the_way

      if position_was.nil?
        expand(positioning_scope, position..)
      elsif positioning_scope_changed?
        contract(positioning_scope_was, position_was..)
        expand(positioning_scope, position..)
      elsif position_was > position
        expand(positioning_scope, position..position_was)
      else
        contract(positioning_scope, position_was..position)
      end
    end

    def destroy_position(skip_if: nil)
      return yield if destroyed_via_positioning_scope? || skip?(skip_if)

      lock_positioning_scope!
      position_was = self.position_was
      positioning_scope = self.positioning_scope

      if yield
        move_out_of_the_way
        contract(positioning_scope, (position_was + 1)..) unless position_was.nil?
      end
    end

    private

    # Whether the model says to leave this record alone (`positioned skip:`):
    # true, the name of a method on the record, or a lambda.
    def skip?(condition)
      case condition
      when nil, false, true
        condition.present?
      when Symbol, String
        @positioned.send(condition)
      else
        condition.arity.zero? ? @positioned.instance_exec(&condition) : condition.call(@positioned)
      end
    end

    # Only a whole number can be stored as it is: anything else (nil, :last,
    # a relative position) still needs working out.
    def takeable?
      position.is_a?(Integer) && position.positive?
    end

    def base_class
      @positioned.class.base_class
    end

    def primary_key
      base_class.primary_key
    end

    def quoted_column
      base_class.with_connection do |connection|
        connection.quote_table_name_for_assignment base_class.table_name, @column
      end
    end

    def record_scope
      base_class.unscoped.where primary_key => [@positioned.id_in_database]
    end

    def position
      @positioned.send @column
    end

    def position=(position)
      @positioned.send :"#{@column}=", position
    end

    def clear_position
      self.position = nil
    end

    def position_changed?
      @positioned.send :"#{@column}_changed?"
    end

    def position_was
      return @position_was if defined?(@position_was)

      @position_was = record_scope.pick(@column)
    end

    def staying_put?
      !positioning_scope_changed? && position == position_was
    end

    def forget_position_change
      @positioned.clear_attribute_changes [@column]
    end

    def move_out_of_the_way
      record_scope.update_all "#{quoted_column} = 0"
    end

    def expand(scope, range)
      if scope.where(@column => range).update_all("#{quoted_column} = #{quoted_column} * -1").positive?
        scope.where(@column => ..-1).update_all "#{quoted_column} = #{quoted_column} * -1 + 1"
      end
    end

    def contract(scope, range)
      if scope.where(@column => range).update_all("#{quoted_column} = #{quoted_column} * -1").positive?
        scope.where(@column => ..-1).update_all "#{quoted_column} = #{quoted_column} * -1 - 1"
      end
    end

    def solidify_position
      position_before_type_cast = @positioned.read_attribute_before_type_cast(@column)

      if position_before_type_cast.is_a? String
        begin
          position_before_type_cast = JSON.parse(position_before_type_cast, symbolize_names: true)
        rescue JSON::ParserError
        end

        if position_before_type_cast.is_a?(String) && position_before_type_cast.present?
          position_before_type_cast = position_before_type_cast.to_sym
        end
      elsif position_before_type_cast.is_a? Hash
        position_before_type_cast = position_before_type_cast.symbolize_keys
      end

      case position_before_type_cast
      when Integer
        self.position = position_before_type_cast.clamp(1..last_position)
      when :first, {after: nil}, {after: ""}
        self.position = 1
      when nil, "", :last, {before: nil}, {before: ""}
        self.position = last_position
      when Hash
        relative_position, relative_record_or_id = *position_before_type_cast.first

        unless [:before, :after].include? relative_position
          raise Error.new, "relative `#{@column}` must be either :before, :after"
        end

        relative_id = if relative_record_or_id.is_a? base_class
          relative_record_or_id.id
        else
          relative_record_or_id
        end

        relative_record_scope = positioning_scope.where(primary_key => [relative_id])

        unless relative_record_scope.exists?
          raise Error.new, "relative `#{@column}` record must be in the same scope"
        end

        solidified_position = relative_record_scope.pick(@column)
        solidified_position += 1 if relative_position == :after
        solidified_position -= 1 if in_positioning_scope? && position_was < solidified_position

        self.position = solidified_position
      else
        raise Error.new,
          %(`#{@column}` must be an Integer, :first, :last, ) +
            %{before: (#{base_class.name}, #{primary_key}, nil, or ""), } +
            %{after: (#{base_class.name}, #{primary_key}, nil or ""), nil or ""}
      end
    end

    def last_position
      (positioning_scope.maximum(@column) || 0) + (in_positioning_scope? ? 0 : 1)
    end

    def scope_columns
      base_class.positioning_columns[@column][:scope_columns]
    end

    def scope_associations
      base_class.positioning_columns[@column][:scope_associations]
    end

    def positioning_scope
      scope_of @positioned
    end

    def lock_positioning_scope!
      lock_scope_of record_scope.first if @positioned.persisted? && positioning_scope_changed?
      lock_scope_of @positioned
    end

    def lock_scope_of(record)
      associated_records = scope_associations.filter_map do |scope_association|
        record.send(scope_association)
      end

      if associated_records.any?
        associated_records.each do |associated_record|
          associated_record.class.base_class.lock.find(associated_record.id)
        end
      else
        scope_of(record).reorder(primary_key).lock.ids
      end
    end

    def positioning_scope_was
      scope_of record_scope.first
    end

    def scope_of(record)
      base_class.where record.slice(*scope_columns)
    end

    def in_positioning_scope?
      @positioned.persisted? &&
        positioning_scope.where(primary_key => [@positioned.id_in_database]).where.not(@column => nil).exists?
    end

    def positioning_scope_changed?
      scope_columns.any? do |scope_column|
        @positioned.attribute_changed?(scope_column)
      end
    end

    def destroyed_via_positioning_scope?
      @positioned.destroyed_by_association && scope_columns.any? do |scope_column|
        Array(@positioned.destroyed_by_association.foreign_key).include?(scope_column)
      end
    end
  end
end
