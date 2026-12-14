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
            associated_records = scope_associations.filter_map do |scope_association|
              scope_record.send(scope_association)
            end

            if associated_records.any?
              associated_records.each(&:lock!)
            else
              @model.where(scope_record.slice(*scope_columns)).reorder(primary_key).lock.ids
            end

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

    def scope_associations
      @model.positioning_columns[@column][:scope_associations]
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
      ids = scope.reorder(@order).order(primary_key).pluck(primary_key)
      return if ids.empty?

      floor = [scope.minimum(@column) || 0, 0].min

      ids.each.with_index(1) do |id, index|
        @model.unscoped.where(primary_key => [id]).update_all "#{quoted_column} = #{floor - index}"
      end

      scope.update_all "#{quoted_column} = #{floor} - #{quoted_column}"
    end
  end
end
