class HandNumberedItem < ActiveRecord::Base
  self.table_name = "prenumbered_items"

  belongs_to :list

  positioned on: :list, skip: [:create, :update, :destroy]
end
