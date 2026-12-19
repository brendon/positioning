class PrenumberedItem < ActiveRecord::Base
  belongs_to :list

  # true: `position` is already final. :both: `other_position` is too.
  attr_accessor :prenumbered

  positioned on: :list, skip: {create: :prenumbered}
  positioned on: :list, column: :other_position, skip: {create: -> { prenumbered == :both }}
end
