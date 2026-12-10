# A kiosk hour laforged on its own, whose owner's model, LazyKiosk, is loaded only when something first names it, as
# Rails loads models when `eager_load` is false
class LazyHour < ActiveRecord::Base
  self.table_name = 'kiosk_hours'
  belongs_to :lazy_kiosk, foreign_key: :kiosk_id
  laforged
end
