require_relative "positioning/version"
require_relative "positioning/mechanisms"
require_relative "positioning/healer"

require "active_support/concern"
require "active_support/lazy_load_hooks"
require "json"

module Positioning
  class Error < StandardError; end

  RelativePosition = Struct.new(:before, :after, keyword_init: true)

  SKIPPABLE = %i[create update destroy].freeze

  # `positioned skip:` as a hash of callback => condition. A callback named on
  # its own (`skip: :create`, `skip: [:create, :destroy]`) is always skipped.
  def self.skip_conditions(skip)
    conditions = skip.is_a?(Hash) ? skip.symbolize_keys : Array(skip).to_h { |callback| [callback.to_sym, true] }
    unknown = conditions.keys - SKIPPABLE

    if unknown.any?
      raise Error.new, "`skip` must name :create, :update or :destroy, not #{unknown.map(&:inspect).join(", ")}"
    end

    conditions
  end

  module Behaviour
    extend ActiveSupport::Concern

    class_methods do
      def positioning_columns
        return @positioning_columns if @positioning_columns

        resolved = true

        scopes = (@positioning_scopes || {}).transform_values do |scope_components|
          {scope_columns: [], scope_associations: []}.tap do |scope|
            scope_components.each do |scope_component|
              reflection = reflections[scope_component]

              if reflection&.belongs_to?
                scope[:scope_columns].concat Array(reflection.foreign_key)
                scope[:scope_columns] << reflection.foreign_type if reflection.polymorphic?
                scope[:scope_associations] << reflection.name
              else
                resolved &&= column_names.include?(scope_component)
                scope[:scope_columns] << scope_component
              end
            end
          end
        end

        @positioning_columns = scopes if resolved
        scopes
      end

      def positioned(on: [], column: :position, skip: nil)
        if abstract_class? || !base_class?
          raise Error.new "can't be called on an abstract class or STI subclass."
        end

        column = column.to_sym
        skip = Positioning.skip_conditions(skip)
        @positioning_scopes ||= {}

        if @positioning_scopes.key? column
          raise Error.new "The column `#{column}` has already been used by the scope `#{@positioning_scopes[column]}`."
        else
          @positioning_scopes[column] = Array.wrap(on).map(&:to_s)
          @positioning_columns = nil

          define_method(:"prior_#{column}") { Mechanisms.new(self, column).prior }
          define_method(:"subsequent_#{column}") { Mechanisms.new(self, column).subsequent }

          writer = Module.new do
            define_method(:"#{column}=") do |position|
              attribute_will_change!(column.to_s)
              super(position)
            end
          end

          include writer

          before_create { Mechanisms.new(self, column).create_position(skip_if: skip[:create]) }
          before_update { Mechanisms.new(self, column).update_position(skip_if: skip[:update]) }

          around_destroy do |positioned, block|
            Mechanisms.new(positioned, column).destroy_position(skip_if: skip[:destroy], &block)
          end

          define_singleton_method(:"heal_#{column}_column!") do |order = column|
            Healer.new(base_class, column, order).heal
          end
        end
      end
    end

    def initialize_dup(other)
      super

      self.class.base_class.positioning_columns.keys.each do |positioning_column|
        send :"#{positioning_column}=", nil
      end
    end
  end
end

ActiveSupport.on_load :active_record do
  ActiveRecord::Base.send :include, Positioning::Behaviour
end
