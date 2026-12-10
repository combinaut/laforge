# The owner of LazyHour, tracking its hours (see lazy_hour.rb)
class LazyKiosk < ActiveRecord::Base
  self.table_name = 'kiosks'
  has_many :lazy_hours, foreign_key: :kiosk_id
  laforged associations: { lazy_hours: { key: :day } }
end
