module Positioning
  class Healer
    def initialize(model, column, order)
      @model = model
      @column = column.to_sym
      @order = order
    end

    def heal
      if scope_columns.present?
        @model.unscope(:order).reselect(*scope_columns).distinct.each do |scope_record|
          @model.transaction do
            Mechanisms.new(scope_record, @column).lock_positioning_scope!
            sequence @model.where(scope_record.slice(*scope_columns))
          end
        end
      else
        @model.transaction do
          @model.reorder(primary_key).lock.ids
          sequence @model
        end
      end
    end

    private

    def scope_columns
      @model.positioning_columns[@column][:scope_columns]
    end

    def primary_key
      @model.primary_key
    end

    def quoted_column
      @model.with_connection do |connection|
        connection.quote_table_name_for_assignment @model.table_name, @column
      end
    end

    def sequence(scope)
      ids = scope.reorder(@order).order(primary_key).lock.pluck(primary_key)
      return if ids.empty?

      floor = [lowest_position(scope) || 0, 0].min

      ids.each.with_index(1) do |id, index|
        @model.unscoped.where(primary_key => [id]).update_all "#{quoted_column} = #{floor - index}"
      end

      scope.update_all "#{quoted_column} = #{floor} - #{quoted_column}"
    end

    def lowest_position(scope)
      scope.where.not(@column => nil).reorder(@column).lock.pick(@column)
    end
  end
end
